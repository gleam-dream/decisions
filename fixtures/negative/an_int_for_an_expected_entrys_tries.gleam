// Must not compile: an `expected` entry built with a bare count of tries,
// which could be below one and then not read back. It holds a `Tries`.
import decisions/entry
import gleam/option.{None}

pub fn stored(trigger, subject, by) {
  entry.Expected(
    point: "refund",
    trigger:,
    subject:,
    recommend_by: by,
    decide_by: None,
    tries: 0,
  )
}
