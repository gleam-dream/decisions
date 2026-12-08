// Must not compile: an attempt given another number, to record a failure
// twice or to skip one. The number is the record's, inside the opaque
// `Attempt`.
import decisions

pub fn renumber(attempt: decisions.Attempt) {
  decisions.Attempt(..attempt, number: decisions.attempt_number(attempt) + 1)
}
