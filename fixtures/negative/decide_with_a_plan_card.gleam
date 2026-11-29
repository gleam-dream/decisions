// Must not compile: a plan given a verdict through `decide`, as if it were
// an ordinary occurrence. Only `close` judges a plan.
import decisions
import decisions/memory.{type Tx}
import decisions/vocabulary.{Approve}
import decisions_usage/bundle

pub fn approve(tx: Tx, card: decisions.PlanCard) {
  decisions.decide(decisions.items_of(bundle.plans()), tx, card, Approve)
}
