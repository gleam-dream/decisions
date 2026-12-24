// Control for use_a_verdicts_answer_as_an_occurrence.
import decisions
import decisions/occurrence
import decisions/vocabulary.{Approve}
import decisions_usage/first_point

pub fn approve(tx, card) {
  case decisions.decide(first_point.desk(), tx, card, Approve) {
    Ok(decisions.Taken(refund)) -> occurrence.status_name(refund.status)
    Ok(decisions.TurnedDown(refusal: decisions.ToolRefused(reason:), ..)) ->
      reason
    Ok(decisions.TurnedDown(refusal: decisions.PolicyDenies(reason:), ..)) ->
      reason.category
    Error(refusal) -> decisions.describe(refusal)
  }
}
