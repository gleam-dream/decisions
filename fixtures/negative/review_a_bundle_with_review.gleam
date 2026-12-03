// Must not compile: a plain review on a bundle point's desk. It would
// correct the released list with no reason per changed item.
import decisions
import decisions/vocabulary.{Correct, Reason}
import decisions_usage/bundle as plan
import gleam/option.{None}

pub fn bypass(tx, card, final) {
  decisions.review(
    plan.plans(),
    tx,
    card,
    Correct(output: final, reason: Reason("revised", None)),
  )
}
