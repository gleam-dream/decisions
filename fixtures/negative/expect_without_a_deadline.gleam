// Must not compile: an expectation with no `recommend_by`, so with no end.
import decisions
import decisions/vocabulary.{Subject, Trigger}

pub fn endless(tries) {
  decisions.expectation(
    trigger: Trigger("message", "m1"),
    about: Subject("party", "ana"),
    tries:,
  )
}
