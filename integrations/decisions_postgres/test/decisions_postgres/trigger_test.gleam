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
import decisions/store
import decisions/testing
import decisions/vocabulary.{Trigger}
import decisions_postgres
import decisions_postgres/internal/sql
import decisions_postgres/trigger
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import grind
import grind/admin
import grind/worker
import kit
import pog
import sinal/correlation

fn expectation(key: String) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("test", key),
    about: kit.ana,
    recommend_by: decisions.Within(duration.hours(1)),
    tries: kit.tries(20),
  )
}

fn submit(env: kit.Env, triggers, desk, key: String) {
  decisions_postgres.transaction_with(env.pool, submit_in(
    triggers,
    _,
    desk,
    key: kit.key_of(key),
    expectation: expectation(key),
    job: trigger.job("payload of " <> key),
  ))
}

/// `trigger.submit` as a `transaction_with` body, as the README shows it:
/// a desk refusal is the library's, the snooze-limit refusal the
/// application's own, and either rolls the transaction back.
fn submit_in(
  triggers: trigger.Triggers,
  tx: decisions_postgres.Tx,
  desk,
  key key: decisions.Key,
  expectation expectation: decisions.Expectation,
  job job: trigger.Job,
) -> Result(
  decisions.Standing(String),
  decisions_postgres.BodyFailure(trigger.SubmitRefusal),
) {
  trigger.submit(triggers, tx, desk, key:, expectation:, job:)
  |> result.map_error(fn(refusal) {
    case refusal {
      trigger.Refused(refusal) -> decisions_postgres.Desk(refusal)
      _ -> decisions_postgres.Own(refusal)
    }
  })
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
  let assert Error(decisions_postgres.LibraryFailed(decisions_postgres.Refused(
    decisions.ExpectedOtherwise(..),
  ))) =
    decisions_postgres.transaction_with(env.pool, submit_in(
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
      job: trigger.job(""),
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
      trigger.worker(
        triggers,
        desk:,
        try: fn(submitted) {
          process.send(payloads, submitted.payload)
          fn(_) { recommending(spec.name) }
        },
        observe: trigger.unobserved,
      ),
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
      trigger.worker(
        triggers
          |> trigger.with_attempt_backoff(fn(_) { duration.milliseconds(50) }),
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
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
      job: trigger.job(""),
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

/// `submit` refuses an expectation with more tries than one above the
/// triggers' snooze limit, and nothing commits: its failed tries before
/// the last would each be one delivery without an outcome, so the limit
/// would abandon the key before its tries gave up.
pub fn submit_refuses_tries_above_the_snooze_limit_test() {
  let #(name, store) = kit.store()
  let desk = kit.desk(store, kit.spec("trigger_over_limit"))
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  use env <- kit.run(name, store, kit.options(), [], [])
  assert decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-over"),
      expectation: tries_expectation("k-over", 4),
      job: trigger.job(""),
    ))
    == Error(
      decisions_postgres.OwnFailed(trigger.TriesAboveSnoozeLimit(
        tries: 4,
        limit: 2,
      )),
    )
  assert job_ids(env, trigger.worker_id(desk)) == []
  assert decisions_postgres.refusing(env.pool, decisions.read_record(
      desk,
      _,
      key: kit.key_of("k-over"),
    ))
    == Error(decisions.UnknownOccurrence)
  // Nothing of the point survived the rollback.
  assert kit.check(env, [desk])
    == testing.Summary(occurrences: 0, settled: 0, released: 0)
}

/// One try more than the snooze limit is admitted: the last try's failure
/// ends the key given up without a snooze, so the tries before it use the
/// limit's snoozes and no more.
pub fn tries_one_above_the_snooze_limit_give_up_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_at_limit"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-at"),
      expectation: tries_expectation("k-at", 3),
      job: trigger.job(""),
    ))
  let assert [#("succeeded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.GaveUp(_)),
    attempts:,
    ..,
  )) = standing(env, desk, "k-at")
  assert list.length(attempts) == 3
  kit.check(env, [desk])
}

/// A repeated `submit` of a key already expected answers where the key
/// stands, as it always has, even after the snooze limit was lowered
/// below its tries: the limit is checked only for a key newly expected.
pub fn a_repeated_submit_after_the_limit_is_lowered_answers_the_standing_test() {
  let #(name, store) = kit.store()
  let desk = kit.desk(store, kit.spec("trigger_lowered"))
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(5)
  use env <- kit.run(name, store, kit.options(), [], [])
  let submit_under = fn(triggers) {
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-lowered"),
      expectation: tries_expectation("k-lowered", 4),
      job: trigger.job(""),
    ))
  }
  let assert Ok(decisions.Open(_)) = submit_under(triggers)
  let assert Ok(decisions.Open(_)) =
    submit_under(triggers |> trigger.with_snooze_limit(1))
  assert list.length(job_ids(env, trigger.worker_id(desk))) == 1
}

fn tries_expectation(key: String, tries: Int) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("test", key),
    about: kit.ana,
    recommend_by: decisions.Within(duration.hours(1)),
    tries: kit.tries(tries),
  )
}

/// A store that stays contended delivers the job again without an
/// outcome. At the snooze limit the key is abandoned, with the last
/// refusal's own reason, and the job discarded: Grind never ends the job
/// on its own snooze limit with the key still open.
pub fn a_contended_store_at_the_snooze_limit_abandons_the_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_contended"), policy: kit.proceed())
  let #(port, handed) =
    contended(store, failing_tries: always, failing_abandons: 0)
  let desk = kit.desk_over(port, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-contended"),
      expectation: decisions.expectation(
        trigger: Trigger("test", "k-contended"),
        about: kit.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: kit.tries(2),
      ),
      job: trigger.job(""),
    ))
  let assert [#("discarded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    attempts: [],
    ..,
  )) = standing(env, desk, "k-contended")
  assert reason
    == "set aside: delivered again 2 times without an outcome; the last: "
    <> decisions.describe(decisions.StoreFailed(contention))
  assert abandons(handed) == 1
  kit.check(env, [desk])
}

/// At the snooze limit an abandon the store refuses does not discard the
/// job: it is a counted failure, and a later delivery abandons the key,
/// while counted attempts are left.
pub fn a_failed_abandon_at_the_snooze_limit_is_counted_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("trigger_abandon_fails"), policy: kit.proceed())
  let #(port, handed) =
    contended(store, failing_tries: always, failing_abandons: 1)
  let desk = kit.desk_over(port, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_snooze_limit(2)
    |> trigger.with_attempts(3)
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers
          |> trigger.with_attempt_backoff(fn(_) { duration.milliseconds(50) }),
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-abandon-fails"),
      expectation: decisions.expectation(
        trigger: Trigger("test", "k-abandon-fails"),
        about: kit.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: kit.tries(2),
      ),
      job: trigger.job(""),
    ))
  let assert [#("discarded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(_)),
    ..,
  )) = standing(env, desk, "k-abandon-fails")
  assert abandons(handed) == 2
  kit.check(env, [desk])
}

/// A failed try that meets the snooze limit, after a contended store
/// used the snoozes before it, abandons the key with the try's own reason
/// and discards the job.
pub fn a_failed_try_at_the_snooze_limit_abandons_the_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_try_at_limit"), policy: kit.proceed())
  let #(port, _) = contended(store, failing_tries: 2, failing_abandons: 0)
  let desk = kit.desk_over(port, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-try-at-limit"),
      expectation: tries_expectation("k-try-at-limit", 3),
      job: trigger.job(""),
    ))
  let assert [#("discarded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    attempts:,
    ..,
  )) = standing(env, desk, "k-try-at-limit")
  assert reason
    == "set aside: delivered again 2 times without an outcome; the last: the try failed; try 2 is open"
  assert list.length(attempts) == 1
  kit.check(env, [desk])
}

/// An abandon the store refuses at every delivery until the counted
/// attempts run out ends the job failed and leaves the key open, to lapse
/// at its `recommend_by`: the bound the counted attempts give.
pub fn abandons_refused_until_the_attempts_run_out_leave_the_key_open_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("trigger_abandons_refused"), policy: kit.proceed())
  let #(port, handed) =
    contended(store, failing_tries: always, failing_abandons: always)
  let desk = kit.desk_over(port, spec)
  let triggers = limited_triggers(name)
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    failing_worker(triggers, desk),
  )
  let assert Ok(decisions.Open(_)) =
    submit_two_tries(env, triggers, desk, "k-open")
  let assert [#("business_failed", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(ended: None, ..)) =
    standing(env, desk, "k-open")
  // At the limit on both counted attempts, and once more on the last.
  assert abandons(handed) == 3
  kit.check(env, [desk])
}

/// When only the last counted attempt's abandon commits, the key's reason
/// says what happened to the job, not that an abandon failed.
pub fn an_abandon_committed_on_the_last_attempt_keeps_the_limit_reason_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_last_abandon"), policy: kit.proceed())
  let #(port, handed) =
    contended(store, failing_tries: always, failing_abandons: 2)
  let desk = kit.desk_over(port, spec)
  let triggers = limited_triggers(name)
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    failing_worker(triggers, desk),
  )
  let assert Ok(decisions.Open(_)) =
    submit_two_tries(env, triggers, desk, "k-last")
  let assert [#("business_failed", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    ..,
  )) = standing(env, desk, "k-last")
  assert reason
    == "set aside: delivered again 2 times without an outcome; the last: "
    <> decisions.describe(decisions.StoreFailed(contention))
  assert abandons(handed) == 3
  kit.check(env, [desk])
}

fn limited_triggers(name) -> trigger.Triggers {
  trigger.new(grind.named(name))
  |> trigger.with_snooze_limit(2)
  |> trigger.with_attempts(2)
}

fn failing_worker(triggers, desk) {
  let down = model.failure(model.Raised("down"))
  fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers
          |> trigger.with_attempt_backoff(fn(_) { duration.milliseconds(50) }),
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
}

fn submit_two_tries(env: kit.Env, triggers, desk, key: String) {
  decisions_postgres.transaction_with(env.pool, submit_in(
    triggers,
    _,
    desk,
    key: kit.key_of(key),
    expectation: tries_expectation(key, 2),
    job: trigger.job(""),
  ))
}

const contention = store.Contended("test: the store is contended")

const always = 1_000_000

/// The PostgreSQL port, contended for the first `failing_tries` failed
/// tries it is handed (an `attempt_failed` entry), and for the first
/// `failing_abandons` abandons (an `expired` entry). The counter counts
/// what it was handed: `abandons` and `failed_tries` read it.
fn contended(
  postgres: decisions_postgres.Store,
  failing_tries failing_tries: Int,
  failing_abandons failing_abandons: Int,
) -> #(store.Port(decisions_postgres.Tx), Counter) {
  let port = decisions_postgres.port(postgres)
  let handed = new_counter(2, [])
  let append = fn(tx, id, head, entries: List(store.Stored)) {
    let kinds = list.map(entries, fn(entry) { entry.kind })
    case list.contains(kinds, "attempt_failed") {
      True -> {
        add(handed, failed_tries_slot, 1)
        case failed_tries(handed) <= failing_tries {
          True -> Error(contention)
          False -> port.append(tx, id, head, entries)
        }
      }
      False ->
        case list.contains(kinds, "expired") {
          False -> port.append(tx, id, head, entries)
          True -> {
            add(handed, abandons_slot, 1)
            case abandons(handed) <= failing_abandons {
              True -> Error(contention)
              False -> port.append(tx, id, head, entries)
            }
          }
        }
    }
  }
  #(store.Port(..port, append:), handed)
}

type Counter

@external(erlang, "counters", "new")
fn new_counter(size: Int, options: List(Nil)) -> Counter

@external(erlang, "counters", "add")
fn add(counter: Counter, index: Int, by: Int) -> Nil

const abandons_slot = 1

const failed_tries_slot = 2

/// The abandons the contended port was handed.
fn abandons(handed: Counter) -> Int {
  get(handed, abandons_slot)
}

/// The failed tries the contended port was handed.
fn failed_tries(handed: Counter) -> Int {
  get(handed, failed_tries_slot)
}

@external(erlang, "counters", "get")
fn get(counter: Counter, index: Int) -> Int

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
      trigger.worker(
        triggers
          |> trigger.with_attempt_backoff(fn(_) { duration.milliseconds(50) }),
        desk:,
        try: fn(_) { fn(_) { panic as "the model client crashed" } },
        observe: trigger.unobserved,
      ),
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
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Abandon("the input is gone") } },
        observe: trigger.unobserved,
      ),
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
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { recommending(spec.name) } },
        observe: trigger.unobserved,
      ),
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
    trigger.worker(
      triggers,
      desk:,
      try: fn(_) { fn(_) { decisions.Abandon("unused") } },
      observe: trigger.unobserved,
    )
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
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) {
          fn(_) {
            process.send(tries, Nil)
            recommending(spec.name)
          }
        },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  // The job and an entry no codec reads commit together, so the worker
  // only ever sees the record that does not decode.
  let assert Ok(_) =
    decisions_postgres.transaction_with(env.pool, fn(tx) {
      use standing <- result.try(submit_in(
        triggers,
        tx,
        desk,
        key: kit.key_of("k-7"),
        expectation: expectation("k-7"),
        job: trigger.job(""),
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
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { recommending(spec.name) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.options(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-8")
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  let assert Ok(decisions.Made(..)) =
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

/// How many lease expiries it takes to hold `job` uncertain.
fn expiries_until_uncertain(env: kit.Env, job: Int, done: Int) -> Int {
  case job_state(env, job), done {
    "uncertain", _ -> done
    state, 20 -> panic as { "never held uncertain: " <> state }
    _, _ -> {
      expire_once(env, job)
      expiries_until_uncertain(env, job, done + 1)
    }
  }
}

/// Claim the job for a node that never runs it, with its lease already
/// expired, and let Grind move it, until Grind holds it uncertain.
fn expire_until_uncertain(env: kit.Env, job: Int, left: Int) -> Nil {
  case job_state(env, job), left {
    "uncertain", _ -> Nil
    state, 0 -> panic as { "never held uncertain: " <> state }
    _, _ -> {
      expire_once(env, job)
      expire_until_uncertain(env, job, left - 1)
    }
  }
}

/// One delivery of `job` that died with its node: its lease expired.
fn expire_once(env: kit.Env, job: Int) -> Nil {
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
  Nil
}

// -- The observer and the job's options (ADR 0102) ---------------------------

/// The worker hands the observer what each delivery's `work` answered,
/// with the job's context and its `Submitted`: the failed try as `Tried`
/// with its number, then the try that wrote the recommendation as `Made`.
/// The job carries the correlation it was submitted with into the context.
pub fn the_observer_is_handed_each_delivery_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_observed"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_backoff(fn(_) { duration.milliseconds(10) })
  let down = model.failure(model.Raised("down"))
  let runs = new_counter(1, [])
  let observed = process.new_subject()
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) {
          fn(_) {
            add(runs, 1, 1)
            case get(runs, 1) {
              1 -> decisions.Failed(down)
              _ -> recommending(spec.name)
            }
          }
        },
        observe: fn(context, submitted, worked) {
          process.send(observed, #(
            correlation.to_string(worker.correlation(context)),
            submitted.payload,
            worked,
          ))
        },
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let correlated = correlation.unique()
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-obs"),
      expectation: expectation("k-obs"),
      job: trigger.job("observed")
        |> trigger.with_correlation(correlated),
    ))
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 2)]
  let id = correlation.to_string(correlated)
  let assert Ok(#(
    first_id,
    "observed",
    decisions.Tried(
      attempt: failed_try,
      standing: decisions.Open(_),
      outcome: decisions.Failed(_),
    ),
  )) = process.receive(observed, 0)
  let assert Ok(#(
    second_id,
    "observed",
    decisions.Made(attempt: made_try, occurrence: made),
  )) = process.receive(observed, 0)
  assert decisions.attempt_number(failed_try) == 1
  assert decisions.attempt_number(made_try) == 2
  assert first_id == id
  assert second_id == id
  assert process.receive(observed, 0) == Error(Nil)
  let assert decisions.Begun(stored) = standing(env, desk, "k-obs")
  assert stored.id == made.id
  kit.check(env, [desk])
}

/// An observer that raises never changes the job: the recommendation
/// ends it succeeded at once, with the raise in its output, and no try
/// runs again.
pub fn an_observer_that_raises_leaves_the_job_to_the_record_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_obs_raises"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let runs = new_counter(1, [])
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) {
          fn(_) {
            add(runs, 1, 1)
            recommending(spec.name)
          }
        },
        observe: fn(_, _, _) { panic as "the event sink is down" },
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-obs-r")
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 1)]
  assert get(runs, 1) == 1
  let assert [output] = job_outputs(env, trigger.worker_id(desk))
  assert string.starts_with(output, "recommended; the observer raised: ")
  assert string.contains(output, "the event sink is down")
  let assert decisions.Begun(_) = standing(env, desk, "k-obs-r")
  kit.check(env, [desk])
}

/// An observer that raises on every failed try: each is still snoozed
/// uncounted, as the record says, until the tries give the key up; the
/// job never counts an attempt and never abandons the key, even with a
/// single counted attempt.
pub fn an_observer_that_raises_on_an_open_try_still_snoozes_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_obs_open"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_attempts(1)
    |> trigger.with_backoff(fn(_) { duration.milliseconds(10) })
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: fn(_, _, _) { panic as "the event sink is down" },
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-obs-open"),
      expectation: tries_expectation("k-obs-open", 3),
      job: trigger.job(""),
    ))
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 3)]
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.GaveUp(_)),
    attempts:,
    ..,
  )) = standing(env, desk, "k-obs-open")
  assert list.length(attempts) == 3
  kit.check(env, [desk])
}

/// The application names the trigger's Grind job: an id already used for
/// another job, and an empty one, are refused `JobRefused`, and the
/// expectation rolls back with the job.
pub fn submit_gives_the_job_the_application_s_id_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_job_id"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run(name, store, kit.options(), [], [])
  let submit_as = fn(key: String, id: String) {
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of(key),
      expectation: expectation(key),
      job: trigger.job(key) |> trigger.with_job_id(id),
    ))
  }
  let unknown = fn(key: String) {
    decisions_postgres.refusing(env.pool, decisions.read_record(
      desk,
      _,
      key: kit.key_of(key),
    ))
  }
  let assert Ok(decisions.Open(_)) = submit_as("k-id-1", "order:42")
  let assert Error(decisions_postgres.OwnFailed(trigger.JobRefused(_))) =
    submit_as("k-id-2", "order:42")
  let assert Error(decisions_postgres.OwnFailed(trigger.JobRefused(_))) =
    submit_as("k-id-3", "")
  assert list.length(kit.jobs(env, trigger.worker_id(desk))) == 1
  let assert Error(decisions.UnknownOccurrence) = unknown("k-id-2")
  let assert Error(decisions.UnknownOccurrence) = unknown("k-id-3")
  kit.check(env, [desk])
}

/// `with_backoff` sets the wait after each failed try: handed the
/// failures so far, its short waits bring three tries to their end long
/// before the default's 1 + 2 + 4 seconds.
pub fn with_backoff_sets_the_wait_after_a_failed_try_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_backoff"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let asked = process.new_subject()
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_backoff(fn(failures) {
      process.send(asked, failures)
      duration.milliseconds(10)
    })
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let started = kit.monotonic_us()
  let assert Ok(decisions.Open(_)) =
    decisions_postgres.transaction_with(env.pool, submit_in(
      triggers,
      _,
      desk,
      key: kit.key_of("k-backoff"),
      expectation: tries_expectation("k-backoff", 4),
      job: trigger.job(""),
    ))
  let assert [#("succeeded", 4)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  assert kit.monotonic_us() - started < 4_000_000
  assert process.receive(asked, 0) == Ok(1)
  assert process.receive(asked, 0) == Ok(2)
  assert process.receive(asked, 0) == Ok(3)
  assert process.receive(asked, 0) == Error(Nil)
  assert trigger.default_backoff(1) == duration.seconds(1)
  assert trigger.default_backoff(3) == duration.seconds(4)
  assert trigger.default_backoff(50) == duration.seconds(64)
  kit.check(env, [desk])
}

/// `with_redeliver_after` sets the wait after a contended store's refusal:
/// two redeliveries at 10 ms reach the snooze limit long before the
/// default's 2 seconds each.
pub fn with_redeliver_after_sets_the_wait_after_contention_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_redeliver"), policy: kit.proceed())
  let #(port, _) = contended(store, failing_tries: always, failing_abandons: 0)
  let desk = kit.desk_over(port, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_snooze_limit(2)
    |> trigger.with_redeliver_after(duration.milliseconds(10))
  let down = model.failure(model.Raised("down"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let started = kit.monotonic_us()
  let assert Ok(decisions.Open(_)) =
    submit_two_tries(env, triggers, desk, "k-redeliver")
  let assert [#("discarded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  assert kit.monotonic_us() - started < 3_000_000
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(_)),
    ..,
  )) = standing(env, desk, "k-redeliver")
  kit.check(env, [desk])
}

/// `with_lease_replays` sets how often an expired delivery is replayed:
/// with 2, the third expiry holds the job uncertain, and Grind's
/// settlement abandons the key.
pub fn with_lease_replays_sets_the_replays_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_replays"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_lease_replays(2)
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { recommending(spec.name) } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.options(), configure)
  let assert Ok(decisions.Open(_)) = submit(env, triggers, desk, "k-replays")
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  assert expiries_until_uncertain(env, job, 0) == 3
  let assert Ok(_) =
    admin.settle_due(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 100,
    )
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    ..,
  )) = standing(env, desk, "k-replays")
  assert string.contains(reason, "after 2 replays")
  kit.check(env, [desk])
}

/// The outputs of a worker's finished jobs, as Grind stored them.
fn job_outputs(env: kit.Env, worker_id: String) -> List(String) {
  let assert Ok(returned) =
    pog.query(
      "SELECT output::text FROM \""
      <> env.schema
      <> "\".grind_jobs WHERE worker_id = $1 AND output IS NOT NULL ORDER BY id",
    )
    |> pog.parameter(pog.text(worker_id))
    |> pog.returning({
      use output <- decode.field(0, decode.string)
      decode.success(output)
    })
    |> pog.execute(env.db)
  list.filter_map(returned.rows, fn(text) {
    json.parse(text, decode.string) |> result.replace_error(Nil)
  })
}

/// The observer runs before the job's response: a failed try at the
/// snooze limit is observed `Tried` with the key still open on the
/// record, and only then abandoned. One contended settlement spends the
/// limit; the failed try after it reaches it.
pub fn the_observer_sees_the_key_before_the_snooze_limit_abandons_it_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_obs_first"), policy: kit.proceed())
  let #(port, _) = contended(store, failing_tries: 1, failing_abandons: 0)
  let desk = kit.desk_over(port, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_snooze_limit(1)
    |> trigger.with_redeliver_after(duration.milliseconds(10))
  let down = model.failure(model.Raised("down"))
  let seen = process.new_subject()
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { decisions.Failed(down) } },
        observe: fn(context, submitted: trigger.Submitted, worked) {
          let pool = sql.pool_of(worker.connection(context))
          let assert Ok(record) =
            decisions_postgres.refusing(pool, decisions.read_record(
              desk,
              _,
              key: submitted.key,
            ))
          process.send(seen, #(worked, record))
        },
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    submit_two_tries(env, triggers, desk, "k-obs-first")
  let assert [#("discarded", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert Ok(#(
    decisions.Tried(standing: decisions.Open(_), ..),
    decisions.NotBegun(occurrence.Pending(ended: None, ..)),
  )) = process.receive(seen, 0)
  assert process.receive(seen, 0) == Error(Nil)
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(_)),
    ..,
  )) = standing(env, desk, "k-obs-first")
  kit.check(env, [desk])
}

/// `with_attempt_backoff` sets the wait before a counted attempt is
/// retried, handed the attempt that failed: a try that raises on each of
/// three attempts is retried after 1 and 2, and the last abandons the key.
pub fn with_attempt_backoff_sets_the_wait_between_counted_attempts_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("trigger_attempt_backoff"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let asked = process.new_subject()
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_attempts(3)
    |> trigger.with_attempt_backoff(fn(attempt) {
      process.send(asked, attempt)
      duration.milliseconds(-5)
    })
  let configure = fn(config) {
    grind.with_worker(
      config,
      trigger.worker(
        triggers,
        desk:,
        try: fn(_) { fn(_) { panic as "the model is down" } },
        observe: trigger.unobserved,
      ),
    )
  }
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-attempt-backoff")
  let assert [#("business_failed", 3)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  assert process.receive(asked, 0) == Ok(1)
  assert process.receive(asked, 0) == Ok(2)
  assert process.receive(asked, 0) == Error(Nil)
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(_)),
    ..,
  )) = standing(env, desk, "k-attempt-backoff")
  kit.check(env, [desk])
}

/// `describe_refusal` puts each refusal in words.
pub fn describe_refusal_says_each_refusal_test() {
  assert trigger.describe_refusal(trigger.Refused(decisions.NotExpected))
    == decisions.describe(decisions.NotExpected)
  assert trigger.describe_refusal(trigger.JobRefused("an id already used"))
    == "Grind refused the trigger's job: an id already used"
  assert trigger.describe_refusal(trigger.TriesAboveSnoozeLimit(
      tries: 5,
      limit: 2,
    ))
    == "the expectation allows 5 tries, more than one above the triggers' snooze limit of 2"
}
