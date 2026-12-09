// Control for a_proposal_hanging_from_a_bundle and
// call_withdraw_expectation: a proposal hanging from a run, and a key's
// try settled `Abandon`.
import decisions
import decisions/vocabulary

pub fn follow(proposal) {
  decisions.hanging_from(proposal, vocabulary.FromRun("run-1"))
}

pub fn stop(desk, tx, attempt) {
  decisions.settle(desk, tx, attempt:, with: decisions.Abandon("moot"))
}
