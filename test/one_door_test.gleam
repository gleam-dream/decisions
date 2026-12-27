//// One door per key (ADR 0098): every record begins with its expectation,
//// and `recommend_once` writes the expectation and the recommendation
//// together on a new key, or settles the open try on an expected one.

import decisions
import decisions/ending
import decisions/entry
import decisions/key
import decisions/memory
import decisions/store
import decisions/testing
import decisions/vocabulary
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/proposing
import support/replies
import support/world

fn kinds(memory: memory.Memory, key: String) -> List(String) {
  memory.entries(memory, proposing.key_of(key))
  |> list.map(fn(stored) { stored.kind })
}

fn fresh() -> memory.Memory {
  let memory = memory.new()
  memory.set_clock(memory, world.t0())
  memory
}

fn once(
  memory: memory.Memory,
  key: String,
) -> Result(decisions.Once(String), decisions.Refusal) {
  let proposed = replies.proposal(key)
  memory.transaction(memory, decisions.recommend_once(
    replies.desk(),
    _,
    key: proposing.key_of(key),
    trigger: proposed.trigger,
    about: proposed.about,
    proposal: proposing.bare(proposed),
  ))
}

/// A new key holds its expectation before its recommendation, both written
/// by the one call.
pub fn recommend_once_on_a_new_key_writes_the_expectation_first_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(_)) = once(memory, "new")
  let assert ["expected", "recommended", ..] = kinds(memory, "new")
}

/// A key with an open expectation is recommended by the same call: it
/// settles the key's open try.
pub fn recommend_once_on_an_expected_key_recommends_it_test() {
  let memory = fresh()
  let assert Ok(decisions.Open(_)) =
    memory.transaction(memory, decisions.expect(
      replies.desk(),
      _,
      key: proposing.key_of("open"),
      expectation: replies.expectation(
        "open",
        decisions.Within(duration.hours(1)),
      ),
    ))
  let assert Ok(decisions.OnceRecommended(_)) = once(memory, "open")
  let assert ["expected", "recommended", ..] = kinds(memory, "open")
}

/// The same call again finds the occurrence and writes nothing.
pub fn recommend_once_again_writes_nothing_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(first)) = once(memory, "twice")
  let written = kinds(memory, "twice")
  let assert Ok(decisions.OnceRecommended(again)) = once(memory, "twice")
  assert again.id == first.id
  assert kinds(memory, "twice") == written
}

/// The expectation of a new key is due when it is recommended, and a
/// recommendation written with its expectation is never late.
pub fn a_new_keys_expectation_is_due_now_and_never_late_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(made)) = once(memory, "new")
  let assert ["expected", "recommended", ..rest] = kinds(memory, "new")
  assert !list.contains(rest, "expired")
  let assert [entry.Entry(event: entry.Expected(recommend_by:, ..), ..), ..] =
    made.entries
  assert recommend_by == world.t0()
}

/// An expected key keeps the deadlines and the tries it was expected with:
/// the recommendation adds no expectation of its own.
pub fn an_expected_key_keeps_its_own_expectation_test() {
  let memory = fresh()
  let expectation =
    replies.expectation("open", decisions.Within(duration.hours(24)))
    |> decisions.decided_by(at: timestamp.add(world.t0(), duration.hours(48)))
  let assert Ok(decisions.Open(_)) =
    memory.transaction(memory, decisions.expect(
      replies.desk(),
      _,
      key: proposing.key_of("open"),
      expectation:,
    ))
  memory.set_clock(memory, timestamp.add(world.t0(), duration.hours(23)))
  let assert Ok(decisions.OnceRecommended(made)) = once(memory, "open")
  assert made.valid_until == Some(timestamp.add(world.t0(), duration.hours(48)))
  let assert ["expected", "recommended", ..] = kinds(memory, "open")
}

/// An expected key whose own deadline passed ends by it, and the
/// recommendation is not written.
pub fn an_expected_key_past_its_own_deadline_has_ended_test() {
  let memory = fresh()
  let assert Ok(decisions.Open(_)) =
    memory.transaction(memory, decisions.expect(
      replies.desk(),
      _,
      key: proposing.key_of("open"),
      expectation: replies.expectation(
        "open",
        decisions.Within(duration.hours(1)),
      ),
    ))
  memory.set_clock(memory, timestamp.add(world.t0(), duration.hours(2)))
  assert once(memory, "open") == Ok(decisions.OnceEnded(ending.DeadlinePassed))
  assert kinds(memory, "open") == ["expected", "expired"]
}

/// The stored recommendation names neither the trigger nor the subject:
/// the record's expectation holds them, and the occurrence reads them
/// from it.
pub fn the_stored_recommendation_repeats_no_trigger_or_subject_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(made)) = once(memory, "plain")
  let assert Ok(recommended) =
    memory.entries(memory, proposing.key_of("plain"))
    |> list.find(fn(stored) { stored.kind == "recommended" })
  assert !string.contains(recommended.event, "\"trigger\"")
  assert !string.contains(recommended.event, "\"subject\"")
  let proposed = replies.proposal("plain")
  assert made.trigger == proposed.trigger
  assert made.subject == proposed.about
}

/// A key is text a store can hold: not empty, at most 255 bytes, and no
/// U+0000.
pub fn a_key_is_text_a_store_can_hold_test() {
  assert decisions.key("") == Error(key.EmptyKey)
  assert decisions.key(string.repeat("é", 128))
    == Error(key.KeyTooLong(bytes: 256))
  assert decisions.key("a\u{0}b") == Error(key.KeyHoldsNul)
  let assert Ok(key) = decisions.key(string.repeat("a", 255))
  assert decisions.key_to_string(key) == string.repeat("a", 255)
}

/// `new_key` takes a fresh key from the store.
pub fn new_key_takes_a_fresh_key_test() {
  let memory = fresh()
  let assert Ok(#(one, two)) =
    memory.transaction(memory, fn(tx) {
      Ok(#(
        decisions.new_key(replies.desk(), tx),
        decisions.new_key(replies.desk(), tx),
      ))
    })
  assert one != two
}

/// An id a store hands back that is not a key is a corrupt record:
/// `new_key` refuses it as unreadable instead of acting on it, and the
/// invariant check reports it.
pub fn a_stored_id_that_is_not_a_key_is_a_corrupt_record_test() {
  let memory = fresh()
  let corrupt =
    store.Port(
      ..memory.port(),
      waiting: fn(_, _, _) { Ok([""]) },
      new_id: fn(_) { "" },
    )
  let desk =
    decisions.desk(
      decisions.point_of(replies.desk()),
      drives: fn(_) {
        decisions.Gated(
          name: "send",
          guard: fn(_, _) { Ok([]) },
          execute: fn(_, _) { Ok(Nil) },
        )
      },
      under: fn(_) { Error("unused") },
      over: corrupt,
    )
  let assert Error(decisions.Unreadable(_)) =
    memory.transaction(memory, decisions.new_key(desk, _))
  let inspection =
    store.Inspection(..memory.inspection(), occurrences: fn(_, _) { Ok([""]) })
  let assert Ok(Error([
    testing.Violation(invariant: "readable", occurrence: None, ..),
  ])) =
    memory.transaction(memory, fn(tx) {
      Ok(testing.check(tx, inspection, [testing.audit_record(replies.desk())]))
    })
}

/// `happened` reads the ids `waiting` returns one record at a time: one
/// that is not a key is reported as corrupt, as the store holds it, and the
/// other records are still superseded.
pub fn happened_reports_a_corrupt_id_and_supersedes_the_others_test() {
  let memory = fresh()
  let key = proposing.key_of("waits")
  let by = decisions.Within(duration.hours(1))
  let assert Ok(decisions.Open(_)) =
    memory.transaction(memory, decisions.expect(
      replies.desk(),
      _,
      key:,
      expectation: replies.expectation("waits", by),
    ))
  let port = memory.port()
  let corrupt =
    store.Port(..port, waiting: fn(tx, point, subject) {
      case port.waiting(tx, point, subject) {
        Ok(ids) -> Ok(["", ..ids])
        Error(error) -> Error(error)
      }
    })
  let desk =
    decisions.desk(
      decisions.point_of(replies.desk()),
      drives: fn(_) {
        decisions.Gated(
          name: "send",
          guard: fn(_, _) { Ok([]) },
          execute: fn(_, _) { Ok(Nil) },
        )
      },
      under: fn(_) { Error("unused") },
      over: corrupt,
    )
  let assert Ok(decisions.Supersession(
    expired: [],
    not_begun: [superseded],
    unreadable: [],
    corrupt: [""],
  )) =
    memory.transaction(memory, decisions.happened(
      desk,
      _,
      "superseded",
      about: vocabulary.Subject("person", "waits"),
    ))
  assert superseded == key
}

/// `once_occurrence` gives the occurrence `recommend_once` answered, or
/// refuses a key whose expectation ended with `EndedBefore`, the refusal
/// `read` gives such a key.
pub fn once_occurrence_is_the_occurrence_or_how_the_key_ended_test() {
  let memory = fresh()
  let assert Ok(once) = once(memory, "found")
  let assert Ok(found) = decisions.once_occurrence(once)
  assert found.id == proposing.key_of("found")
  assert decisions.once_occurrence(decisions.OnceEnded(ending.DeadlinePassed))
    == Error(decisions.EndedBefore(ending.DeadlinePassed))
}
