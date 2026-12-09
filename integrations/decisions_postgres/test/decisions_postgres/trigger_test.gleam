//// A trigger's door on PostgreSQL (ADR 0101): `trigger.submit` expects
//// the key and admits its Grind job once, in the caller's transaction;
//// the trigger worker runs `decisions.work` with the application's try,
//// delivers a failed try again without counting it, and abandons the key
//// when the job is set aside: after its last counted attempt, after a
//// refusal that sets it aside, or when its lease keeps expiring.

import decisions
import decisions/ending
import decisions/model
import decisions/occurrence
import decisions/vocabulary.{Trigger}
import decisions_postgres
import decisions_postgres/trigger
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import grind
import grind/admin
import grind/worker
import kit
import pog

fn expectation(key: String) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("test", key),
    about: kit.ana,
    recommend_by: decisions.Within(duration.hours(1)),
    tries: kit.tries(20),
  )
}

fn submit(env: kit.Env, triggers, desk, key: String) {
  kit.tx(env, trigger.submit(
    triggers,
    _,
    desk,
    key: kit.key_of(key),
    expectation: expectation(key),
    payload: "payload of " <> key,
  ))
}

fn recommending(point: String) -> decisions.Outcome(String) {
  decisions.Recommend(kit.bare(kit.proposal(point, kit.ana)))
}

fn standing(env: kit.Env, desk, key: String) -> decisions.Record(String) {
  let assert Ok(record) =
    kit.tx(env, decisions.read_record(desk, _, key: kit.key_of(key)))
  record
}

pub fn submit_expects_the_key_and_admits_one_job_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_submit"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(decisions.Open(first)) = submit(env, triggers, desk, "k-1")
  assert decisions.attempt_number(first) == 1
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-1")
  assert list.length(kit.jobs(env, trigger.worker_id(desk))) == 1
  // A key another trigger holds is refused, and nothing is admitted.
  let assert Error(decisions_postgres.Refused(decisions.ExpectedOtherwise(..))) =
    kit.tx(env, trigger.submit(
      triggers,
      _,
      desk,
      key: kit.key_of("k-1"),
      expectation: decisions.expectation(
        trigger: Trigger("test", "another"),
        about: kit.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: kit.tries(20),
      ),
      payload: "",
    ))
  assert list.length(kit.jobs(env, trigger.worker_id(desk))) == 1
  kit.check(env, [desk])
}

/// Eight connections admit one trigger at once, each in its own
/// transaction: the key's row lock lets one of them expect it and admit
/// its job, and the others find it expected.
pub fn submits_racing_on_one_key_admit_one_job_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_race"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run(name, store, kit.options(), [], [])
  let answered =
    kit.race(8, 10_000, fn(_) { submit(env, triggers, desk, "k-race") })
  assert list.all(answered, fn(answer) {
    case answer {
      Ok(decisions.Open(_)) -> True
      _ -> False
    }
  })
  assert list.length(kit.jobs(env, trigger.worker_id(desk))) == 1
  let assert decisions.NotBegun(occurrence.Pending(attempts: [], ..)) =
    standing(env, desk, "k-race")
  kit.check(env, [desk])
}

pub fn the_worker_recommends_from_the_try_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_works"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let payloads = process.new_subject()
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(submitted) {
        process.send(payloads, submitted.payload)
        fn(_) { recommending(spec.name) }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-2")
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 1)]
  assert process.receive(payloads, 0) == Ok("payload of k-2")
  let assert decisions.Begun(made) = standing(env, desk, "k-2")
  let assert occurrence.Released(..) = made.status
  kit.check(env, [desk])
}

/// A failed try is delivered again without counting against the job's
/// attempts: the expectation's tries end the key, given up with the last
/// failure, and the job is done. Three tries outlast two attempts.
pub fn a_failed_try_is_delivered_again_until_the_tries_give_up_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_fails"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_attempts(2)
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) { decisions.Failed(down) }
      })
        |> worker.with_retry_policy(fn(_, _) {
          worker.RetryAfter(duration.milliseconds(50))
        }),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    kit.tx(env, trigger.submit(
      triggers,
      _,
      desk,
      key: kit.key_of("k-3"),
      expectation: decisions.expectation(
        trigger: Trigger("test", "k-3"),
        about: kit.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: kit.tries(3),
      ),
      payload: "",
    ))
  let assert [#("succeeded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.GaveUp(gave_up)),
    attempts:,
    ..,
  )) = standing(env, desk, "k-3")
  assert gave_up.cause == down.cause
  assert list.length(attempts) == 3
  kit.check(env, [desk])
}

/// A trigger delivered again without an outcome as many times as its
/// snooze limit allows has its key abandoned, with the reason, and its job
/// discarded: Grind never ends the job on its own snooze limit with the
/// key still open. Here the limit is below the key's tries.
pub fn a_trigger_at_its_snooze_limit_abandons_its_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_snoozes"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers =
    trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) { decisions.Failed(down) }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    kit.tx(env, trigger.submit(
      triggers,
      _,
      desk,
      key: kit.key_of("k-snoozes"),
      expectation: decisions.expectation(
        trigger: Trigger("test", "k-snoozes"),
        about: kit.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: kit.tries(5),
      ),
      payload: "",
    ))
  let assert [#("discarded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    attempts:,
    ..,
  )) = standing(env, desk, "k-snoozes")
  assert reason == "set aside: delivered again 2 times without an outcome"
  assert list.length(attempts) == 3
  kit.check(env, [desk])
}

/// A try that raises is a counted attempt: after the job's last one the
/// key is abandoned, with the raise as the reason, and the job ends
/// failed. Nothing of the try is on the record.
pub fn a_try_that_keeps_raising_abandons_the_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_raises"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_attempts(2)
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) { panic as "the model client crashed" }
      })
        |> worker.with_retry_policy(fn(_, _) {
          worker.RetryAfter(duration.milliseconds(50))
        }),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-6")
  let assert [#("business_failed", 2)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    attempts: [],
    ..,
  )) = standing(env, desk, "k-6")
  assert string.starts_with(reason, "set aside: the try raised: ")
  assert string.contains(reason, "the model client crashed")
  kit.check(env, [desk])
}

pub fn a_try_that_abandons_ends_the_key_and_the_job_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_abandons"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) { decisions.Abandon("the input is gone") }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-4")
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 1)]
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned("the input is gone")),
    ..,
  )) = standing(env, desk, "k-4")
  kit.check(env, [desk])
}

/// A delivery whose lease keeps expiring (its node dies, or the try
/// hangs): once its replays are used up, Grind's settlement abandons the
/// key in its own transaction, and the job ends failed.
pub fn a_trigger_whose_lease_keeps_expiring_abandons_its_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) { recommending(spec.name) }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.options(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-5")
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  expire_until_uncertain(env, job, 20)
  let assert Ok(_) =
    admin.settle_due(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 100,
    )
  assert job_state(env, job) == "business_failed"
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    ..,
  )) = standing(env, desk, "k-5")
  assert string.starts_with(reason, "set aside: ")
  kit.check(env, [desk])
}

@external(erlang, "kit_ffi", "copied_bytes")
fn copied_bytes(term: a) -> Int

/// The worker definition travels with every Grind job it runs, copied a
/// few times per job (ADR 0057). It carries the desk once in its handler
/// and once in its settlement, which abandons the key, and little else
/// beside: not the triggers, and no second copy of either closure.
pub fn the_worker_carries_its_desk_twice_and_little_else_test() {
  let #(name, store) = kit.store()
  let desk = kit.desk(store, kit.spec("trigger_size"))
  let triggers = trigger.new(grind.named(name))
  let worker =
    trigger.worker(triggers, desk:, try: fn(_) {
      fn(_) { decisions.Abandon("unused") }
    })
  assert copied_bytes(worker) <= 2 * copied_bytes(desk) + 1536
}

/// A refusal `decisions.handling` sets aside, here a record that no longer
/// decodes, discards the job at once, without a retry; the abandon finds
/// the record as unreadable as the try did, and leaves it as it is.
pub fn a_refusal_that_sets_aside_discards_the_job_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_poisoned"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let tries = process.new_subject()
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) {
          process.send(tries, Nil)
          recommending(spec.name)
        }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  // The job and an entry no codec reads commit together, so the worker
  // only ever sees the record that does not decode.
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use standing <- result.try(trigger.submit(
        triggers,
        tx,
        desk,
        key: kit.key_of("k-7"),
        expectation: expectation("k-7"),
        payload: "",
      ))
      let assert Ok(_) =
        pog.query(
          "INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event)
           VALUES ($1, 2, clock_timestamp(), 'noted', '{}')",
        )
        |> pog.parameter(pog.text("k-7"))
        |> pog.execute(decisions_postgres.connection(tx))
      Ok(standing)
    })
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("discarded", 1)]
  assert process.receive(tries, 0) == Error(Nil)
}

/// Grind's settlement of a job whose lease kept expiring, on a key that
/// was recommended meanwhile, leaves the key as it is and ends the job
/// succeeded.
pub fn the_settlement_of_a_recommended_key_confirms_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease_done"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(triggers, desk:, try: fn(_) {
        fn(_) { recommending(spec.name) }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.options(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-8")
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  let assert Ok(decisions.Recommended(_)) =
    decisions.work(
      desk,
      in: decisions_postgres.refusing(env.pool, _),
      key: kit.key_of("k-8"),
      try: fn(_) { recommending(spec.name) },
    )
  expire_until_uncertain(env, job, 20)
  let assert Ok(_) =
    admin.settle_due(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 100,
    )
  assert job_state(env, job) == "succeeded"
  let assert decisions.Begun(_) = standing(env, desk, "k-8")
  kit.check(env, [desk])
}

fn job_ids(env: kit.Env, worker_id: String) -> List(Int) {
  let assert Ok(returned) =
    pog.query(
      "SELECT id FROM \""
      <> env.schema
      <> "\".grind_jobs WHERE worker_id = $1 ORDER BY id",
    )
    |> pog.parameter(pog.text(worker_id))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(env.db)
  returned.rows
}

fn job_state(env: kit.Env, job: Int) -> String {
  kit.scalar(
    env.db,
    "SELECT state FROM \"" <> env.schema <> "\".grind_jobs WHERE id = $1",
    [pog.int(job)],
    decode.string,
  )
}

/// Claim the job for a node that never runs it, with its lease already
/// expired, and let Grind move it, until Grind holds it uncertain.
fn expire_until_uncertain(env: kit.Env, job: Int, left: Int) -> Nil {
  case job_state(env, job), left {
    "uncertain", _ -> Nil
    state, 0 -> panic as { "never held uncertain: " <> state }
    _, _ -> {
      let schema = "\"" <> env.schema <> "\""
      let assert Ok(pog.Returned(count: 1, ..)) =
        pog.query("UPDATE " <> schema <> ".grind_jobs
           SET state = 'executing',
               attempt_id = nextval('" <> schema <> ".grind_attempts_id_seq'),
               attempt_epoch = attempt_epoch + 1,
               attempt_owner = 'a node that died',
               lease_expires_at = clock_timestamp() - interval '1 millisecond',
               attempt_count = attempt_count + 1,
               delivery_count = delivery_count + 1
           WHERE id = $1 AND state IN ('queued', 'scheduled', 'retryable')")
        |> pog.parameter(pog.int(job))
        |> pog.execute(env.db)
      let assert Ok(_) = admin.quarantine_expired(env.jobs, limit: 100)
      expire_until_uncertain(env, job, left - 1)
    }
  }
}
