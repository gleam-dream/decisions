// Control for correct_with_another_points_output.
import decisions
import decisions/vocabulary.{Correct, Reason}
import decisions_usage/clinic.{Refund}
import decisions_usage/first_point
import gleam/option.{None}

pub fn correct(tx, card) {
  let verdict =
    Correct(output: Refund("fee-1", 6000), reason: Reason("amount", None))
  decisions.give(
    first_point.desk(),
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_verdict(card, verdict)) },
  )
}
