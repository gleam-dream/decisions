// Must not compile: a plain verdict on a bundle point's desk. It would
// correct the list with no reason per changed item.
import decisions
import decisions/vocabulary.{Correct, Reason}
import decisions_usage/bundle as plan
import gleam/option.{None}

pub fn bypass(tx, card, final) {
  decisions.decide(
    plan.plans(),
    tx,
    card,
    Correct(output: final, reason: Reason("revised", None)),
  )
}
