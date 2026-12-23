// Must not compile: a plain verdict on a bundle point's desk. It would
// correct the list with no reason per changed item.
import decisions
import decisions/vocabulary.{Correct, Reason}
import decisions_usage/bundle as plan
import gleam/option.{None}

pub fn bypass(tx, card, final) {
  let verdict = Correct(output: final, reason: Reason("revised", None))
  decisions.give(
    plan.plans(),
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_verdict(card, verdict)) },
  )
}
