// Control for build_a_plan_card and decide_with_a_plan_card: a plan card
// from `decisions.open_plan`, judged with `decisions.close`.
import decisions
import decisions/memory.{type Tx}
import decisions/vocabulary
import decisions_usage/bundle

pub fn approve(tx: Tx) {
  let bia = vocabulary.Validator(subject: "bia", holds: ["operators"])
  case
    decisions.open_plan(
      bundle.plans(),
      tx,
      bundle: "deploy-9",
      by: bia,
      latest: fn(ref) { ref.revision },
    )
  {
    Ok(card) -> decisions.close(bundle.plans(), tx, card, decisions.ApprovePlan)
    Error(refusal) -> Error(refusal)
  }
}
