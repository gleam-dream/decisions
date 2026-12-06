// Control for build_an_expectation, expect_without_a_deadline.
import decisions
import decisions/vocabulary.{Subject, Trigger}
import gleam/time/duration

pub fn sound() {
  decisions.expectation(
    trigger: Trigger("message", "m1"),
    about: Subject("party", "ana"),
    recommend_by: decisions.Within(duration.minutes(15)),
  )
}
