// Control for call_record_failure_with, an_expectation_without_a_deadline,
// expect_without_a_deadline, build_an_expectation, build_an_attempt and
// renumber_an_attempt: an expectation with its deadline, the try it gives,
// its outcome settled and the three standings matched without a catch-all.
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
