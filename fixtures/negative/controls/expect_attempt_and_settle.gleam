// Control for call_expect_until, call_record_failure,
// call_record_failure_with, an_expectation_without_a_deadline,
// expect_without_a_deadline, build_an_expectation, build_an_attempt,
// renumber_an_attempt and call_retryable: an expectation with its
// deadline, the try it gives, its outcome settled, the three standings
// matched without a catch-all, and the call-scope helper by its name.
import decisions
import decisions/model
import decisions_usage/first_point
import gleam/time/duration

pub fn fail(tx, key, trigger, subject, closes, exchange, tries) {
  let expectation =
    decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.Within(duration.hours(1)),
      tries:,
    )
    |> decisions.decided_by(at: closes)
  case decisions.expect(first_point.desk(), tx, key:, expectation:) {
    Ok(decisions.Open(try)) ->
      decisions.settle(
        first_point.desk(),
        tx,
        attempt: try,
        with: decisions.Failed(
          model.Failure(
            ..model.failure(model.Raised("down")),
            evidence: [exchange],
          ),
        ),
      )
    other -> other
  }
}

// The library name for the call-scope helper.
pub fn again(cause: model.Cause) -> Bool {
  model.repeat_may_differ(cause)
}

pub fn describe(standing: decisions.Standing(o)) -> String {
  case standing {
    decisions.Open(try) ->
      "open, try " <> int_text(decisions.attempt_number(try))
    decisions.Recommended(_) -> "recommended"
    decisions.Ended(_) -> "ended"
  }
}

fn int_text(n: Int) -> String {
  case n {
    1 -> "1"
    _ -> "more"
  }
}
