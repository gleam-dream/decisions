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
import decisions_postgres/telemetry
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
import grind/ended.{type Ended}
import grind/job as grind_job
import grind/worker
import pog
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
    name: String,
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
    attempts: decisions_postgres.default_attempts,
    snooze_limit: decisions_postgres.default_snooze_limit,
    backoff: default_backoff,
    attempt_backoff: None,
    redeliver_after: duration.milliseconds(decisions_postgres.retry_after_ms),
    lease_replays: decisions_postgres.replays,
    name: decisions_postgres.default_name,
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
/// `decisions.handling` says `Backoff` for.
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
  duration.seconds(int.bitwise_shift_left(
    1,
    int.clamp(failures - 1, min: 0, max: 6),
  ))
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
/// try hung past Grind's lease) is replayed before its job
/// fails and its key is abandoned; 10 unless set, at least 1. A replay uses no attempt.
pub fn with_lease_replays(triggers: Triggers, replays: Int) -> Triggers {
  Triggers(..triggers, lease_replays: int.max(1, replays))
}

/// The `source` of the `telemetry.set_aside` event a trigger's worker emits;
/// `decisions_postgres.default_name` unless set. Give it the store's own
/// (`decisions_postgres.with_name`).
pub fn with_name(triggers: Triggers, name: String) -> Triggers {
  Triggers(..triggers, name:)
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
/// "delivered again 100 times without an outcome; the last: ..." instead of running try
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

/// A job of a trigger's worker.
pub type TriggerJob {
  /// Work the trigger.
  Work(submitted: Submitted)
  /// Emit `telemetry.set_aside` for the record under `key`. The job that set
  /// it aside admits this one in the same transaction, so the event is sent
  /// only once that has committed.
  RecordSetAside(key: Key)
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
      definition(triggers, desk, decisions_postgres.never_runs),
      Work(Submitted(key:, payload: job.payload)),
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
/// - After the last counted attempt (`with_attempts`), a snooze past
///   `with_snooze_limit` or a refusal that sets it aside, the job ends and
///   its key is abandoned (`Abandon("set aside: " <> reason)`) in one
///   transaction: the expectation ends now, with its notice. A record that
///   no longer decodes cannot be abandoned: it is set aside instead, with
///   its wake-ups, `decisions_postgres/queue.set_aside` lists it, and a job
///   of this worker's own emits `telemetry.set_aside`. The reason is
///   the last delivery's own, and at the snooze limit it also says how many
///   deliveries came before. The job ends discarded for `SetAside` and
///   failed otherwise.
/// - When the store refuses the abandon, neither happens. Grind keeps the
///   job's answer and tries the abandon again after one lease of the queue,
///   then twice as long each time, up to the larger of one hour and one lease.
///   The try does not run again for it.
///   Meanwhile the job is `Executing`, and
///   `[grind, diagnostic, ending_failed]` reports each try.
/// - A job that a person ends leaves its key open, to lapse at its
///   `recommend_by`: one cancelled in Grind, waiting or running, or ended
///   through `grind/admin`. So does a job whose input no longer decodes.
///
/// An attempt whose lease expires (its node died, or the try hung) is
/// replayed `with_lease_replays` times (10 unless set), and each replay runs
/// the try again. When those replays are used up, Grind holds the job
/// uncertain and asks its settlement. A key still open fails the job, which
/// abandons it as above, also when a cancellation was requested meanwhile. A
/// key no longer open, its `recommend_by` passed included, ends the job
/// succeeded. When `recommend_by` passes after the settlement failed the job
/// and before the abandon commits, the key ends as lapsed and the job still
/// ends failed.
///
/// An ending of your own (`worker.with_ending`) runs after this package's, in
/// the same transaction. A settlement of your own
/// (`worker.with_settlement`) replaces the package's: set none.
pub fn worker(
  triggers: Triggers,
  desk desk: Desk(o, k, Tx),
  try try: fn(Submitted) -> fn(Attempt) -> Outcome(o),
  observe observe: fn(worker.Context, Submitted, Worked(o)) -> Nil,
) -> worker.Worker(TriggerJob, String, String) {
  definition(triggers, desk, fn(context, job) {
    case job {
      Work(submitted:) ->
        deliver(triggers, desk, try, observe, context, submitted)
      RecordSetAside(key:) ->
        decisions_postgres.report_aside(
          triggers.name,
          worker.connection(context),
          "SELECT point, id, set_aside_reason FROM decisions_occurrences
           WHERE id = $1 AND set_aside_at IS NOT NULL",
          pog.text(decisions.key_to_string(key)),
          [telemetry.Occurrence],
        )
    }
  })
  |> decisions_postgres.with_settlement(fn(tx, job) { settle(desk, tx, job) })
  |> decisions_postgres.with_ending(fn(tx, job) { end(triggers, desk, tx, job) })
  |> retrying(triggers.attempt_backoff)
}

/// Grind's default retry policy, unless `with_attempt_backoff` set one.
fn retrying(
  worker: worker.Worker(TriggerJob, String, String),
  backoff: Option(fn(Int) -> Duration),
) -> worker.Worker(TriggerJob, String, String) {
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
  handle: fn(worker.Context, TriggerJob) -> worker.Response(String, String),
) -> worker.Worker(TriggerJob, String, String) {
  worker.responding(
    worker_id(desk),
    input: worker.codec(
      worker.infallible(fn(job: TriggerJob) {
        case job {
          Work(Submitted(key:, payload:)) ->
            json.object([
              #("key", json.string(decisions.key_to_string(key))),
              #("payload", json.string(payload)),
            ])
          RecordSetAside(key:) ->
            decisions_postgres.set_aside_to_json([
              #("key", json.string(decisions.key_to_string(key))),
            ])
        }
      }),
      {
        let work = {
          use key <- decode.field("key", key_decoder())
          use payload <- decode.field("payload", decode.string)
          decode.success(Work(Submitted(key:, payload:)))
        }
        decode.one_of(work, [
          decode.at(["set_aside", "key"], key_decoder())
          |> decode.map(RecordSetAside),
        ])
      },
    ),
    output: decisions_postgres.text_codec(),
    handle:,
  )
  |> worker.with_queue(triggers.queue)
  |> worker.with_error_codec(decisions_postgres.text_codec())
  |> worker.with_abandonment(worker.ReplayAfterLeaseExpiry(
    triggers.lease_replays,
  ))
  |> worker.with_max_attempts(triggers.attempts)
  |> worker.with_max_snoozes(triggers.snooze_limit)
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

fn deliver(
  triggers: Triggers,
  desk: Desk(o, k, Tx),
  try: fn(Submitted) -> fn(Attempt) -> Outcome(o),
  observe: fn(worker.Context, Submitted, Worked(o)) -> Nil,
  context: worker.Context,
  submitted: Submitted,
) -> worker.Response(String, String) {
  let pool = sql.pool_of(worker.connection(context))
  let worked =
    sql.rescue(fn() {
      decisions.work(
        desk,
        in: decisions_postgres.transaction(pool, _),
        key: submitted.key,
        try: try(submitted),
      )
    })
  // The observer runs after `work`'s transactions committed and before the
  // response, so before a key is abandoned with the job's ending. It is
  // best-effort: a raise is caught and reported in the job's reason, and
  // the response follows the record alone.
  let observed = case worked {
    Ok(Ok(answer)) -> sql.rescue(fn() { observe(context, submitted, answer) })
    _ -> Ok(Nil)
  }
  let response = respond(triggers, worked)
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
  worked: Result(Result(Worked(o), Refusal), String),
) -> worker.Response(String, String) {
  case result.map(worked, result.map(_, decisions.worked_standing)) {
    Ok(Ok(decisions.Recommended(_))) -> worker.Succeeded("recommended")
    Ok(Ok(decisions.Ended(cause))) ->
      worker.Succeeded("ended: " <> ending.describe(cause))
    // Not counted against the job's attempts: the expectation's tries
    // end the key, given up with the last failure.
    Ok(Ok(decisions.Open(next))) -> {
      let number = decisions.attempt_number(next)
      worker.Snoozed(
        after: triggers.backoff(number - 1),
        reason: "the try failed; try " <> int.to_string(number) <> " is open",
      )
    }
    Error(raised) -> worker.Failed("the try raised: " <> raised)
    Ok(Error(refusal)) -> {
      let reason = decisions.describe(refusal)
      case decisions.handling(decisions.DeskRefused(refusal)) {
        decisions.Redeliver ->
          worker.Snoozed(after: triggers.redeliver_after, reason:)
        decisions.Backoff -> worker.Failed(reason)
        decisions.Drop -> worker.Succeeded("done: " <> reason)
        decisions.SetAside -> worker.Discarded(reason)
      }
    }
  }
}

/// The job's ending (`worker.with_ending`), run by Grind in the transaction
/// that ends it without success: its key ends with it, or neither happens.
/// Every refusal that is not known to leave nothing open is an error, so the
/// job does not end as if its key had: Grind tries again without running the
/// try. The key of a job that was cancelled is left as it is.
fn end(
  triggers: Triggers,
  desk: Desk(o, k, Tx),
  tx: Tx,
  job: Ended(TriggerJob, String),
) -> Result(Nil, String) {
  case ended.input(job), decisions_postgres.ending_reason(ended.cause(job)) {
    RecordSetAside(..), _ | _, None -> Ok(Nil)
    Work(submitted:), Some(reason) -> {
      let key = submitted.key
      let reason = "set aside: " <> reason
      case decisions.abandon(desk, tx, key:, reason:) {
        Ok(_) -> Ok(Nil)
        // The abandon reads the record, so one that does not decode leaves
        // every queue instead, as when the wake-up worker finds it so.
        Error(decisions.Unreadable(_)) ->
          set_aside(triggers, desk, tx, key, reason, ended.correlation(job))
        // No record, or another point's, which is sound and not this job's.
        Error(decisions.NotExpected) | Error(decisions.KeyTaken(_)) -> Ok(Nil)
        Error(refusal) ->
          case decisions.disposition(refusal) {
            decisions.Drop -> Ok(Nil)
            decisions.Redeliver | decisions.Backoff | decisions.SetAside ->
              Error(decisions.describe(refusal))
          }
      }
    }
  }
}

/// Set the record under `key` aside, with its wake-ups, and admit the job
/// that reports it.
fn set_aside(
  triggers: Triggers,
  desk: Desk(o, k, Tx),
  tx: Tx,
  key: Key,
  reason: String,
  correlation: Correlation,
) -> Result(Nil, String) {
  let connection = decisions_postgres.connection(tx)
  use point <- result.try(
    decisions_postgres.occurrence_aside(
      connection,
      decisions.key_to_string(key),
      reason,
    )
    |> result.map_error(store.describe),
  )
  case point {
    // It was set aside before.
    None -> Ok(Nil)
    Some(_) ->
      grind_job.new(
        definition(triggers, desk, decisions_postgres.never_runs),
        RecordSetAside(key:),
      )
      |> grind_job.with_queue(triggers.queue)
      |> grind_job.with_correlation(correlation)
      |> grind.submit_in(triggers.jobs, connection, _)
      |> result.replace(Nil)
      |> result.map_error(grind.describe_submit_error)
  }
}

/// Grind's settlement of a job its lease expiries used up. It gives nothing
/// up: a job whose key is still open fails, and its ending abandons the key.
/// An error asks Grind to try later.
fn settle(
  desk: Desk(o, k, Tx),
  tx: Tx,
  job: Abandoned(TriggerJob),
) -> Result(worker.Settlement(String, String), String) {
  let open = case abandoned.input(job) {
    Work(submitted:) -> is_open(desk, tx, submitted.key)
    // Its event is all it has left to do, and may be lost.
    RecordSetAside(..) -> Ok(False)
  }
  use open <- result.map(open |> result.map_error(decisions.describe))
  case open {
    True ->
      worker.ConfirmFailure(
        "abandoned after "
        <> int.to_string(abandoned.replays(job))
        <> " replays: each delivery died with its node or outlived its lease",
      )
    False -> worker.ConfirmSuccess("nothing pending")
  }
}

/// Whether the key still waits for a recommendation. A record that does not
/// decode counts as open: something must still take it out of its queues. A
/// key whose `recommend_by` passed is not open: `attempt` records the lapse if
/// its wake-up has not, so the job ends the same whichever comes first.
fn is_open(desk: Desk(o, k, Tx), tx: Tx, key: Key) -> Result(Bool, Refusal) {
  case decisions.attempt(desk, tx, key:) {
    Ok(decisions.Open(_)) | Error(decisions.Unreadable(_)) -> Ok(True)
    // Recommended or ended.
    Ok(_) -> Ok(False)
    // No record, or one that is not this job's.
    Error(decisions.NotExpected)
    | Error(decisions.KeyTaken(_))
    | Error(decisions.ReservedParent(_)) -> Ok(False)
    // As in the ending, a refusal not known to leave nothing open is an error.
    Error(refusal) ->
      case decisions.disposition(refusal) {
        decisions.Drop -> Ok(False)
        decisions.Redeliver | decisions.Backoff | decisions.SetAside ->
          Error(refusal)
      }
  }
}
