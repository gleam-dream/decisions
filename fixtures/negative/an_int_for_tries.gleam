// Must not compile: a bare count for an expectation's tries, which could
// be below one. Pass what `decisions.tries` made.
import decisions

pub fn expectation(trigger, subject, by) {
  decisions.expectation(trigger:, about: subject, recommend_by: by, tries: 0)
}
