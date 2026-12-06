// Must not compile: an expectation built as a record, which could leave
// out its deadline. Build one with `decisions.expectation`.
import decisions
import gleam/option.{None}

pub fn forge(trigger, subject, by) {
  decisions.Expectation(
    trigger:,
    subject:,
    recommend_by: decisions.At(by),
    decide_by: None,
  )
}
