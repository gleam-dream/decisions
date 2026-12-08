// Control for build_an_attempt, renumber_an_attempt,
// read_an_attempts_fields: an attempt comes from the record and is read
// through its functions.
import decisions

pub fn peek(attempt: decisions.Attempt) {
  #(
    decisions.attempt_number(attempt) + 1,
    decisions.attempt_due(attempt),
  )
}
