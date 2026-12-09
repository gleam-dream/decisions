//// The one path from an expected key to a settled try, which
//// `decisions_otp/isolated` and `decisions_otp/worker` both take: in one
//// transaction take the key's next try (`decisions.attempt`); run the try
//// outside any transaction; in another, settle what it came to
//// (`decisions.settle`), or withdraw the expectation when the try says to
//// stop. A failure whose cause is `Deadline` or `Raised` is reported as
//// `[decisions, model, failed]`, timed from the start of the try.
////
//// Each caller says what each step comes to in its own answer type, and
//// keeps its own opaque transaction type over `Step`.

import decisions.{
  type Attempt, type Desk, type Outcome, type Refusal, type Standing,
}
import decisions/model.{type Failure}
import decisions_otp/telemetry
import gleam/option.{type Option, None, Some}
import gleam/result
import sinal

/// What one transaction hands the next: the try it took, or the answer.
pub type Step(answer) {
  Took(attempt: Attempt)
  Came(answer: answer)
}

/// What a try came to.
pub type Tried(output, answer) {
  /// Settle the try with this outcome.
  Settle(outcome: Outcome(output))
  /// Write nothing, and answer this.
  Leave(answer: answer)
  /// Withdraw the key's expectation with this reason.
  Withdraw(reason: String)
}

/// One try of `key`. `found` answers a key that was not open before the
/// try (recommended or ended), or, which does not happen, a settle that
/// handed back a try. `check` runs in the settling transaction before the
/// settle: `Error(answer)` writes nothing and answers it. `settled` runs
/// after the settle in the same transaction and answers from the try, its
/// outcome and the standing the settle returned. `withdrawn` answers from
/// the reason and the standing `decisions.withdraw_expectation` returned.
pub fn run(
  desk: Desk(o, k, tx),
  in transaction: fn(fn(tx) -> Result(Step(a), Refusal)) ->
    Result(Step(a), Refusal),
  source source: String,
  key key: String,
  found found: fn(Standing(o)) -> a,
  try try: fn(Attempt) -> Tried(o, a),
  check check: fn(tx, Outcome(o)) -> Result(Nil, Result(a, Refusal)),
  settled settled: fn(tx, Attempt, Outcome(o), Standing(o)) ->
    Result(a, Refusal),
  withdrawn withdrawn: fn(String, Standing(o)) -> a,
) -> Result(a, Refusal) {
  use taken <- result.try(
    transaction(fn(tx) {
      decisions.attempt(desk, tx, key:)
      |> result.map(fn(standing) {
        case standing {
          decisions.Open(attempt) -> Took(attempt:)
          decisions.Recommended(_) | decisions.Ended(_) -> Came(found(standing))
        }
      })
    }),
  )
  case taken {
    Came(answer:) -> Ok(answer)
    Took(attempt:) -> {
      let started = monotonic_us()
      case try(attempt) {
        Leave(answer:) -> Ok(answer)
        Withdraw(reason:) ->
          transaction(fn(tx) {
            decisions.withdraw_expectation(desk, tx, key:, reason:)
            |> result.map(fn(standing) { Came(withdrawn(reason, standing)) })
          })
          |> result.map(answer_of(_, found))
        Settle(outcome:) -> {
          case outcome {
            decisions.Failed(failure) | decisions.GaveUp(failure) ->
              report(desk, source, key, failure, started)
            decisions.Recommend(_) -> Nil
          }
          transaction(fn(tx) {
            case check(tx, outcome) {
              Error(Ok(answer)) -> Ok(Came(answer))
              Error(Error(refusal)) -> Error(refusal)
              Ok(Nil) -> {
                use standing <- result.try(decisions.settle(
                  desk,
                  tx,
                  attempt:,
                  with: outcome,
                ))
                settled(tx, attempt, outcome, standing) |> result.map(Came)
              }
            }
          })
          |> result.map(answer_of(_, found))
        }
      }
    }
  }
}

/// Only the first transaction takes a try; a later one answers.
fn answer_of(step: Step(a), found: fn(Standing(o)) -> a) -> a {
  case step {
    Came(answer:) -> answer
    Took(attempt:) -> found(decisions.Open(attempt))
  }
}

/// `[decisions, model, failed]` for a failure whose cause is `Deadline` or
/// `Raised`; nothing for any other.
fn report(
  desk: Desk(o, k, tx),
  source: String,
  key: String,
  failure: Failure,
  started: Int,
) -> Nil {
  let kind: Option(telemetry.ModelFailure) = case failure.cause {
    model.Deadline(_) -> Some(telemetry.ModelDeadline)
    model.Raised(_) -> Some(telemetry.ModelRaised)
    _ -> None
  }
  case kind {
    None -> Nil
    Some(kind) -> {
      let point = decisions.name(decisions.point_of(desk))
      let about = telemetry.about(source, point, key)
      sinal.emit(
        telemetry.model_failed(),
        telemetry.Took(monotonic_us() - started),
        telemetry.ModelMetadata(
          source:,
          point:,
          occurrence: key,
          correlation: about.correlation,
          failure: kind,
          reason: model.describe(failure.cause),
        ),
      )
    }
  }
}

@external(erlang, "decisions_otp_ffi", "monotonic_us")
fn monotonic_us() -> Int
