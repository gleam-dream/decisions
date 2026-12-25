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
import decisions/page
import decisions/store
import decisions/testing
import decisions/vocabulary.{Trigger}
import decisions_postgres
import decisions_postgres/internal/sql
import decisions_postgres/queue
import decisions_postgres/telemetry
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
import grind/job
import grind/testing as grind_testing
import grind/worker
import kit
import pog
import sinal
import sinal/correlation

fn expectation(key: String, tries tries: Int) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("test", key),
    about: kit.ana,
    recommend_by: decisions.Within(duration.hours(1)),
    tries: kit.tries(tries),
  )
}

fn submit(env: kit.Env, triggers, desk, key: String, tries tries: Int) {
  submitting(env, trigger.submit(
    triggers,
    _,
    desk,
    key: kit.key_of(key),
    expectation: expectation(key, tries:),
    job: trigger.job("payload of " <> key),
  ))
}

/// `trigger.submit` in a transaction of its own, as the README shows it.
fn submitting(
  env: kit.Env,
  body: fn(decisions_postgres.Tx) -> Result(a, trigger.SubmitRefusal),
) -> Result(a, trigger.SubmitRefusal) {
  decisions_postgres.transaction_with(
    env.pool,
    lift: fn(error) { trigger.Refused(decisions.StoreFailed(error)) },
    body:,
  )
}

fn recommending(point: String) -> decisions.Outcome(String) {
  decisions.Recommend(kit.bare(kit.proposal(point, kit.ana)))
}

fn down() -> model.Failure {
  model.failure(model.Raised("down"))
}

/// A try that fails every time.
fn failing(_submitted: trigger.Submitted) -> decisions.Outcome(String) {
  decisions.Failed(down())
}

/// The configuration with the triggers' worker, whose every try ends as
/// `try` says.
fn working(
  triggers: trigger.Triggers,
  desk,
  try: fn(trigger.Submitted) -> decisions.Outcome(String),
) -> fn(grind.Config) -> grind.Config {
  observing(triggers, desk, try, trigger.unobserved)
}

/// `working`, with an observer.
fn observing(
  triggers: trigger.Triggers,
  desk,
  try: fn(trigger.Submitted) -> decisions.Outcome(String),
  observe: fn(worker.Context, trigger.Submitted, decisions.Worked(String)) ->
    Nil,
) -> fn(grind.Config) -> grind.Config {
  let worker =
    trigger.worker(
      triggers,
      desk:,
      try: fn(submitted) { fn(_) { try(submitted) } },
      observe:,
    )
  grind.with_worker(_, worker)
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
  let assert Ok(decisions.Open(first)) =
    submit(env, triggers, desk, "k-1", tries: 20)
  assert decisions.attempt_number(first) == 1
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-1", tries: 20)
  assert list.length(kit.jobs(env, trigger.worker_id(desk))) == 1
  // A key another trigger holds is refused, and nothing is admitted.
  let assert Error(trigger.Refused(decisions.ExpectedOtherwise(..))) =
    submitting(env, trigger.submit(
      triggers,
      _,
      desk,
      key: kit.key_of("k-1"),
      expectation: expectation("another", tries: 20),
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
    kit.race(8, 10_000, fn(_) {
      submit(env, triggers, desk, "k-race", tries: 20)
    })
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
  let configure =
    working(triggers, desk, fn(submitted) {
      process.send(payloads, submitted.payload)
      recommending(spec.name)
    })
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-2", tries: 20)
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 1)]
  assert process.receive(payloads, 0) == Ok("payload of k-2")
  let assert decisions.Begun(made) = standing(env, desk, "k-2")
  let assert occurrence.Released(..) = made.status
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
  assert submit(env, triggers, desk, "k-over", tries: 4)
    == Error(trigger.TriesAboveSnoozeLimit(tries: 4, limit: 2))
  assert job_ids(env, trigger.worker_id(desk)) == []
  assert decisions_postgres.transaction(env.pool, decisions.read_record(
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
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, failing),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-at", tries: 3)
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
/// stands, even after the snooze limit was lowered below its tries: the limit
/// is checked only for a key newly expected.
pub fn a_repeated_submit_after_the_limit_is_lowered_answers_the_standing_test() {
  let #(name, store) = kit.store()
  let desk = kit.desk(store, kit.spec("trigger_lowered"))
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(5)
  use env <- kit.run(name, store, kit.options(), [], [])
  let submit_under = fn(triggers) {
    submit(env, triggers, desk, "k-lowered", tries: 4)
  }
  let assert Ok(decisions.Open(_)) = submit_under(triggers)
  let assert Ok(decisions.Open(_)) =
    submit_under(triggers |> trigger.with_snooze_limit(1))
  assert list.length(job_ids(env, trigger.worker_id(desk))) == 1
}

/// A store that stays contended delivers the job again without an
/// outcome. At the snooze limit the key is abandoned, with the last
/// refusal's own reason, in the transaction that ends the job.
pub fn a_contended_store_at_the_snooze_limit_abandons_the_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_contended"), policy: kit.proceed())
  let #(port, handed) =
    contended(store, failing_tries: always, failing_abandons: 0)
  let desk = kit.desk_over(port, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, failing),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-contended", tries: 2)
  let assert [#("business_failed", _)] =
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

/// An abandon the store refuses at the snooze limit is tried again with
/// the job's ending, and the job ends only with its key.
pub fn an_abandon_refused_at_the_snooze_limit_is_tried_again_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("trigger_abandon_fails"), policy: kit.proceed())
  let #(port, handed) =
    contended(store, failing_tries: always, failing_abandons: 1)
  let desk = kit.desk_over(port, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(1)
  use env <- kit.run_configured(
    name,
    store,
    kit.Options(..kit.delivering(), deadline: duration.seconds(2)),
    working(triggers, desk, failing),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-abandon-fails", tries: 2)
  let assert [#("business_failed", _)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(_)),
    ..,
  )) = standing(env, desk, "k-abandon-fails")
  assert abandons(handed) == 2
  // The deliveries that snoozed and the one that met the limit; the
  // abandon tried again made no other.
  assert failed_tries(handed) == 2
  kit.check(env, [desk])
}

/// A failed try that meets the snooze limit, after a contended store
/// used the snoozes before it, abandons the key with the try's own reason
/// and ends the job.
pub fn a_failed_try_at_the_snooze_limit_abandons_the_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_try_at_limit"), policy: kit.proceed())
  let #(port, _) = contended(store, failing_tries: 2, failing_abandons: 0)
  let desk = kit.desk_over(port, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_snooze_limit(2)
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, failing),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-try-at-limit", tries: 3)
  let assert [#("business_failed", _)] =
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

/// The last counted attempt's abandon commits with the job's ending. An
/// abandon the store refuses once is tried again, without running the try
/// again, and the job ends only with its key.
pub fn an_abandon_refused_at_the_last_attempt_is_tried_again_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_last_once"), policy: kit.proceed())
  let #(port, handed) = contended(store, failing_tries: 0, failing_abandons: 1)
  let desk = kit.desk_over(port, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_attempts(1)
  let tries = process.new_subject()
  use env <- kit.run_configured(
    name,
    store,
    kit.Options(..kit.delivering(), deadline: duration.seconds(2)),
    working(triggers, desk, fn(_) {
      process.send(tries, Nil)
      panic as "the model is down"
    }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-last-once", tries: 2)
  let assert [#("business_failed", 1)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    ..,
  )) = standing(env, desk, "k-last-once")
  assert string.starts_with(reason, "set aside: the try raised: ")
  assert abandons(handed) == 2
  assert process.receive(tries, 0) == Ok(Nil)
  assert process.receive(tries, 0) == Error(Nil)
  kit.check(env, [desk])
}

/// A trigger's job cancelled while its try runs leaves the key open: the
/// caller stopped the job, not the expectation.
pub fn a_cancelled_job_leaves_its_key_open_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_cancelled"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_attempts(1)
  let running = process.new_subject()
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, fn(_) {
      let go = process.new_subject()
      process.send(running, go)
      let _ = process.receive(go, 5000)
      panic as "the model is down"
    }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-cancelled", tries: 2)
  let assert Ok(go) = process.receive(running, 5000)
  let assert Ok(_) =
    pog.query("UPDATE \"" <> env.schema <> "\".grind_jobs
       SET cancel_requested_at = clock_timestamp()
       WHERE worker_id = $1 AND state = 'executing'")
    |> pog.parameter(pog.text(trigger.worker_id(desk)))
    |> pog.execute(env.db)
  process.send(go, Nil)
  let assert [#("cancelled", 1)] =
    kit.finished_jobs(env, trigger.worker_id(desk))
  let assert decisions.NotBegun(occurrence.Pending(ended: None, ..)) =
    standing(env, desk, "k-cancelled")
  kit.check(env, [desk])
}

/// The same between two attempts, when Grind runs no ending: the key stays
/// open, and its `recommend_by` still has a wake-up to end it.
pub fn a_job_cancelled_while_it_waits_leaves_its_key_open_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_waiting"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_attempts(5)
    |> trigger.with_attempt_backoff(fn(_) { duration.hours(1) })
  let down = fn(_) { panic as "the model is down" }
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, down),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-waiting", tries: 2)
  let worker_id = trigger.worker_id(desk)
  let assert True =
    kit.eventually(10_000, fn() {
      kit.jobs(env, worker_id) == [#("retryable", 1)]
    })
  let id =
    kit.scalar(
      env.db,
      "SELECT id FROM \"" <> env.schema <> "\".grind_jobs WHERE worker_id = $1",
      [pog.text(worker_id)],
      decode.int,
    )
  let worker =
    trigger.worker(
      triggers,
      desk:,
      try: fn(submitted) { fn(_) { down(submitted) } },
      observe: trigger.unobserved,
    )
  let assert Ok(handle) = grind.bind(env.jobs, worker, id)
  let assert Ok(_) = grind.cancel(env.jobs, handle)
  let assert [#("cancelled", 1)] = kit.jobs(env, worker_id)
  let assert decisions.NotBegun(occurrence.Pending(ended: None, ..)) =
    standing(env, desk, "k-waiting")
  assert kit.scalar(
      env.db,
      "SELECT count(*) FROM decisions_wakes
       WHERE occurrence_id = $1 AND set_aside_at IS NULL",
      [pog.text("k-waiting")],
      decode.int,
    )
    == 1
  kit.check(env, [desk])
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
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_attempts(2)
    |> trigger.with_attempt_backoff(fn(_) { duration.milliseconds(50) })
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, fn(_) { panic as "the model client crashed" }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-6", tries: 20)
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
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, fn(_) { decisions.Abandon("the input is gone") }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-4", tries: 20)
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
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-5", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  // The first delivery and the default ten replays.
  assert expiries_until_uncertain(env, job, 0) == 11
  kit.settle_due(env)
  assert job_state(env, job) == "business_failed"
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    ..,
  )) = standing(env, desk, "k-5")
  assert string.starts_with(reason, "set aside: ")
  kit.check(env, [desk])
}

/// The same with a cancellation pending: no `sweep` brings a trigger back,
/// so the key does not wait for its `recommend_by`.
pub fn a_cancelled_trigger_whose_lease_keeps_expiring_abandons_its_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease_off"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-12", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  assert expiries_until_uncertain(env, job, 0) == 11
  let assert Ok(pog.Returned(count: 1, ..)) =
    pog.query("UPDATE \"" <> env.schema <> "\".grind_jobs
       SET cancel_requested_at = clock_timestamp() WHERE id = $1")
    |> pog.parameter(pog.int(job))
    |> pog.execute(env.db)
  kit.settle_due(env)
  assert job_state(env, job) == "business_failed"
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(_)),
    ..,
  )) = standing(env, desk, "k-12")
  kit.check(env, [desk])
}

@external(erlang, "kit_ffi", "copied_bytes")
fn copied_bytes(term: a) -> Int

/// The worker definition travels with every Grind job it runs, copied a
/// few times per job (ADR 0057). It carries the desk once in its
/// handler, once in its settlement, which reads the key, and once in its
/// ending, which abandons it; the triggers in its handler and its ending,
/// which both admit or time jobs; and little else beside.
pub fn the_worker_carries_its_desk_three_times_and_little_else_test() {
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
  assert copied_bytes(worker)
    <= 3 * copied_bytes(desk) + 2 * copied_bytes(triggers) + 1792
}

/// An entry no codec reads, under `key`, in the transaction `tx`.
fn poison(tx: decisions_postgres.Tx, key: String) -> Nil {
  let assert Ok(_) =
    pog.query(
      "INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event)
       VALUES ($1, 2, clock_timestamp(), 'noted', '{}')",
    )
    |> pog.parameter(pog.text(key))
    |> pog.execute(decisions_postgres.connection(tx))
  Nil
}

/// Why a record was set aside, if it was, and how many of its wake-ups are
/// still pending.
fn record_aside(env: kit.Env, key: String) -> #(option.Option(String), Int) {
  let assert Ok(asides) = queue.set_aside(env.pool, limit: page.size(10_000))
  let reason =
    list.find(asides, fn(aside) { aside.occurrence == kit.key_of(key) })
    |> result.map(fn(aside) { aside.reason })
    |> option.from_result
  let assert Ok(wakes) = kit.within(env, decisions_postgres.inspection().wakes)
  #(reason, list.count(wakes, fn(wake) { wake.occurrence == key }))
}

/// A record that no longer decodes discards its trigger's job at once,
/// without a try. Its key cannot be abandoned, since the abandon reads the
/// same record, so the record is set aside in the transaction that ends the
/// job, as the wake-up worker does with one it finds so.
pub fn a_record_that_does_not_decode_is_set_aside_with_its_job_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_poisoned"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let tries = process.new_subject()
  let configure =
    working(triggers, desk, fn(_) {
      process.send(tries, Nil)
      recommending(spec.name)
    })
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  // The job and an entry no codec reads commit together, so the worker
  // only ever sees the record that does not decode.
  let assert Ok(_) =
    submitting(env, fn(tx) {
      use standing <- result.try(trigger.submit(
        triggers,
        tx,
        desk,
        key: kit.key_of("k-7"),
        expectation: expectation("k-7", tries: 20),
        job: trigger.job(""),
      ))
      poison(tx, "k-7")
      Ok(standing)
    })
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("discarded", 1)]
  assert process.receive(tries, 0) == Error(Nil)
  let assert #(Some(reason), 0) = record_aside(env, "k-7")
  assert string.starts_with(reason, "set aside: the record does not decode")
}

/// Setting that record aside is reported, as when the wake-up worker does
/// it: its own wake-up, which would have reported it, went aside with it.
pub fn a_record_a_trigger_sets_aside_is_reported_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_told"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name)) |> trigger.with_name("billing")
  let #(aside, watch) = kit.watch_aside(spec.name)
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(_) =
    submitting(env, fn(tx) {
      use standing <- result.try(trigger.submit(
        triggers,
        tx,
        desk,
        key: kit.key_of("k-11"),
        expectation: expectation("k-11", tries: 20),
        job: trigger.job(""),
      ))
      poison(tx, "k-11")
      Ok(standing)
    })
  let heard = process.receive(aside, 3000)
  let _ = sinal.detach(watch)
  let assert Ok(event) = heard
  assert #(event.source, event.kind, event.occurrence)
    == #("billing", telemetry.Occurrence, "k-11")
}

/// The same record met by the settlement of a job whose lease kept
/// expiring: the job does not end as if nothing were pending.
pub fn a_settlement_sets_a_record_that_does_not_decode_aside_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease_bad"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-9", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  kit.within(env, poison(_, "k-9"))
  assert expiries_until_uncertain(env, job, 0) == 11
  kit.settle_due(env)
  assert job_state(env, job) == "business_failed"
  let assert #(Some(_), 0) = record_aside(env, "k-9")
}

/// A job whose key holds another point's record is refused `KeyTaken`,
/// which also sets the job aside. That record is sound and not this
/// trigger's, so it is left as it is.
pub fn a_key_another_point_holds_is_not_set_aside_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_mine"), policy: kit.proceed())
  let other = kit.desk(store, kit.spec("trigger_other"))
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  let attempt = fn(_) { fn(_) { recommending(spec.name) } }
  let worker =
    trigger.worker(triggers, desk:, try: attempt, observe: trigger.unobserved)
  use env <- kit.run_configured(name, store, kit.delivering(), fn(config) {
    grind.with_worker(config, worker)
  })
  let assert Ok(_) =
    kit.tx(env, decisions.expect(
      other,
      _,
      key: kit.key_of("k-10"),
      expectation: expectation("k-10", tries: 3),
    ))
  let assert Ok(_) =
    grind.submit(
      env.jobs,
      job.new(
        worker,
        trigger.Work(trigger.Submitted(key: kit.key_of("k-10"), payload: "")),
      ),
    )
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("discarded", 1)]
  assert record_aside(env, "k-10") == #(None, 1)
  let assert decisions.NotBegun(occurrence.Pending(ended: None, ..)) =
    standing(env, other, "k-10")
}

/// Grind's settlement of a job whose lease kept expiring, on a key that
/// was recommended meanwhile, leaves the key as it is and ends the job
/// succeeded.
pub fn the_settlement_of_a_recommended_key_confirms_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease_done"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-8", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  let assert Ok(decisions.Made(..)) =
    decisions.work(
      desk,
      in: decisions_postgres.transaction(env.pool, _),
      key: kit.key_of("k-8"),
      try: fn(_) { recommending(spec.name) },
    )
  // The first delivery and the default ten replays.
  assert expiries_until_uncertain(env, job, 0) == 11
  kit.settle_due(env)
  assert job_state(env, job) == "succeeded"
  let assert decisions.Begun(_) = standing(env, desk, "k-8")
  kit.check(env, [desk])
}

/// The same for a key that ended without a recommendation: there is nothing
/// to give up, so the job does not fail.
pub fn the_settlement_of_an_ended_key_confirms_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease_ended"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-13", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  let assert Ok(decisions.Ended(_)) =
    kit.tx(env, decisions.abandon(
      desk,
      _,
      key: kit.key_of("k-13"),
      reason: "no longer needed",
    ))
  assert expiries_until_uncertain(env, job, 0) == 11
  kit.settle_due(env)
  assert job_state(env, job) == "succeeded"
  kit.check(env, [desk])
}

/// The same for a key whose `recommend_by` passed while its wake-up has not
/// come: the key has lapsed, so there is nothing to give up either. The
/// worker's store reads its clock two hours ahead.
pub fn the_settlement_of_a_lapsed_key_confirms_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_lease_lapsed"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let later =
    decisions_postgres.with_clock_offset(store, duration.hours(2))
    |> kit.desk(spec)
  let triggers = trigger.new(grind.named(name))
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, later, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-14", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  assert expiries_until_uncertain(env, job, 0) == 11
  let assert decisions.NotBegun(occurrence.Pending(ended: None, ..)) =
    standing(env, desk, "k-14")
  kit.settle_due(env)
  assert job_state(env, job) == "succeeded"
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.DeadlinePassed),
    ..,
  )) = standing(env, desk, "k-14")
  kit.check(env, [later])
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
      kit.expire_lease(env, job)
      expiries_until_uncertain(env, job, done + 1)
    }
  }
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
  let runs = new_counter(1, [])
  let observed = process.new_subject()
  let configure =
    observing(
      triggers,
      desk,
      fn(_) {
        add(runs, 1, 1)
        case get(runs, 1) {
          1 -> decisions.Failed(down())
          _ -> recommending(spec.name)
        }
      },
      fn(context, submitted, worked) {
        process.send(observed, #(
          correlation.to_string(worker.correlation(context)),
          submitted.payload,
          worked,
        ))
      },
    )
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let correlated = correlation.unique()
  let assert Ok(decisions.Open(_)) =
    submitting(env, trigger.submit(
      triggers,
      _,
      desk,
      key: kit.key_of("k-obs"),
      expectation: expectation("k-obs", tries: 20),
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
  let configure =
    observing(
      triggers,
      desk,
      fn(_) {
        add(runs, 1, 1)
        recommending(spec.name)
      },
      fn(_, _, _) { panic as "the event sink is down" },
    )
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-obs-r", tries: 20)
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
pub fn failed_tries_are_snoozed_uncounted_even_when_the_observer_raises_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("trigger_obs_open"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let triggers =
    trigger.new(grind.named(name))
    |> trigger.with_attempts(1)
    |> trigger.with_backoff(fn(_) { duration.milliseconds(10) })
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    observing(triggers, desk, failing, fn(_, _, _) {
      panic as "the event sink is down"
    }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-obs-open", tries: 3)
  assert kit.finished_jobs(env, trigger.worker_id(desk)) == [#("succeeded", 3)]
  let assert decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.GaveUp(gave_up)),
    attempts:,
    ..,
  )) = standing(env, desk, "k-obs-open")
  assert gave_up.cause == down().cause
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
    submitting(env, trigger.submit(
      triggers,
      _,
      desk,
      key: kit.key_of(key),
      expectation: expectation(key, tries: 20),
      job: trigger.job(key) |> trigger.with_job_id(id),
    ))
  }
  let unknown = fn(key: String) {
    decisions_postgres.transaction(env.pool, decisions.read_record(
      desk,
      _,
      key: kit.key_of(key),
    ))
  }
  let assert Ok(decisions.Open(_)) = submit_as("k-id-1", "order:42")
  let assert Error(trigger.JobRefused(_)) = submit_as("k-id-2", "order:42")
  let assert Error(trigger.JobRefused(_)) = submit_as("k-id-3", "")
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
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, failing),
  )
  let started = kit.monotonic_us()
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-backoff", tries: 4)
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
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, failing),
  )
  let started = kit.monotonic_us()
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-redeliver", tries: 2)
  let assert [#("business_failed", _)] =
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
  use env <- kit.run_configured(
    name,
    store,
    kit.options(),
    working(triggers, desk, fn(_) { recommending(spec.name) }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-replays", tries: 20)
  let assert [job] = job_ids(env, trigger.worker_id(desk))
  assert expiries_until_uncertain(env, job, 0) == 3
  kit.settle_due(env)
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
  let seen = process.new_subject()
  let configure =
    observing(
      triggers,
      desk,
      failing,
      fn(context, submitted: trigger.Submitted, worked) {
        let pool = sql.pool_of(worker.connection(context))
        let assert Ok(record) =
          decisions_postgres.transaction(pool, decisions.read_record(
            desk,
            _,
            key: submitted.key,
          ))
        process.send(seen, #(worked, record))
      },
    )
  use env <- kit.run_configured(name, store, kit.delivering(), configure)
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-obs-first", tries: 2)
  let assert [#("business_failed", _)] =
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
  use env <- kit.run_configured(
    name,
    store,
    kit.delivering(),
    working(triggers, desk, fn(_) { panic as "the model is down" }),
  )
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-attempt-backoff", tries: 20)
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

/// What a store and its triggers start from: 20 counted attempts for each
/// kind of job, and a delivery the store contends is tried again after 2
/// seconds until it was snoozed 1 000 times. (The default ten lease replays
/// are counted where a lease keeps expiring, above and in
/// `lease_expiry_test`.)
pub fn a_store_and_its_triggers_start_from_the_same_limits_test() {
  let #(name, store) = kit.store()
  let followed =
    kit.Spec(..kit.spec("defaults_followed"), policy: kit.proceed())
  let store = decisions_postgres.following(store, followed.name)
  let #(port, _) = contended(store, failing_tries: always, failing_abandons: 0)
  let awaited = kit.spec("defaults_trigger")
  let desk = kit.desk_over(port, awaited)
  let triggers = trigger.new(grind.named(name))
  let wakers = [
    #(awaited.name, fn(_, _) { Error(decisions.StoreFailed(contention)) }),
  ]
  let followers = [
    #(followed.name, fn(_, _) {
      Error(decisions.DeskRefused(decisions.StoreFailed(contention)))
    }),
  ]
  use env <- kit.run(name, store, kit.options(), wakers, followers)
  let assert Error(trigger.TriesAboveSnoozeLimit(tries: 1002, limit: 1000)) =
    submit(env, triggers, desk, "k-too-many", tries: 1002)
  let assert Ok(decisions.Open(_)) =
    submit(env, triggers, desk, "k-defaults", tries: 20)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(
      kit.desk(store, followed),
      _,
      kit.proposal(followed.name, kit.ana),
    ))
  // The expectation's own wake-up, at its `recommend_by`, comes first.
  let assert Ok(jobs) = admin.list(env.jobs, admin.query(limit: 10))
  assert list.map(jobs, fn(job) { #(job.worker_id, job.max_attempts) })
    == [
      #("decisions.wake", 20),
      #(trigger.worker_id(desk), 20),
      #("decisions.settlement", 20),
    ]
  let context =
    grind_testing.context(job_id: 1, attempt: 1)
    |> grind_testing.with_connection(env.db)
  let triggered =
    trigger.worker(
      triggers,
      desk:,
      try: fn(submitted) { fn(_) { failing(submitted) } },
      observe: trigger.unobserved,
    )
  let assert Ok(worker.Snoozed(after:, ..)) =
    grind_testing.perform_with(
      triggered,
      context,
      trigger.Work(trigger.Submitted(kit.key_of("k-defaults"), "")),
    )
  assert after == duration.seconds(2)
  // Grind keeps the limit: a wake-up and a notice delivered again for the
  // thousandth time wait 2 seconds more, and the next time they end.
  let delivered_after = fn(snoozes) {
    let assert Ok(_) =
      pog.query("UPDATE \"" <> env.schema <> "\".grind_jobs
         SET snooze_count = $1, available_at = clock_timestamp()
         WHERE worker_id IN ('decisions.wake', 'decisions.settlement')")
      |> pog.parameter(pog.int(snoozes))
      |> pog.execute(env.db)
    let assert Ok(_) =
      grind_testing.drain(
        env.jobs,
        queue: decisions_postgres.default_queue,
        limit: 2,
        within: duration.seconds(10),
      )
    let assert Ok(returned) =
      pog.query("SELECT state, extract(epoch FROM
           available_at - clock_timestamp()) > 1 FROM \"" <> env.schema <> "\".grind_jobs
         WHERE worker_id IN ('decisions.wake', 'decisions.settlement')
           AND input->'set_aside' IS NULL")
      |> pog.returning({
        use state <- decode.field(0, decode.string)
        use waits <- decode.field(1, decode.bool)
        decode.success(#(state, waits))
      })
      |> pog.execute(env.db)
    returned.rows
  }
  assert delivered_after(999) == [#("scheduled", True), #("scheduled", True)]
  assert delivered_after(1000)
    == [#("business_failed", False), #("business_failed", False)]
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
