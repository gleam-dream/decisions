//// The stored form of an expectation's two deadlines (ADR 0093).

import decisions
import decisions/ending
import decisions/entry
import decisions/memory
import decisions/occurrence
import decisions/store.{Stored}
import decisions/vocabulary.{Subject, Trigger}
import decisions/wire
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import support/expecting
import support/proposing
import support/replies
import support/world

const point = "replies"

fn expected(
  recommend_by: timestamp.Timestamp,
  decide_by: option.Option(timestamp.Timestamp),
) -> entry.Entry(String) {
  entry.Entry(
    seq: 1,
    at: world.t0(),
    event: entry.Expected(
      point:,
      trigger: Trigger("replies", "k"),
      subject: Subject("person", "k"),
      recommend_by:,
      decide_by:,
      tries: proposing.tries(20),
    ),
  )
}

fn stored_text(entry: entry.Entry(String)) -> String {
  let assert Ok(stored) = entry.to_stored(entry, wire.text())
  stored.event
}

fn decoded(text: String) -> Result(entry.Entry(String), Nil) {
  entry.from_stored(
    Stored(seq: 1, at: world.t0(), kind: "expected", event: text),
    wire.text(),
  )
  |> result.replace_error(Nil)
}

const head_of_text =
  "{\"point\":\"replies\",\"trigger\":{\"kind\":\"replies\",\"id\":\"k\"},\"subject\":{\"kind\":\"person\",\"id\":\"k\"}"

fn at(ms: Int) -> timestamp.Timestamp {
  wire.from_milliseconds(ms)
}

/// `recommend_by` is always stored, and `decide_by` beside it when the
/// expectation gives one, even when the two coincide: there is no null.
pub fn the_deadlines_are_stored_in_their_own_members_test() {
  assert stored_text(expected(
      at(1_800_000_900_000),
      Some(at(1_800_014_400_000)),
    ))
    == head_of_text
    <> ",\"recommend_by\":1800000900000,\"decide_by\":1800014400000,\"tries\":20}"
  assert stored_text(expected(
      at(1_800_000_900_000),
      Some(at(1_800_000_900_000)),
    ))
    == head_of_text
    <> ",\"recommend_by\":1800000900000,\"decide_by\":1800000900000,\"tries\":20}"
  assert stored_text(expected(at(1_800_000_900_000), None))
    == head_of_text <> ",\"recommend_by\":1800000900000,\"tries\":20}"
}

/// Each stored shape decodes back to the deadlines it was written from.
pub fn every_stored_shape_decodes_test() {
  let shapes = [
    expected(at(1_800_000_900_000), Some(at(1_800_000_900_000))),
    expected(at(1_800_000_900_000), Some(at(1_800_014_400_000))),
    expected(at(1_800_000_900_000), None),
  ]
  list.each(shapes, fn(shape) {
    assert decoded(stored_text(shape)) == Ok(shape)
  })
}

/// An expectation is stored with its `recommend_by`: one without it, or
/// with a `valid_until` in its place, does not decode.
pub fn an_expectation_without_recommend_by_does_not_decode_test() {
  let refused = [
    "}",
    ",\"valid_until\":1800000900000}",
    ",\"valid_until\":null}",
    ",\"decide_by\":1800000900000,\"tries\":20}",
  ]
  list.each(refused, fn(tail) {
    assert #(tail, decoded(head_of_text <> tail)) == #(tail, Error(Nil))
  })
}

/// An expectation whose two deadlines differ lapses at `recommend_by`,
/// and the occurrence recommended before it is decided by `decide_by`.
pub fn recommend_by_ends_the_expectation_and_decide_by_bounds_the_decision_test() {
  let memory = memory.new()
  memory.set_clock(memory, world.t0())
  let desk = replies.desk()
  let recommend_by = at(1_800_000_900_000)
  let decide_by = at(1_800_014_400_000)
  let assert Ok(Nil) =
    memory.transaction(memory, fn(tx) {
      let event =
        entry.Expected(
          point:,
          trigger: Trigger("replies", "split"),
          subject: Subject("person", "split"),
          recommend_by:,
          decide_by: Some(decide_by),
          tries: proposing.tries(20),
        )
      let entries = [entry.Entry(seq: 1, at: world.t0(), event:)]
      let assert Error(occurrence.NotYet(pending)) =
        occurrence.fold(proposing.key_of("split"), entries)
      let assert Ok(stored) =
        list.try_map(entries, entry.to_stored(_, wire.text()))
      memory.port().append(
        tx,
        proposing.key_of("split"),
        occurrence.pending_head(pending),
        stored,
      )
    })
  let assert Ok(decisions.NotBegun(pending)) =
    memory.transaction(memory, decisions.read_record(
      desk,
      _,
      key: proposing.key_of("split"),
    ))
  assert pending.recommend_by == recommend_by
  assert pending.decide_by == Some(decide_by)
  assert occurrence.pending_head(pending).due == Some(recommend_by)
  memory.advance(memory, duration.minutes(14))
  let assert Ok(decisions.Recommended(known)) =
    memory.transaction(memory, expecting.recommend(
      desk,
      _,
      key: "split",
      proposal: replies.proposal("split"),
    ))
  assert known.valid_until == Some(decide_by)
  assert known.status != occurrence.Expired(ending.DeadlinePassed)
}

/// A deadline past the year 9999 is not written in either member, as it
/// would not decode: what the store refuses to read it refuses to write.
pub fn a_deadline_past_the_year_9999_is_not_written_test() {
  let past = at(253_402_300_800_000)
  let last = at(253_402_300_799_999)
  let refused = [
    expected(past, None),
    expected(at(1_800_000_900_000), Some(past)),
    expected(last, Some(past)),
    expected(past, Some(past)),
  ]
  list.each(refused, fn(event) {
    assert #(event, result.is_error(entry.to_stored(event, wire.text())))
      == #(event, True)
  })
  let assert Ok(_) = entry.to_stored(expected(last, None), wire.text())
}

/// The members decode strictly: a decision deadline earlier than
/// `recommend_by`, a null member and an instant past the year 9999 are not
/// entries this version writes, and do not decode.
pub fn the_deadline_members_decode_strictly_test() {
  let refused = [
    ",\"recommend_by\":1800014400000,\"decide_by\":1800000900000,\"tries\":20}",
    ",\"recommend_by\":null}",
    ",\"recommend_by\":1800000900000,\"decide_by\":null}",
    ",\"recommend_by\":253402300800000}",
    ",\"recommend_by\":1800000900000,\"decide_by\":253402300800000}",
  ]
  list.each(refused, fn(tail) {
    assert #(tail, decoded(head_of_text <> tail)) == #(tail, Error(Nil))
  })
  // Nor does this version write such a pair.
  let assert Error(_) =
    entry.to_stored(
      expected(at(1_800_014_400_000), Some(at(1_800_000_900_000))),
      wire.text(),
    )
}
