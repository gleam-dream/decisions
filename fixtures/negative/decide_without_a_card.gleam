// Must not compile: a verdict given on an occurrence id, with no card
// ever opened.
import decisions
import decisions/vocabulary.{Approve}

pub fn rubber_stamp() {
  decisions.with_verdict("occ-1", Approve)
}
