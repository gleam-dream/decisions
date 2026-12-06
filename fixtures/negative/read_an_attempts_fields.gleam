// Must not compile: the attempt's fields are not reachable outside the
// library; only `attempt_number` and `attempt_due` read it.
import decisions

pub fn peek(attempt: decisions.Attempt) {
  attempt.number + 1
}
