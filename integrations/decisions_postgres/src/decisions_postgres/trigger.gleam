//// A trigger's door on PostgreSQL (ADR 0101): `submit` expects a
//// recommendation under a key and admits the key's Grind job in the
//// caller's transaction, once; `worker` runs `decisions.work` with the
//// application's try for each job. Every trigger worked has an
//// expectation, and every expectation has its end: a try that fails is
//// delivered again until the expectation's tries give up, and a job set
//// aside abandons its key, with the reason, so the expectation ends now,
//// with its notice, instead of lapsing silently at `recommend_by`.
////
//// ```gleam
//// // Where the trigger arrives, in the transaction that learnt of it:
//// trigger.submit(triggers, tx, desk, key:, expectation:, payload:)
////
//// // On every node that works the point's triggers:
//// grind.with_worker(config, trigger.worker(triggers, desk:, try: fn(submitted) {
////   isolated.try(..)  // or any fn(Attempt) -> Outcome(o)
//// }))
//// ```

import decisions.{
  type Attempt, type Desk, type Expectation, type Key, type Outcome,
  type Refusal, type Standing,
}
import decisions/ending
import decisions/store
import decisions/tries
import decisions_postgres.{type Tx}
import decisions_postgres/internal/sql
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/result
import gleam/time/duration
import grind
import grind/abandoned.{type Abandoned}
import grind/job
import grind/worker

/// Where triggers' jobs are admitted, how many counted attempts each
/// gets and how many times each may be delivered again without an
/// outcome. Build it with `new`; `grind.named` gives a handle that is
/// valid before the runtime starts.
pub opaque type Triggers {
  Triggers(jobs: grind.Grind, queue: String, attempts: Int, snooze_limit: Int)
}

/// Triggers admitted through `jobs`, in the queue
/// `decisions_postgres.default_queue`, with 20 counted attempts each and
/// a snooze limit of 1 000.
pub fn new(jobs: grind.Grind) -> Triggers {
  Triggers(
    jobs:,
    queue: decisions_postgres.default_queue,
    attempts: 20,
    snooze_limit: 1000,
  )
}

/// Run the trigger jobs in `queue`; the workers built from these
/// triggers run in it too.
pub fn with_queue(triggers: Triggers, queue: String) -> Triggers {
  Triggers(..triggers, queue:)
}

/// How many counted attempts a trigger's job gets before it is set aside
/// and its key abandoned; 20 unless set, at least 1. A try that raises,
/// and a refusal `decisions.handling` says `Backoff` for, each count one.
/// A try that fails is not counted: it is delivered again after a backoff
/// (one second, doubled after each failure, at most 64), and the
/// expectation's tries end the key, given up with the last failure. Grind
/// records a job's attempt limit when the job is admitted, so set it on
/// the triggers that `submit` admits with.
pub fn with_attempts(triggers: Triggers, attempts: Int) -> Triggers {
  Triggers(..triggers, attempts: int.max(1, attempts))
}

/// How many times a trigger's job may be delivered again without an
/// outcome (a failed try with tries left, a store that stays contended or
/// unavailable) before it is set aside and its key abandoned; 1 000 unless
/// set, at least 1. Each is a Grind snooze, which uses no attempt. It
/// bounds how long one job keeps a key's work going, not the key's tries:
/// `submit` refuses an expectation with more than one try above the limit.
pub fn with_snooze_limit(triggers: Triggers, limit: Int) -> Triggers {
  Triggers(..triggers, snooze_limit: int.max(1, limit))
}

/// Why `submit` admitted nothing.
pub type SubmitRefusal {
  /// The desk refused: `expect`, or the job's admission
  /// (`StoreFailed(Unavailable)`).
  Refused(refusal: Refusal)
  /// The expectation allows more tries than one above the triggers'
  /// snooze limit. Each failed try before the last is one delivery without
  /// an outcome (the last ends the key given up), so the limit would
  /// abandon the key before its tries gave up. Refused for a key newly
  /// expected only; roll the transaction back, and nothing commits.
  TriesAboveSnoozeLimit(tries: Int, limit: Int)
}

/// A trigger's job: the key the trigger is expected under, and the
/// application's payload, as `submit` was given it.
pub type Submitted {
  Submitted(key: Key, payload: String)
}

/// The Grind worker id of `desk`'s triggers: one worker per point.
pub fn worker_id(desk: Desk(o, k, Tx)) -> String {
  "decisions.trigger:" <> decisions.name(decisions.point_of(desk))
}

/// Admit a trigger for `desk`'s point, in the caller's transaction (the
/// one that learnt of it), with `decisions.admit`: expect a recommendation
/// under `key`, and admit the trigger's job with `payload` when the key is
/// newly expected. Answers where the key stands.
///
/// An expectation whose tries exceed the snooze limit
/// (`with_snooze_limit`) by more than one is refused
/// `TriesAboveSnoozeLimit` when the key is newly expected, and nothing
/// commits once the caller's transaction rolls back: its failed tries
/// would reach the limit, and the key would end abandoned instead of given
/// up. The last try's failure ends the key without a delivery again, so
/// one try above the limit is admitted. A key already expected answers
/// where it stands, as below, even after the limit was lowered.
///
/// Safe to repeat: a key already expected, recommended or ended gets no
/// second job, and `expect` still applies an earlier deadline. A refusal
/// of `expect` (`ExpectedOtherwise`, `KeyTaken`, ...) admits nothing. A job
/// that cannot be admitted is refused `StoreFailed(Unavailable)`, so the
/// expectation is not written either. A desk refusal comes back as
/// `Refused(refusal)`: return it from the transaction to roll it back.
pub fn submit(
  triggers: Triggers,
  tx: Tx,
  desk: Desk(o, k, Tx),
  key key: Key,
  expectation expectation: Expectation,
  payload payload: String,
) -> Result(Standing(o), SubmitRefusal) {
  let tries = tries.count(decisions.expectation_tries(expectation))
  let limit = triggers.snooze_limit
  let over = tries > limit + 1
  // The limit is checked in `enqueue`, which `admit` runs only for a key
  // newly expected: a repeat answers where the key stands, whatever the
  // limit is now.
  decisions.admit(desk, tx, key:, expectation:, enqueue: fn() {
    use <- bool.guard(over, Error(over_the_limit))
    job.new(definition(triggers, desk, never_runs), Submitted(key:, payload:))
    |> job.with_queue(triggers.queue)
    |> grind.submit_in(triggers.jobs, decisions_postgres.connection(tx), _)
    |> result.replace(Nil)
    |> result.map_error(fn(error) {
      decisions.StoreFailed(store.Unavailable(
        "the trigger's job was not admitted: "
        <> grind.describe_submit_error(error),
      ))
    })
  })
  |> result.map_error(fn(refusal) {
    case over && refusal == over_the_limit {
      True -> TriesAboveSnoozeLimit(tries:, limit:)
      False -> Refused(refusal)
    }
  })
}

/// What `enqueue` answers, inside `admit`, for the refusal `submit` gives
/// as `TriesAboveSnoozeLimit`: only `enqueue` knows the key is newly
/// expected, and `admit` passes its refusal through as it is.
const over_the_limit =
  decisions.StoreFailed(
    store.Conflict("decisions_postgres/trigger: tries above the snooze limit"),
  )

/// The Grind worker that works `desk`'s triggers. Register it with
/// `grind.with_worker` on every node that should work them, with the
/// `Triggers` that `submit` admits with. For each job, `try(submitted)`
/// is the try `decisions.work` makes; it runs outside any transaction.
///
/// - The key is recommended, or has ended (a try that abandoned it, a
///   newer event that superseded it, its `recommend_by` passed): the job
///   succeeds. A job delivered again after that finds the key where it
///   left it, and does nothing.
/// - The try failed (its failure is on the record): the job is snoozed,
///   one second after the first failure, doubled after each, at most 64,
///   and not counted; the expectation's tries end the key, given up with
///   the last failure, and the delivery after that succeeds.
/// - The try raised: the attempt is counted and retried with Grind's
///   backoff (the registered worker's retry policy).
/// - A refusal is acted on by `decisions.handling`: `Redeliver` snoozes
///   the job for 2 seconds without counting; `Backoff` counts; `Drop`
///   ends it succeeded; `SetAside` sets it aside at once.
/// - A job snoozed `with_snooze_limit` times that would be snoozed again
///   is set aside instead: the key is abandoned, with the reason and the
///   last delivery's own, and the
///   job discarded, so it never ends on Grind's own snooze limit with the
///   key still open. An abandon the store refuses there is a counted
///   failure instead: the job is retried, and each delivery at the limit
///   tries the abandon again, until one commits or the last counted
///   attempt; a store that refuses them all leaves the key to lapse at
///   its `recommend_by`.
/// - On the last counted attempt (`with_attempts`), or when set aside, the
///   key is abandoned (`Abandon("set aside: " <> reason)`) and the job
///   ends failed: the expectation ends now, with its notice.
///
/// An attempt whose lease expires (its node died, or the try hung) is
/// replayed up to 10 times. When those replays are used up, Grind holds
/// the job uncertain and its settlement abandons the key in Grind's own
/// transaction, so the abandon and Grind's decision commit together, and
/// the job ends failed. A key no longer open is left as it is.
pub fn worker(
  triggers: Triggers,
  desk desk: Desk(o, k, Tx),
  try try: fn(Submitted) -> fn(Attempt) -> Outcome(o),
) -> worker.Worker(Submitted, String, String) {
  definition(triggers, desk, fn(context, submitted) {
    deliver(triggers, desk, try, context, submitted)
  })
  |> decisions_postgres.with_settlement(fn(tx, job) { settle(desk, tx, job) })
}

fn definition(
  triggers: Triggers,
  desk: Desk(o, k, Tx),
  handle: fn(worker.Context, Submitted) -> worker.Response(String, String),
) -> worker.Worker(Submitted, String, String) {
  worker.responding(
    worker_id(desk),
    input: worker.codec(
      worker.infallible(fn(submitted: Submitted) {
        json.object([
          #("key", json.string(decisions.key_to_string(submitted.key))),
          #("payload", json.string(submitted.payload)),
        ])
      }),
      {
        use key <- decode.field("key", key_decoder())
        use payload <- decode.field("payload", decode.string)
        decode.success(Submitted(key:, payload:))
      },
    ),
    output: text_codec(),
    handle:,
  )
  |> worker.with_queue(triggers.queue)
  |> worker.with_error_codec(text_codec())
  |> worker.with_abandonment(worker.ReplayAfterLeaseExpiry(10))
  |> worker.with_max_attempts(triggers.attempts)
  // One snooze more than the limit, so the handler abandons the key at
  // the limit before Grind would end the job with the key still open.
  |> worker.with_max_snoozes(triggers.snooze_limit + 1)
}

fn key_decoder() -> decode.Decoder(Key) {
  use text <- decode.then(decode.string)
  case decisions.key(text) {
    Ok(key) -> decode.success(key)
    Error(_) -> {
      let assert Ok(zero) = decisions.key("-")
      decode.failure(zero, "Key")
    }
  }
}

fn text_codec() -> worker.Codec(String) {
  worker.codec(worker.infallible(json.string), decode.string)
}

fn never_runs(
  _context: worker.Context,
  _input: Submitted,
) -> worker.Response(String, String) {
  worker.Failed("this definition only submits jobs")
}

fn deliver(
  triggers: Triggers,
  desk: Desk(o, k, Tx),
  try: fn(Submitted) -> fn(Attempt) -> Outcome(o),
  context: worker.Context,
  submitted: Submitted,
) -> worker.Response(String, String) {
  let pool = sql.pool_of(worker.connection(context))
  let last = worker.attempt(context) >= worker.max_attempts(context)
  // Delivered again without an outcome as often as the limit allows: the
  // key is abandoned, with the reason, and the job discarded. An abandon
  // the store refuses is a counted failure, so the job's counted attempts
  // take over; a store that refuses every abandon until they run out
  // leaves the key to lapse at its `recommend_by`.
  let again = fn(after, reason) {
    case worker.snooze_count(context) >= triggers.snooze_limit {
      False -> worker.Snoozed(after:, reason:)
      True -> {
        // The last delivery's own reason stays: a store that kept failing
        // says so.
        let reason =
          "delivered again "
          <> int.to_string(triggers.snooze_limit)
          <> " times without an outcome; the last: "
          <> reason
        case abandon(desk, pool, submitted, reason) {
          Ok(Nil) -> worker.Discarded(reason)
          // A counted failure. On the last attempt the key is abandoned
          // once more with the limit's reason: the failed abandon is the
          // job's story, not the key's.
          Error(failed) -> {
            case last {
              True -> {
                let _ = abandon(desk, pool, submitted, reason)
                Nil
              }
              False -> Nil
            }
            worker.Failed(reason <> "; abandoning the key failed: " <> failed)
          }
        }
      }
    }
  }
  let worked =
    sql.rescue(fn() {
      decisions.work(
        desk,
        in: decisions_postgres.refusing(pool, _),
        key: submitted.key,
        try: try(submitted),
      )
    })
  case worked {
    Ok(Ok(decisions.Recommended(_))) -> worker.Succeeded("recommended")
    Ok(Ok(decisions.Ended(cause))) ->
      worker.Succeeded("ended: " <> ending.describe(cause))
    // Not counted against the job's attempts: the expectation's tries
    // end the key, given up with the last failure.
    Ok(Ok(decisions.Open(next))) -> {
      let number = decisions.attempt_number(next)
      again(
        again_after(number - 1),
        "the try failed; try " <> int.to_string(number) <> " is open",
      )
    }
    Error(raised) ->
      counted(desk, pool, submitted, "the try raised: " <> raised, last)
    Ok(Error(refusal)) -> {
      let reason = decisions.describe(refusal)
      case decisions.handling(decisions.DeskRefused(refusal)) {
        decisions.Redeliver -> again(duration.seconds(2), reason)
        decisions.Backoff -> counted(desk, pool, submitted, reason, last)
        decisions.Drop -> worker.Succeeded("done: " <> reason)
        decisions.SetAside -> {
          let _ = abandon(desk, pool, submitted, reason)
          worker.Discarded(reason)
        }
      }
    }
  }
}

/// How long a trigger waits after `failures` failed tries: one second,
/// doubled after each, at most 64.
fn again_after(failures: Int) -> duration.Duration {
  // 2^6 is the cap: clamp the exponent, not the power, so a key with many
  // tries never builds a large number.
  duration.seconds(power_of_two(int.clamp(failures - 1, min: 0, max: 6)))
}

fn power_of_two(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 2 * power_of_two(n - 1)
  }
}

/// A counted failure: retried after a backoff; on the last attempt the
/// key is abandoned and the job ends failed.
fn counted(
  desk: Desk(o, k, Tx),
  pool: decisions_postgres.Pool,
  submitted: Submitted,
  reason: String,
  last: Bool,
) -> worker.Response(String, String) {
  case last {
    False -> Nil
    True -> {
      let _ = abandon(desk, pool, submitted, reason)
      Nil
    }
  }
  worker.Failed(reason)
}

/// Abandon the key, in a transaction of its own. A key no longer open is
/// left as it is. A store that fails is the error, described: the caller
/// that can still deliver the job again counts it; the last counted
/// attempt and a job set aside leave the key to lapse at its
/// `recommend_by`.
fn abandon(
  desk: Desk(o, k, Tx),
  pool: decisions_postgres.Pool,
  submitted: Submitted,
  reason: String,
) -> Result(Nil, String) {
  case
    decisions_postgres.refusing(pool, abandoning(desk, _, submitted, reason))
  {
    Error(decisions.StoreFailed(_) as refusal) ->
      Error(decisions.describe(refusal))
    _ -> Ok(Nil)
  }
}

fn abandoning(
  desk: Desk(o, k, Tx),
  tx: Tx,
  submitted: Submitted,
  reason: String,
) -> Result(Standing(o), Refusal) {
  decisions.abandon(
    desk,
    tx,
    key: submitted.key,
    reason: "set aside: " <> reason,
  )
}

/// Grind's settlement of a job its lease expiries used up: abandon the
/// key in Grind's transaction. A store failure asks Grind to try later.
fn settle(
  desk: Desk(o, k, Tx),
  tx: Tx,
  job: Abandoned(Submitted),
) -> Result(worker.Settlement(String, String), String) {
  let reason =
    "abandoned after "
    <> int.to_string(abandoned.replays(job))
    <> " replays: each delivery died with its node or outlived its lease"
  case abandoning(desk, tx, abandoned.input(job), reason) {
    Error(decisions.StoreFailed(_) as refusal) ->
      Error(decisions.describe(refusal))
    Ok(decisions.Ended(ending.Abandoned(_))) ->
      Ok(worker.ConfirmFailure("set aside: " <> reason))
    _ -> Ok(worker.ConfirmSuccess("nothing pending"))
  }
}
