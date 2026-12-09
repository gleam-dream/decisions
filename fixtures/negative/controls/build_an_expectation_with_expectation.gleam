// Control for build_an_expectation, expect_without_a_deadline,
// an_expectation_without_tries, build_tries and an_int_for_tries: tries
// made by `decisions.tries`, and an expectation with its deadline and its
// tries.
import decisions
import decisions/vocabulary.{Subject, Trigger}
import gleam/result
import gleam/time/duration

pub fn sound() -> Result(decisions.Expectation, decisions.TriesError) {
  use tries <- result.map(decisions.tries(3))
  decisions.expectation(
    trigger: Trigger("message", "m1"),
    about: Subject("party", "ana"),
    recommend_by: decisions.Within(duration.minutes(15)),
    tries:,
  )
}
