// Control for a_proposal_hanging_from_a_bundle: a proposal hanging from
// a run.
import decisions
import decisions/vocabulary

pub fn follow(proposal) {
  decisions.hanging_from(proposal, vocabulary.FromRun("run-1"))
}
