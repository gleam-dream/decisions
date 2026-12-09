//// The thin worker: one delivery of an expected key. `attempt` in one
//// short transaction, the application's try outside any transaction (a
//// model is slow), `settle` in a second short transaction. The record
//// says whether to try and which try this is, so a delivery after the
//// recommendation or after the expectation ended runs nothing, and a
//// delivery repeated with the same try settles nothing twice. It takes
//// the same path as `decisions_otp/isolated.recommend`.
////
//// It knows no store: `transaction` runs a body in one transaction of
//// whatever store the desk is over and commits on `Ok`, such as
//// `decisions_otp/store.transaction(s, _)` or
//// `decisions_postgres.refusing(pool, _)`. So the same function serves
//// the OTP runtime's trigger lane and a Grind job that carries the key.
////
//// ```gleam
//// import decisions_otp/worker
////
//// runtime.config(backlog, points:, work: fn(submitted) {
////   worker.work(desk, in: store.transaction(s, _), source: "app",
////     key: submitted.key, try: fn(attempt) { classify(submitted, attempt) })
////   |> worker.handled
//// })
//// ```
////
//// The try isolates its model itself (`decisions_otp/isolated.model`) and
//// says what it came to: `Ran(outcome)` to settle `Recommend`, `Failed`
//// (try again later) or `GaveUp` (the application will not try again; the
//// expectation ends with the failure); `NotStarted(reason)` when it could
//// not start, so nothing is written and the delivery is tried again; or
//// `Stop(reason)` when the key must not be tried again for a reason that
//// is no failure of a try, such as its input having been deleted, which
//// withdraws the expectation. A retry budget, if the application has one,
//// is its own: it reads `decisions.attempt_number` and answers `GaveUp` on
//// the last.

import decisions.{
  type Attempt, type Desk, type HandlerFailure, type Outcome, type Refusal,
  type Standing,
}
import decisions/model
import decisions_otp/internal/settling
import gleam/int
import gleam/result

/// What a try came to.
pub type Try(output) {
  /// The try ran: settle its outcome.
  Ran(outcome: Outcome(output))
  /// The try could not start (its input is not there yet, a source is down
  /// before the model ran): write nothing, so the delivery is tried again.
  NotStarted(reason: String)
  /// Do not try this key again: withdraw its expectation with `reason`.
  Stop(reason: String)
}

/// What one delivery of a key came to.
pub type Worked(output) {
  /// The key was recommended, or its expectation had ended, before this
  /// delivery: nothing ran and nothing was written.
  Found(standing: Standing(output))
  /// The try ran and `outcome` was settled as `attempt`; `standing` is the
  /// record after it. It may be another delivery's recommendation, or an
  /// ending that came first (a newer event, the deadline): the record
  /// keeps the first.
  Settled(
    attempt: Attempt,
    outcome: Outcome(output),
    standing: Standing(output),
  )
  /// The try said `NotStarted(reason)`: nothing was written.
  Postponed(reason: String)
  /// The try said `Stop(reason)`: the expectation was withdrawn, unless
  /// the key was recommended or ended first, as `standing` says.
  Stopped(reason: String, standing: Standing(output))
}

/// What one transaction of `work` hands the next. Opaque: a caller passes
/// a transaction function such as `store.transaction(s, _)` and never
/// builds one.
pub opaque type Step(output) {
  Step(step: settling.Step(Worked(output)))
}

/// One delivery of `key`: take the next try, run `try` with it outside
/// any transaction, and settle what it returns, or withdraw the
/// expectation when it says `Stop`. Each write is a transaction of
/// `transaction` of its own.
///
/// A `Failed` or `GaveUp` outcome whose cause is `Deadline` or `Raised` is
/// reported as `[decisions, model, failed]`, with `source` and the time
/// the try took, as `decisions_otp/isolated.recommend` reports it.
///
/// A key nothing expects is refused `NotExpected` before the try runs:
/// expect it in the transaction that admits the trigger.
pub fn work(
  desk: Desk(o, k, tx),
  in transaction: fn(fn(tx) -> Result(Step(o), Refusal)) ->
    Result(Step(o), Refusal),
  source source: String,
  key key: String,
  try try: fn(Attempt) -> Try(o),
) -> Result(Worked(o), Refusal) {
  settling.run(
    desk,
    in: fn(body) {
      transaction(fn(tx) { body(tx) |> result.map(Step) })
      |> result.map(fn(step) { step.step })
    },
    source:,
    key:,
    found: Found,
    try: fn(attempt) {
      case try(attempt) {
        Ran(outcome:) -> settling.Settle(outcome)
        NotStarted(reason:) -> settling.Leave(Postponed(reason))
        Stop(reason:) -> settling.Withdraw(reason)
      }
    },
    check: fn(_, _) { Ok(Nil) },
    settled: fn(_, attempt, outcome, standing) {
      Ok(Settled(attempt:, outcome:, standing:))
    },
    withdrawn: Stopped,
  )
}

/// A delivery as `decisions_otp/runtime` wants it: done when the key is
/// recommended or ended, or the try said `Stop`; the application's
/// failure, so the runtime backs off and delivers it again, when a try
/// failed and the key stays open or the try could not start; a refusal as
/// the desk's. The runtime sets a trigger aside after `Config.attempts`
/// failures and withdraws its expectation in the same transaction.
pub fn handled(
  worked: Result(Worked(o), Refusal),
) -> Result(Nil, HandlerFailure) {
  case worked {
    Ok(Found(decisions.Open(_))) ->
      Error(decisions.ApplicationFailed("the try was not settled"))
    Ok(Found(_)) | Ok(Stopped(..)) -> Ok(Nil)
    Ok(Postponed(reason:)) ->
      Error(decisions.ApplicationFailed("the try could not start: " <> reason))
    Ok(Settled(outcome:, standing: decisions.Open(next), ..)) ->
      Error(decisions.ApplicationFailed(
        "the try failed, try "
        <> int.to_string(decisions.attempt_number(next))
        <> " is next: "
        <> case outcome {
          decisions.Failed(failure) | decisions.GaveUp(failure) ->
            model.describe(failure.cause)
          decisions.Recommend(_) -> "the recommendation was not kept"
        },
      ))
    Ok(Settled(..)) -> Ok(Nil)
    Error(refusal) -> Error(decisions.DeskRefused(refusal))
  }
}
