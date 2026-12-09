// Must not compile: an expectation with no `recommend_by`. There is no
// expectation without an end.
import decisions

pub fn expectation(trigger, subject, tries) {
  decisions.expectation(trigger:, about: subject, tries:)
}
