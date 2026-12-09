// Must not compile: a proposal that hangs from a bundle. Only a hand-over
// makes a delegate occurrence; an application's proposal hangs from a run
// or an occurrence.
import decisions
import decisions/vocabulary

pub fn forged(proposal) {
  decisions.hanging_from(proposal, vocabulary.ParentBundle("order-1"))
}
