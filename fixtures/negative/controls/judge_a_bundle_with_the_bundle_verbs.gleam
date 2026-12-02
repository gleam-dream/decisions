// Control for decide_a_bundle_with_decide, review_a_bundle_with_review and
// a_bundle_verb_on_an_ordinary_point.
import decisions
import decisions/vocabulary.{Reason}
import decisions_usage/bundle as plan
import gleam/option.{None}

pub fn judge(tx, card, final, reasons) {
  decisions.decide_bundle(plan.plans(), tx, card, final:, reasons:)
}

pub fn reject(tx, card) {
  decisions.reject_bundle(
    plan.plans(),
    tx,
    card,
    reason: Reason("wrong_approach", None),
    reasons: [],
  )
}

pub fn review(tx, card, final, reasons) {
  decisions.review_bundle(plan.plans(), tx, card, final:, reasons:)
}

pub fn reject_on_review(tx, card) {
  decisions.reject_reviewed_bundle(
    plan.plans(),
    tx,
    card,
    reason: Reason("wrong_approach", None),
    reasons: [],
  )
}
