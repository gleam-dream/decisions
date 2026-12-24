// Must not compile: a caller that takes every `Ok` of `decide` for a verdict
// that stands. A verdict turned down is `Ok` too, so the answer is matched
// first.
import decisions
import decisions/occurrence
import decisions/vocabulary.{Approve}
import decisions_usage/first_point

pub fn approve(tx, card) {
  case decisions.decide(first_point.desk(), tx, card, Approve) {
    Ok(refund) -> occurrence.status_name(refund.status)
    Error(decisions.ToolRefused(reason:)) -> reason
    Error(refusal) -> decisions.describe(refusal)
  }
}
