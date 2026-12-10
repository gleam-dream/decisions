//// A trigger's door on PostgreSQL (ADR 0101): `submit` expects a
//// recommendation under a key and admits the key's Grind job in the
//// caller's transaction, once; `worker` runs `decisions.work` with the
//// application's try for each job. Every trigger worked has an
//// expectation, and every expectation has its end: a try that fails is
//// delivered again until the expectation's tries give up, and a job set
//// aside abandons its key, with the reason, so the expectation ends now,
//// with its notice, instead of lapsing silently at `recommend_by`.
////
//// The application may name the Grind job and carry its correlation
//// (`job`, `with_job_id`, `with_correlation`), and observe what each
//// delivery's `work` answered (`worker`'s `observe`), to emit its own events
//// for the try its delivery ran (ADR 0102).
////
//// ```gleam
//// // Where the trigger arrives, in the transaction that learnt of it:
//// trigger.submit(triggers, tx, desk, key:, expectation:, job: trigger.job(payload))
////
//// // On every node that works the point's triggers:
//// grind.with_worker(config, trigger.worker(triggers, desk:, try: fn(submitted) {
////   isolated.try(..)  // or any fn(Attempt) -> Outcome(o)
//// }, observe: trigger.unobserved))
//// ```

import decisions.{
  type Attempt, type Desk, type Expectation, type Key, type Outcome,
  type Refusal, type Standing, type Worked,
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
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/duration.{type Duration}
import grind
import grind/abandoned.{type Abandoned}
import grind/job as grind_job
import grind/worker
import sinal/correlation.{type Correlation}

/// Where triggers' jobs are admitted, how many counted attempts each
/// gets, how many times each may be delivered again without an outcome
/// and how long it waits before it is, and how often a delivery whose
/// lease expired is replayed. Build it with `new`; `grind.named` gives a
/// handle that is valid before the runtime starts.
pub opaque type Triggers {
  Triggers(
    jobs: grind.Grind,
    queue: String,
    attempts: Int,
    snooze_limit: Int,
    backoff: fn(Int) -> Duration,
    attempt_backoff: Option(fn(Int) -> Duration),
    redeliver_after: Duration,
    lease_replays: Int,
  )
}

/// Triggers admitted through `jobs`, in the queue
/// `decisions_postgres.default_queue`, with 20 counted attempts each, a
/// snooze limit of 1 000, a failed try delivered again after
/// `default_backoff`, a contended store's refusal after 2 seconds, and 10
/// replays after a lease expires.
pub fn new(jobs: grind.Grind) -> Triggers {
  Triggers(
    jobs:,
    queue: decisions_postgres.default_queue,
    attempts: 20,
    snooze_limit: 1000,
    backoff: default_backoff,
    attempt_backoff: None,
    redeliver_after: duration.seconds(2),
    lease_replays: 10,
  )
}

/// How long a trigger whose try failed waits before it is delivered
/// again, given how many tries have failed: `default_backoff` unless set.
/// The wait is a Grind snooze, counted against `with_snooze_limit`, never
/// against the job's attempts. A negative duration is no wait. It runs in
/// the job's handler after the failure committed: a `backoff` that raises
/// crashes the handler, which Grind treats as a node that died, replaying
/// the delivery after its lease expires (`with_lease_replays`).
pub fn with_backoff(
  triggers: Triggers,
  backoff: fn(Int) -> Duration,
) -> Triggers {
  Triggers(..triggers, backoff:)
}

/// How long a counted attempt waits before it is retried, given the
/// attempt that just failed (from 1): a try that raised, a refusal
/// `decisions.handling` says `Backoff` for, an abandon the store refused.
/// Unless set, Grind's default: 15 seconds after the first, doubled after
/// each, at most a day, plus up to 10% jitter (`worker.default_backoff`).
/// `worker` applies it as the Grind worker's retry policy; it is not
/// consulted after the last attempt (`with_attempts`). A negative duration
/// is no wait, and Grind caps a wait at its own limit.
///
/// Two waits, then: `with_backoff` before a failed try is delivered
/// again, uncounted, and `with_attempt_backoff` before a counted attempt
/// is retried.
pub fn with_attempt_backoff(
  triggers: Triggers,
  backoff: fn(Int) -> Duration,
) -> Triggers {
  Triggers(..triggers, attempt_backoff: Some(backoff))
}

/// One second after the first failed try, doubled after each, at most 64.
pub fn default_backoff(failures: Int) -> Duration {
  // 2^6 is the cap: clamp the exponent, not the power, so a key with many
  // tries never builds a large number.
  duration.seconds(power_of_two(int.clamp(failures - 1, min: 0, max: 6)))
}

/// How long a trigger waits before it is delivered again after a refusal
/// `decisions.handling` says `Redeliver` for (a contended or unavailable
/// store); 2 seconds unless set. It is a Grind snooze, counted against
/// `with_snooze_limit`, never against the job's attempts, so a store that
/// stays contended spends the snoozes the expectation's failed tries
/// would use too. It has its own setting because contention passes on its
/// own, unlike a failing model.
pub fn with_redeliver_after(triggers: Triggers, wait: Duration) -> Triggers {
  Triggers(..triggers, redeliver_after: wait)
}

/// How many times a delivery whose lease expired (its node died, or the
/// try hung past Grind's lease) is replayed before Grind's settlement
/// abandons the key; 10 unless set, at least 1. A replay uses no attempt.
pub fn with_lease_replays(triggers: Triggers, replays: Int) -> Triggers {
  Triggers(..triggers, lease_replays: int.max(1, replays))
}

/// Run the trigger jobs in `queue`; the workers built from these
/// triggers run in it too.
pub fn with_queue(triggers: Triggers, queue: String) -> Triggers {
  Triggers(..triggers, queue:)
}

/// How many counted attempts a trigger's job gets before it is set aside
/// and its key abandoned; 20 unless set, at least 1. A try that raises,
/// and a refusal `decisions.handling` says `Backoff` for, each count one.
/// A try that fails is not counted: it is delivered again after
/// `with_backoff`'s wait, and the expectation's tries end the key, given up with the last failure. Grind
/// records a job's attempt limit when the job is admitted, so set it on
/// the triggers that `submit` admits with.
pub fn with_attempts(triggers: Triggers, attempts: Int) -> Triggers {
  Triggers(..triggers, attempts: int.max(1, attempts))
}

/// How many times a trigger's job may be delivered again without an
/// outcome (a failed try with tries left, a store that stays contended or
/// unavailable) before it is set aside and its key abandoned; 1 000 unless
/// set, at least 1. Each is a Grind snooze, which uses no attempt. It
/// bounds how long one job keeps a key's work going: `submit` refuses an
/// expectation with more than one try above the limit, so failed tries
/// alone may reach it but never abandon a key: the last try's failure ends
/// the key given up, without a snooze.
///
/// Failed tries and a contended store share the limit. With 100 tries and
/// a limit of 100, 98 failed tries and 2 redeliveries for a busy store
/// reach it. Try 99 still runs: if it succeeds, the key is recommended; if
/// it fails, the job would be snoozed again, so the key is abandoned with
/// "delivered again 100 times without an outcome" instead of running try
/// 100 and being given up. Leave the limit headroom above the tries for the contention you
/// expect; the default of 1 000 leaves most expectations plenty.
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
  /// Grind refused the job, and no retry changes it: as given (an empty
  /// job id (`with_job_id`), an id already used for a different job, a
  /// control character in the id or the correlation, a payload Grind cannot
  /// store), or as configured (`tx` is not a `READ COMMITTED` transaction,
  /// or belongs to another database or schema than the triggers' Grind).
  /// Grind's reason. Nothing was written; roll the transaction back.
  JobRefused(reason: String)
}

/// `refusal` in words, for a log or an error message.
pub fn describe_refusal(refusal: SubmitRefusal) -> String {
  case refusal {
    Refused(refusal) -> decisions.describe(refusal)
    TriesAboveSnoozeLimit(tries:, limit:) ->
      "the expectation allows "
      <> int.to_string(tries)
      <> " tries, more than one above the triggers' snooze limit of "
      <> int.to_string(limit)
    JobRefused(reason) -> "Grind refused the trigger's job: " <> reason
  }
}

/// The Grind job `submit` admits for a trigger: its payload, and, when
/// given, its id and correlation. Build it with `job`.
pub opaque type Job {
  Job(payload: String, id: Option(String), correlation: Option(Correlation))
}

/// A trigger's job carrying `payload`, which the worker hands the try as
/// `Submitted.payload`. Grind generates its id receipt and its
/// correlation unless `with_job_id` and `with_correlation` give them.
pub fn job(payload: String) -> Job {
  Job(payload:, id: None, correlation: None)
}

/// The Grind job's id (Grind's `job.with_id`), so the application can find
/// the job again or reconcile a submit whose reply was lost. An id already
/// used for a different job, or an empty one, is refused `JobRefused`.
pub fn with_job_id(job: Job, id: String) -> Job {
  Job(..job, id: Some(id))
}

/// The correlation the Grind job carries into its worker's context
/// (`worker.correlation`) and every event Grind emits about it, so the
/// application's own events about the trigger and its try share it.
pub fn with_correlation(job: Job, correlation: Correlation) -> Job {
  Job(..job, correlation: Some(correlation))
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
/// under `key`, and admit the trigger's `job` (`job(payload)`, with its id
/// and correlation when given) when the key is newly expected. Answers
/// where the key stands.
///
/// An expectation whose tries exceed the snooze limit
/// (`with_snooze_limit`) by more than one is refused
/// `TriesAboveSnoozeLimit` when the key is newly expected, and nothing
/// commits once the caller's transaction rolls back: its failed tries
/// would reach the limit, and the key would end abandoned instead of given
/// up. The last try's failure ends the key without a delivery again, so
/// one try above the limit is admitted. Redeliveries for a contended
/// store count toward the same limit, so a key admitted this close to it
/// can still be abandoned before its last try (`with_snooze_limit`). A key
/// already expected answers
/// where it stands, as below, even after the limit was lowered.
///
/// Safe to repeat: a key already expected, recommended or ended gets no
/// second job, and `expect` still applies an earlier deadline. A refusal
/// of `expect` (`ExpectedOtherwise`, `KeyTaken`, ...) admits nothing. A job
/// Grind refuses as given is refused `JobRefused(reason)`; one that cannot
/// be admitted for another reason (the database, Grind not running) is
/// refused `Refused(StoreFailed(Unavailable))`. Either way the expectation
/// is not written either. A desk refusal comes back as `Refused(refusal)`:
/// return it from the transaction to roll it back.
pub fn submit(
  triggers: Triggers,
  tx: Tx,
  desk: Desk(o, k, Tx),
  key key: Key,
  expectation expectation: Expectation,
  job job: Job,
) -> Result(Standing(o), SubmitRefusal) {
  let tries = tries.count(decisions.expectation_tries(expectation))
  let limit = triggers.snooze_limit
  // The limit is checked in `enqueue`, which `admit` runs only for a key
  // newly expected: a repeat answers where the key stands, whatever the
  // limit is now.
  decisions.admit(desk, tx, key:, expectation:, enqueue: fn() {
    use <- bool.guard(
      tries > limit + 1,
      Error(TriesAboveSnoozeLimit(tries:, limit:)),
    )
    grind_job.new(
      definition(triggers, desk, never_runs),
      Submitted(key:, payload: job.payload),
    )
    |> grind_job.with_queue(triggers.queue)
    |> with_some(job.id, grind_job.with_id)
    |> with_some(job.correlation, grind_job.with_correlation)
    |> grind.submit_in(triggers.jobs, decisions_postgres.connection(tx), _)
    |> result.replace(Nil)
    |> result.map_error(not_admitted)
  })
  |> result.map_error(fn(error) {
    case error {
      decisions.AdmitRefused(refusal) -> Refused(refusal)
      decisions.EnqueueFailed(refusal) -> refusal
    }
  })
}

fn with_some(
  job: grind_job.Job(i, o, e),
  value: Option(a),
  set: fn(grind_job.Job(i, o, e), a) -> grind_job.Job(i, o, e),
) -> grind_job.Job(i, o, e) {
  case value {
    Some(value) -> set(job, value)
    None -> job
  }
}

/// A job Grind refuses as given, or a submit Grind's configuration
/// refuses, is the application's to fix and no retry changes it; the
/// others may pass, and are the store's.
fn not_admitted(error: grind.SubmitError(i, o, e)) -> SubmitRefusal {
  let reason = grind.describe_submit_error(error)
  let unavailable = fn() {
    Refused(
      decisions.StoreFailed(store.Unavailable(
        "the trigger's job was not admitted: " <> reason,
      )),
    )
  }
  case error {
    // The job as given.
    grind.EmptyJobId
    | grind.IdConflict
    | grind.InvalidInput(_)
    | grind.PayloadTooLarge(..)
    | // The configuration: the transaction or the runtime it was given.
      grind.NotInTransaction
    | grind.TransactionIsolationUnsupported(_)
    | grind.WrongDatabase
    | // Only `submit_many` answers these; refused as the job it names is.
      grind.BatchRefused(..) -> JobRefused(reason)
    // Transient: a retry may pass.
    grind.UniquenessContended
    | grind.NotCommitted(_)
    | grind.CommitUnknown(_)
    | grind.BatchCommitUnknown(_)
    | grind.SubmitNotRunning -> unavailable()
  }
}

/// The Grind worker that works `desk`'s triggers. Register it with
/// `grind.with_worker` on every node that should work them, with the
/// `Triggers` that `submit` admits with. For each job, `try(submitted)`
/// is the try `decisions.work` makes; it runs outside any transaction.
///
/// `observe` is handed what `work` answered for each delivery it answered,
/// with the job's Grind context (its correlation, id and attempt) and the
/// `Submitted`, after `work`'s transactions committed and before the job's
/// response: `Made(attempt:, occurrence:)` when this delivery's try wrote
/// the key's live recommendation, `Tried(attempt:, outcome:, standing:)`
/// for any other try it ran, `Untried(standing:)` when the key was no
/// longer open. The application emits its own events there, such as one
/// for the recommendation its try made, with the occurrence's status and
/// policy version, from `Made` only. A delivery `work` refused is not
/// observed. `unobserved` observes nothing.
///
/// The observer is best-effort, and never changes the job: one that raises
/// is caught, its raise is reported in the job's reason, and the job
/// responds as the record says. A delivery's answer usually reaches it
/// once. It may reach it not at all: the observer raised, the node died
/// between the settlement's commit and the observer, or the settlement's
/// reply was lost (the next delivery finds the key settled, `Untried`). A
/// `Tried` may reach it twice, when two deliveries held one try number (a
/// lease that expired while its try still ran); a `Made` never does, since
/// one settlement writes a key's recommendation. An event that must not be
/// lost belongs in the point's settlement follower, which every notice
/// reaches in the transaction that marks it delivered.
///
/// - The key is recommended, or has ended (a try that abandoned it, a
///   newer event that superseded it, its `recommend_by` passed): the job
///   succeeds. A job delivered again after that finds the key where it
///   left it, and does nothing.
/// - The try failed (its failure is on the record): the job is snoozed for
///   `with_backoff`'s wait (one second after the first failure, doubled
///   after each, at most 64, unless set), and not counted; the
///   expectation's tries end the key, given up with the last failure, and
///   the delivery after that succeeds.
/// - The try raised: the attempt is counted and retried after
///   `with_attempt_backoff`'s wait (Grind's default unless set).
/// - A refusal is acted on by `decisions.handling`: `Redeliver` snoozes
///   the job for `with_redeliver_after` (2 seconds unless set) without
///   counting; `Backoff` counts; `Drop`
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
/// replayed `with_lease_replays` times (10 unless set). When those replays are used up, Grind holds
/// the job uncertain and its settlement abandons the key in Grind's own
/// transaction, so the abandon and Grind's decision commit together, and
/// the job ends failed. A key no longer open is left as it is.
pub fn worker(
  triggers: Triggers,
  desk desk: Desk(o, k, Tx),
  try try: fn(Submitted) -> fn(Attempt) -> Outcome(o),
  observe observe: fn(worker.Context, Submitted, Worked(o)) -> Nil,
) -> worker.Worker(Submitted, String, String) {
  definition(triggers, desk, fn(context, submitted) {
    deliver(triggers, desk, try, observe, context, submitted)
  })
  |> decisions_postgres.with_settlement(fn(tx, job) { settle(desk, tx, job) })
  |> retrying(triggers.attempt_backoff)
}

/// Grind's default retry policy, unless `with_attempt_backoff` set one.
fn retrying(
  worker: worker.Worker(Submitted, String, String),
  backoff: Option(fn(Int) -> Duration),
) -> worker.Worker(Submitted, String, String) {
  case backoff {
    None -> worker
    Some(backoff) ->
      worker.with_retry_policy(worker, fn(_error, attempt) {
        let wait = backoff(attempt)
        worker.RetryAfter(case duration.compare(wait, duration.seconds(0)) {
          order.Lt -> duration.seconds(0)
          _ -> wait
        })
      })
  }
}

/// For `worker`'s `observe`, when the application observes nothing.
pub fn unobserved(
  _context: worker.Context,
  _submitted: Submitted,
  _worked: Worked(o),
) -> Nil {
  Nil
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
  |> worker.with_abandonment(worker.ReplayAfterLeaseExpiry(
    triggers.lease_replays,
  ))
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
  observe: fn(worker.Context, Submitted, Worked(o)) -> Nil,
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
          Error(failed) ->
            counted(
              desk,
              pool,
              submitted,
              reason:,
              failed: reason <> "; abandoning the key failed: " <> failed,
              last:,
            )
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
  // The observer runs after `work`'s transactions committed and before
  // the response, whose abandons (the snooze limit, the last attempt) it
  // must not see. It is best-effort: a raise is caught and reported in the
  // job's reason, and the response follows the record alone.
  let observed = case worked {
    Ok(Ok(answer)) -> sql.rescue(fn() { observe(context, submitted, answer) })
    _ -> Ok(Nil)
  }
  let response = respond(triggers, desk, pool, submitted, worked, again, last)
  case observed {
    Ok(Nil) -> response
    Error(raised) -> noting(response, "the observer raised: " <> raised)
  }
}

/// `response` with `note` added to its reason.
fn noting(
  response: worker.Response(String, String),
  note: String,
) -> worker.Response(String, String) {
  let add = fn(reason) { reason <> "; " <> note }
  case response {
    worker.Succeeded(output) -> worker.Succeeded(add(output))
    worker.Failed(error) -> worker.Failed(add(error))
    worker.Snoozed(after:, reason:) ->
      worker.Snoozed(after:, reason: add(reason))
    worker.Discarded(reason) -> worker.Discarded(add(reason))
    worker.Cancelled(reason) -> worker.Cancelled(add(reason))
    worker.Uncertain(evidence) -> worker.Uncertain(add(evidence))
  }
}

fn respond(
  triggers: Triggers,
  desk: Desk(o, k, Tx),
  pool: decisions_postgres.Pool,
  submitted: Submitted,
  worked: Result(Result(Worked(o), Refusal), String),
  again: fn(Duration, String) -> worker.Response(String, String),
  last: Bool,
) -> worker.Response(String, String) {
  case result.map(worked, result.map(_, decisions.worked_standing)) {
    Ok(Ok(decisions.Recommended(_))) -> worker.Succeeded("recommended")
    Ok(Ok(decisions.Ended(cause))) ->
      worker.Succeeded("ended: " <> ending.describe(cause))
    // Not counted against the job's attempts: the expectation's tries
    // end the key, given up with the last failure.
    Ok(Ok(decisions.Open(next))) -> {
      let number = decisions.attempt_number(next)
      again(
        triggers.backoff(number - 1),
        "the try failed; try " <> int.to_string(number) <> " is open",
      )
    }
    Error(raised) -> {
      let reason = "the try raised: " <> raised
      counted(desk, pool, submitted, reason:, failed: reason, last:)
    }
    Ok(Error(refusal)) -> {
      let reason = decisions.describe(refusal)
      case decisions.handling(decisions.DeskRefused(refusal)) {
        decisions.Redeliver -> again(triggers.redeliver_after, reason)
        decisions.Backoff ->
          counted(desk, pool, submitted, reason:, failed: reason, last:)
        decisions.Drop -> worker.Succeeded("done: " <> reason)
        decisions.SetAside -> {
          let _ = abandon(desk, pool, submitted, reason)
          worker.Discarded(reason)
        }
      }
    }
  }
}

fn power_of_two(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 2 * power_of_two(n - 1)
  }
}

/// A counted failure, `failed` the job's reason: retried after a backoff;
/// on the last attempt the key is abandoned with `reason` and the job ends
/// failed.
fn counted(
  desk: Desk(o, k, Tx),
  pool: decisions_postgres.Pool,
  submitted: Submitted,
  reason reason: String,
  failed failed: String,
  last last: Bool,
) -> worker.Response(String, String) {
  case last {
    False -> Nil
    True -> {
      let _ = abandon(desk, pool, submitted, reason)
      Nil
    }
  }
  worker.Failed(failed)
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
