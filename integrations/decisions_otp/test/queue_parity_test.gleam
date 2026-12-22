//// Where the in-memory store's queues must agree with PostgreSQL's: an
//// occurrence set aside stays out of them, and an occurrence with no due
//// time comes after every one that has a due time.

import decisions
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions_otp/store
import gleam/option.{None}
import gleam/time/duration
import gleam/time/timestamp
import support/lab

/// `Backlog.set_aside_occurrence` takes an occurrence out of every queue
/// and of `waiting`. A person who opens its card afterwards (from a link
/// they already had) appends an entry, which must not put it back.
pub fn an_occurrence_set_aside_stays_out_after_a_later_append_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.aside", None), lab.asking("finance"))
  let assert Ok(known) =
    store.transaction(s, lab.recommend(
      desk,
      _,
      "aside-1",
      about: lab.ana,
      output: "80.00",
      by: Rules("rules", "1"),
      score: 0.5,
    ))
  let waiting = fn() {
    lab.within(s, store.port().waiting(_, "lab.aside", lab.ana))
  }
  assert store.queue(s, "finance") == [known.id]
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      store.backlog(s).set_aside_occurrence(
        tx,
        decisions.key_to_string(known.id),
        "poison",
      )
    })
  assert #(store.queue(s, "finance"), waiting()) == #([], Ok([]))
  let before = store.entries(s, known.id)
  let assert Ok(_) =
    store.transaction(
      s,
      decisions.open(
        desk,
        _,
        occurrence: known.id,
        by: lab.bia,
        latest: fn(ref) { ref.revision },
      ),
    )
  // Opening the card did append.
  assert store.entries(s, known.id) != before
  assert #(store.queue(s, "finance"), waiting()) == #([], Ok([]))
  // A restart keeps it out too.
  let assert Ok(again) = store.restart(s, store.defaults())
  let assert Ok(_) =
    store.transaction(
      again,
      decisions.open(
        desk,
        _,
        occurrence: known.id,
        by: lab.felipe,
        latest: fn(ref) { ref.revision },
      ),
    )
  assert store.queue(again, "finance") == []
}

/// The queue is the soonest due first, those with no due time last. A
/// deadline is accepted up to the year 9999, so one in 2300 still comes
/// before none at all.
pub fn a_far_deadline_comes_before_no_deadline_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.far", None), lab.asking("finance"))
  let ask = fn(key, bounded) {
    let expectation =
      decisions.expectation(
        trigger: Trigger("lab", key),
        about: lab.ana,
        recommend_by: decisions.Within(duration.hours(24)),
        tries: lab.tries(20),
      )
      |> bounded
    let assert Ok(decisions.OnceRecommended(known)) =
      store.transaction(s, decisions.recommend_once(
        desk,
        _,
        key: lab.key_of(key),
        expectation:,
        proposal: decisions.proposal(
          context: Manifest(refs: [], renderer: "lab-1"),
          recommending: Recommendation(
            output: "80.00",
            by: Rules("rules", "1"),
            explanation: RuleFired("lab"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        ),
      ))
    known.id
  }
  // 2300-01-01T00:00:00Z
  let far = timestamp.from_unix_seconds(10_413_792_000)
  let undated = ask("undated", fn(expectation) { expectation })
  let dated = ask("dated", decisions.decided_by(_, at: far))
  assert store.queue(s, "finance") == [dated, undated]
}
