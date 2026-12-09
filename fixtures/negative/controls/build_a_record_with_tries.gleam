// Control for build_tries, an_int_for_a_pending_records_tries and
// an_int_for_an_expected_entrys_tries: `decisions/tries` is reachable, and
// a stored `expected` entry and a record not begun take the `Tries` that
// `decisions.tries` made.
import decisions/entry
import decisions/occurrence
import decisions/tries.{type Tries}
import gleam/option.{None}

pub fn counted(tries: Tries) -> Int {
  tries.count(tries)
}

pub fn stored(trigger, subject, by, tries: Tries) {
  entry.Expected(
    point: "refund",
    trigger:,
    subject:,
    recommend_by: by,
    decide_by: None,
    tries:,
  )
}

pub fn pending(id, trigger, subject, at, tries: Tries) {
  occurrence.Pending(
    id:,
    point: "refund",
    subject:,
    trigger:,
    since: at,
    attempts: [],
    recommend_by: at,
    decide_by: None,
    tries:,
    ended: None,
  )
}
