//// One door per key (ADR 0098): every record begins with its expectation,
//// and `recommend_once` writes the expectation and the recommendation
//// together on a new key, or settles the open try on an expected one.

import decisions
import decisions/ending
import decisions/key
import decisions/memory
import decisions/occurrence
import decisions/store
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/proposing
import support/replies

fn kinds(memory: memory.Memory, key: String) -> List(String) {
  memory.entries(memory, proposing.key_of(key))
  |> list.map(fn(stored) { stored.kind })
}

fn fresh() -> memory.Memory {
  let memory = memory.new()
  memory.set_clock(memory, replies.t0())
  memory
}

fn once(
  memory: memory.Memory,
  key: String,
  by: decisions.Deadline,
) -> Result(decisions.Once(String), decisions.Refusal) {
  memory.transaction(memory, decisions.recommend_once(
    replies.desk(),
    _,
    key: proposing.key_of(key),
    expectation: replies.expectation(key, by),
    proposal: proposing.bare(replies.proposal(key)),
  ))
}

/// A new key holds its expectation before its recommendation, both written
/// by the one call.
pub fn recommend_once_on_a_new_key_writes_the_expectation_first_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(_)) =
    once(memory, "new", decisions.Within(duration.hours(1)))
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
  let assert Ok(decisions.OnceRecommended(_)) =
    once(memory, "open", decisions.Within(duration.hours(1)))
  let assert ["expected", "recommended", ..] = kinds(memory, "open")
}

/// The same call again finds the occurrence and writes nothing.
pub fn recommend_once_again_writes_nothing_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(first)) =
    once(memory, "twice", decisions.Within(duration.hours(1)))
  let written = kinds(memory, "twice")
  let assert Ok(decisions.OnceRecommended(again)) =
    once(memory, "twice", decisions.Within(duration.hours(1)))
  assert again.id == first.id
  assert kinds(memory, "twice") == written
}

/// A recommendation written in the same append as its expectation is
/// never late, even when the expectation's `recommend_by` has passed.
pub fn a_recommendation_written_with_its_expectation_is_never_late_test() {
  let memory = fresh()
  let past = timestamp.add(replies.t0(), duration.hours(-1))
  let assert Ok(decisions.OnceRecommended(made)) =
    once(memory, "past", decisions.At(past))
  let assert ["expected", "recommended", ..rest] = kinds(memory, "past")
  assert !list.contains(rest, "expired")
  assert made.status != occurrence.Expired(ending.DeadlinePassed)
}

/// The stored recommendation names neither the trigger nor the subject:
/// the record's expectation holds them, and the occurrence reads them
/// from it.
pub fn the_stored_recommendation_repeats_no_trigger_or_subject_test() {
  let memory = fresh()
  let assert Ok(decisions.OnceRecommended(made)) =
    once(memory, "plain", decisions.Within(duration.hours(1)))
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

/// A record the store holds under text that is not a key is a corrupt
/// record: a verb that reads its id from the store refuses it as
/// unreadable instead of acting on it.
pub fn a_stored_id_that_is_not_a_key_is_a_corrupt_record_test() {
  let memory = fresh()
  let assert Ok(decisions.Open(_)) =
    memory.transaction(memory, decisions.expect(
      replies.desk(),
      _,
      key: proposing.key_of("whole"),
      expectation: replies.expectation(
        "whole",
        decisions.Within(duration.hours(1)),
      ),
    ))
  let whole = proposing.key_of("whole")
  let assert Ok(Nil) =
    memory.transaction(memory, fn(tx) {
      let assert Ok(Some(head)) =
        memory.inspection().head(tx, key.to_string(whole))
      memory.port().append(tx, "", head, memory.entries(memory, whole))
    })
  let assert Error(decisions.Unreadable(_)) =
    memory.transaction(memory, decisions.happened(
      replies.desk(),
      _,
      "superseded",
      about: { replies.proposal("whole") }.about,
    ))
  let nameless =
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
      over: store.Port(..memory.port(), new_id: fn(_) { "" }),
    )
  let assert Error(decisions.Unreadable(_)) =
    memory.transaction(memory, decisions.new_key(nameless, _))
}
