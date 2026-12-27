// Must not compile: a proposal that names its trigger and subject. They are
// the key's, given to `recommend_once` or `expect` beside the proposal.
import decisions

pub fn propose(trigger, subject, context, recommendation) {
  decisions.proposal(
    trigger:,
    about: subject,
    context:,
    recommending: recommendation,
  )
}
