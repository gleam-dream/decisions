//// What the workers' declared settlement decides for a wake-up or notice
//// whose Grind job an abandoned attempt left `uncertain`: it replays a
//// pending delivery a bounded number of times and then sets its row aside,
//// and it ends a job with nothing left to deliver or a cancellation
//// pending.
////
//// The abandoned job is built with `grind/testing.abandoned` and handed to
//// the settlement function directly, with the store's rows real, so no
//// test reaches into Grind's tables. `lease_expiry_test` runs the same
//// settlement through Grind's own lease-expiry recovery.

import decisions
import decisions_postgres
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import grind
import grind/abandoned.{type Abandoned}
import grind/testing
import grind/worker
import kit
import pog

/// The lease-expiry replays Grind gives both workers before it holds a job
/// uncertain.
const replays = 10

/// An abandoned job after Grind's replays and `authorized` replays the
/// settlement authorised.
fn held(job: Int, input: input, authorized: Int) -> Abandoned(input) {
  testing.abandoned(job_id: job, input:, attempt_id: 1)
  |> testing.with_replays(replays)
  |> testing.with_authorized_replays(authorized)
}

/// The wake-up row of an occurrence: its job and its set-aside reason.
fn wake_row(env: kit.Env, occurrence: String) -> #(Int, Option(String)) {
  row(
    env,
    "SELECT job_id, set_aside_reason FROM decisions_wakes
     WHERE occurrence_id = $1",
    occurrence,
  )
}

/// The undelivered notice row of an occurrence: its job and its set-aside
/// reason.
fn notice_row(env: kit.Env, occurrence: String) -> #(Int, Option(String)) {
  row(
    env,
    "SELECT job_id, set_aside_reason FROM decisions_settled
     WHERE occurrence_id = $1 AND delivered_at IS NULL",
    occurrence,
  )
}

fn row(
  env: kit.Env,
  sql: String,
  occurrence: String,
) -> #(Int, Option(String)) {
  let assert Ok(pog.Returned(rows: [found], ..)) =
    pog.query(sql)
    |> pog.parameter(pog.text(occurrence))
    |> pog.returning({
      use job <- decode.field(0, decode.int)
      use reason <- decode.field(1, decode.optional(decode.string))
      decode.success(#(job, reason))
    })
    |> pog.execute(env.db)
  found
}

/// A held occurrence with a wake-up an hour away, its wake-up's job, and
/// the job's input. No consumer runs the job.
fn with_wake_up(
  body: fn(kit.Env, String, Int, decisions_postgres.WakeJob) -> a,
) -> a {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("abandoned_settle_wake"),
      policy: kit.proceed(),
      hold: Some(duration.hours(1)),
    )
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [decisions.waker(desk)], [])
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let occurrence = decisions.key_to_string(waiting.id)
  let #(job, _) = wake_row(env, occurrence)
  let assert Ok(handle) =
    grind.bind(env.jobs, decisions_postgres.wake_worker(store, []), job)
  let assert Ok(input) = grind.arguments(env.jobs, handle)
  body(env, occurrence, job, input)
}

/// A settled occurrence of a followed point, its undelivered notice's job,
/// and the job's input. No consumer runs the job.
fn with_notice(
  body: fn(kit.Env, String, Int, decisions_postgres.NoticeJob) -> a,
) -> a {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("abandoned_settle_notice"), policy: kit.proceed())
  let store = decisions_postgres.following(store, spec.name)
  let desk = kit.desk(store, spec)
  let follower = #(spec.name, fn(_tx, _id) { Ok(Nil) })
  use env <- kit.run(name, store, kit.options(), [], [follower])
  let assert Ok(released) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let occurrence = decisions.key_to_string(released.id)
  let #(job, _) = notice_row(env, occurrence)
  let assert Ok(handle) =
    grind.bind(
      env.jobs,
      decisions_postgres.settlement_worker(store, [follower]),
      job,
    )
  let assert Ok(input) = grind.arguments(env.jobs, handle)
  body(env, occurrence, job, input)
}

/// Delivery is idempotent, so an abandoned wake-up whose row is still
/// pending is delivered again, up to the bound, and its row is untouched.
pub fn a_pending_abandoned_wake_up_is_replayed_up_to_the_bound_test() {
  use env, occurrence, job, input <- with_wake_up
  assert decisions_postgres.settle_wake(env.db, held(job, input, 0))
    == Ok(worker.AuthorizeReplay)
  assert decisions_postgres.settle_wake(
      env.db,
      held(job, input, decisions_postgres.authorized_replay_limit - 1),
    )
    == Ok(worker.AuthorizeReplay)
  assert wake_row(env, occurrence) == #(job, None)
}

/// Once the authorised replays are used up, the wake-up's row is set aside
/// in the settlement's transaction, and the job ends failed with the same
/// reason, which counts both kinds of replay.
pub fn a_wake_up_abandoned_past_the_bound_is_set_aside_test() {
  use env, occurrence, job, input <- with_wake_up
  let assert Ok(worker.ConfirmFailure(reason)) =
    decisions_postgres.settle_wake(
      env.db,
      held(job, input, decisions_postgres.authorized_replay_limit),
    )
  assert string.contains(
    reason,
    "abandoned after 10 replays and 3 authorised replays",
  )
  assert wake_row(env, occurrence) == #(job, Some(reason))
}

/// The same for a settlement notice: replayed while pending, set aside
/// past the bound.
pub fn a_notice_abandoned_past_the_bound_is_set_aside_test() {
  use env, occurrence, job, input <- with_notice
  assert decisions_postgres.settle_notice(env.db, held(job, input, 0))
    == Ok(worker.AuthorizeReplay)
  let assert Ok(worker.ConfirmFailure(reason)) =
    decisions_postgres.settle_notice(
      env.db,
      held(job, input, decisions_postgres.authorized_replay_limit),
    )
  assert string.contains(reason, "abandoned")
  assert notice_row(env, occurrence) == #(job, Some(reason))
}

/// A row no longer pending (here: the wake-up was cancelled) leaves
/// nothing to deliver: the job ends succeeded, as a delivery that finds
/// nothing pending does.
pub fn an_abandoned_wake_up_with_nothing_pending_succeeds_test() {
  use env, occurrence, job, input <- with_wake_up
  let assert Ok(_) =
    pog.query("DELETE FROM decisions_wakes WHERE occurrence_id = $1")
    |> pog.parameter(pog.text(occurrence))
    |> pog.execute(env.db)
  assert decisions_postgres.settle_wake(env.db, held(job, input, 0))
    == Ok(worker.ConfirmSuccess("nothing pending"))
}

/// A notice already delivered leaves nothing to deliver either.
pub fn an_abandoned_notice_already_delivered_succeeds_test() {
  use env, occurrence, job, input <- with_notice
  let assert Ok(pog.Returned(count: 1, ..)) =
    pog.query(
      "UPDATE decisions_settled SET delivered_at = clock_timestamp()
       WHERE occurrence_id = $1",
    )
    |> pog.parameter(pog.text(occurrence))
    |> pog.execute(env.db)
  assert decisions_postgres.settle_notice(env.db, held(job, input, 0))
    == Ok(worker.ConfirmSuccess("nothing pending"))
}

/// Grind declines a replay under a pending cancellation, so the
/// settlement does not ask for one, even past the bound: the job ends
/// failed and the row stays pending for `sweep` to give a new job.
pub fn a_cancelled_abandoned_wake_up_ends_and_its_row_stays_pending_test() {
  use env, occurrence, job, input <- with_wake_up
  let cancelled = fn(authorized) {
    held(job, input, authorized)
    |> testing.with_cancellation_requested(True)
  }
  let assert Ok(worker.ConfirmFailure(reason)) =
    decisions_postgres.settle_wake(env.db, cancelled(0))
  assert string.contains(reason, "cancellation")
  let assert Ok(worker.ConfirmFailure(past_the_bound)) =
    decisions_postgres.settle_wake(
      env.db,
      cancelled(decisions_postgres.authorized_replay_limit),
    )
  assert past_the_bound == reason
  assert wake_row(env, occurrence) == #(job, None)
}
