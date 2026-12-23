// Control for a_plain_verdict_on_a_bundle, review_a_bundle_with_review and
// a_bundle_verb_on_an_ordinary_point.
import decisions
import decisions/vocabulary.{Reason}
import decisions_usage/bundle as plan
import gleam/option.{None}

pub fn judge(tx, card) {
  decisions.give(
    plan.plans(),
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_judgment(card, decisions.judging(card))) },
  )
}

pub fn reject(tx, card) {
  let reason = Reason("wrong_approach", None)
  decisions.give(
    plan.plans(),
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_rejection(card, reason:, reasons: [])) },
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
