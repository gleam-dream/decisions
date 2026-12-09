// Must not compile: an expectation that names no tries. Every expectation
// says how many tries may fail before it ends.
import decisions

pub fn expectation(trigger, subject, by) {
  decisions.expectation(trigger:, about: subject, recommend_by: by)
}
