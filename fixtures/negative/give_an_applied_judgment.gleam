// Must not compile: a judgment applied to lists the caller supplies, given
// as the operator's judgment. `with_judgment` reads the list shown, the
// items set aside and the items out from the record, never from its caller.
import decisions
import decisions/bundle

pub fn forge(card, shown) {
  let invented =
    bundle.apply(
      decisions.judging(card),
      to: shown,
      set_aside: [],
      out: [],
      delegates: [],
    )
  decisions.with_judgment(card, invented)
}
