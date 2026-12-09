//// One door per key (ADR 0098): every record begins with its expectation,
//// and `recommend_once` writes the expectation and the recommendation
//// together on a new key, or settles the open try on an expected one.

import decisions
import decisions/memory
import gleam/list
import gleam/string
import gleam/time/duration
import support/mixed

fn kinds(memory: memory.Memory, key: String) -> List(String) {
  memory.entries(memory, key) |> list.map(fn(stored) { stored.kind })
}

fn fresh() -> memory.Memory {
  let memory = memory.new()
  memory.set_clock(memory, mixed.t0())
  memory
}

/// A new key holds its expectation before its recommendation, both written
/// by the one call.
pub fn recommend_once_on_a_new_key_writes_the_expectation_first_test() {
  let memory = fresh()
  let assert Ok(_) =
    memory.transaction(memory, decisions.recommend_once(
      mixed.desk(),
      _,
      key: "new",
      proposal: mixed.proposal("new"),
    ))
  let assert ["expected", "recommended", ..] = kinds(memory, "new")
}

/// A key with an open expectation is recommended by the same call: it
/// settles the key's open try instead of being refused.
pub fn recommend_once_on_an_expected_key_recommends_it_test() {
  let memory = fresh()
  let assert Ok(_) =
    memory.transaction(memory, decisions.expect(
      mixed.desk(),
      _,
      key: "open",
      expectation: mixed.expectation(
        "open",
        decisions.Within(duration.hours(1)),
      ),
    ))
  let assert Ok(_) =
    memory.transaction(memory, decisions.recommend_once(
      mixed.desk(),
      _,
      key: "open",
      proposal: mixed.proposal("open"),
    ))
  let assert ["expected", "recommended", ..] = kinds(memory, "open")
}

/// The stored recommendation names neither the trigger nor the subject:
/// the record's expectation holds them.
pub fn the_stored_recommendation_repeats_no_trigger_or_subject_test() {
  let memory = fresh()
  let assert Ok(_) =
    memory.transaction(memory, decisions.recommend_once(
      mixed.desk(),
      _,
      key: "plain",
      proposal: mixed.proposal("plain"),
    ))
  let assert Ok(recommended) =
    memory.entries(memory, "plain")
    |> list.find(fn(stored) { stored.kind == "recommended" })
  assert !string.contains(recommended.event, "\"trigger\"")
  assert !string.contains(recommended.event, "\"subject\"")
}
