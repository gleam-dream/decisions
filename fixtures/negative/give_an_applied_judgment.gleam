// Must not compile: a judgment applied to lists the caller supplies, given
// as the operator's judgment. `decide_bundle` reads the list shown, the
// items set aside and the items out from the record, never from its caller.
import decisions
import decisions/bundle
import decisions_usage/bundle as plan

pub fn forge(tx, card, shown) {
  let invented =
    bundle.apply(
      decisions.judging(card),
      to: shown,
      set_aside: [],
      out: [],
      delegates: [],
    )
  decisions.decide_bundle(plan.plans(), tx, card, invented)
}
