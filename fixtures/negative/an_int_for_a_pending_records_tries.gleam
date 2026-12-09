// Must not compile: a record not begun built with a bare count of tries.
// It holds a `Tries`, at least one.
import decisions/occurrence
import gleam/option.{None}

pub fn pending(id, trigger, subject, at) {
  occurrence.Pending(
    id:,
    point: "refund",
    subject:,
    trigger:,
    since: at,
    attempts: [],
    recommend_by: at,
    decide_by: None,
    tries: 0,
    ended: None,
  )
}
