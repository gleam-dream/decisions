//// The stored form of an expectation's two deadlines (ADR 0093), and the
//// records Hex decisions 0.5.0 wrote, read by this version.

import decisions
import decisions/ending
import decisions/entry
import decisions/memory
import decisions/model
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
import support/legacy

const point = "replies"

fn expected(
  recommend_by: option.Option(timestamp.Timestamp),
  decide_by: option.Option(timestamp.Timestamp),
) -> entry.Entry(String) {
  entry.Entry(
    seq: 1,
    at: legacy.t0(),
    event: entry.Expected(
      point:,
      trigger: Trigger("mixed", "k"),
      subject: Subject("person", "k"),
      recommend_by:,
      decide_by:,
    ),
  )
}

fn stored_text(entry: entry.Entry(String)) -> String {
  let assert Ok(stored) = entry.to_stored(entry, wire.text())
  stored.event
}

fn decoded(text: String) -> Result(entry.Entry(String), Nil) {
  entry.from_stored(
    Stored(seq: 1, at: legacy.t0(), kind: "expected", event: text),
    wire.text(),
  )
  |> result.replace_error(Nil)
}

const head_of_text =
  "{\"point\":\"replies\",\"trigger\":{\"kind\":\"mixed\",\"id\":\"k\"},\"subject\":{\"kind\":\"person\",\"id\":\"k\"}"

fn at(ms: Int) -> timestamp.Timestamp {
  wire.from_milliseconds(ms)
}

/// Two deadlines that coincide are stored as 0.5.0 stored its one
/// deadline, byte for byte; none is stored as none.
pub fn coinciding_deadlines_are_stored_as_0_5_0_stored_one_test() {
  assert stored_text(expected(
      Some(at(1_800_000_900_000)),
      Some(at(1_800_000_900_000)),
    ))
    == head_of_text <> ",\"valid_until\":1800000900000}"
  assert stored_text(expected(None, None)) == head_of_text <> "}"
}

/// Two deadlines that differ are stored apart, and a decision deadline the
/// expectation does not give is left out: there is no null.
pub fn differing_deadlines_are_stored_apart_test() {
  assert stored_text(expected(
      Some(at(1_800_000_900_000)),
      Some(at(1_800_014_400_000)),
    ))
    == head_of_text
    <> ",\"recommend_by\":1800000900000,\"decide_by\":1800014400000}"
  assert stored_text(expected(Some(at(1_800_000_900_000)), None))
    == head_of_text <> ",\"recommend_by\":1800000900000}"
}

/// Each stored shape decodes back to the deadlines it was written from;
/// `valid_until` means both.
pub fn every_stored_shape_decodes_test() {
  let shapes = [
    expected(None, None),
    expected(Some(at(1_800_000_900_000)), Some(at(1_800_000_900_000))),
    expected(Some(at(1_800_000_900_000)), Some(at(1_800_014_400_000))),
    expected(Some(at(1_800_000_900_000)), None),
  ]
  list.each(shapes, fn(shape) {
    assert decoded(stored_text(shape)) == Ok(shape)
  })
}

/// An entry that holds 0.5.0's one deadline and either of the two is not
/// one any version writes, and does not decode, whichever of them holds an
/// instant or null.
pub fn valid_until_beside_another_deadline_does_not_decode_test() {
  let refused = [
    ",\"valid_until\":1,\"recommend_by\":1}",
    ",\"valid_until\":1,\"decide_by\":2}",
    ",\"valid_until\":1,\"recommend_by\":null}",
    ",\"valid_until\":1,\"decide_by\":null}",
    ",\"valid_until\":null,\"recommend_by\":1}",
    ",\"valid_until\":null,\"recommend_by\":1,\"decide_by\":2}",
    ",\"valid_until\":null,\"decide_by\":2}",
  ]
  list.each(refused, fn(tail) {
    assert #(tail, decoded(head_of_text <> tail)) == #(tail, Error(Nil))
  })
}

/// No released version wrote `valid_until: null` on an `expected` entry:
/// each left the member out when there was no deadline. A present null
/// is not an entry any version writes, and does not decode; an absent
/// member still reads as no deadline.
pub fn a_null_valid_until_does_not_decode_test() {
  assert decoded(head_of_text <> ",\"valid_until\":null}") == Error(Nil)
  let assert Ok(_) = decoded(head_of_text <> "}")
}

/// Every row Hex decisions 0.5.0 wrote decodes and is written again by
/// this version byte for byte.
pub fn every_entry_0_5_0_wrote_is_read_and_written_unchanged_test() {
  list.each(legacy.records(), fn(record) {
    list.each(record.entries, fn(stored) {
      let assert Ok(read) = entry.from_stored(stored, wire.text())
      assert entry.to_stored(read, wire.text()) == Ok(stored)
    })
  })
}

fn folded_head(record: legacy.Record) -> store.Head {
  let assert Ok(entries) =
    list.try_map(record.entries, entry.from_stored(_, wire.text()))
  case occurrence.fold(record.id, entries) {
    Ok(known) -> occurrence.head(known)
    Error(occurrence.NotYet(pending)) -> occurrence.pending_head(pending)
    Error(_) -> panic as { record.id <> " does not fold" }
  }
}

/// Every record Hex decisions 0.5.0 wrote folds to the head 0.5.0 wrote
/// beside it, in everything 0.5.0's head held.
pub fn every_record_0_5_0_wrote_folds_to_its_head_test() {
  list.each(legacy.records(), fn(record) {
    let head =
      store.Head(
        ..folded_head(record),
        ended: None,
        attempts: 0,
        last_failure: None,
      )
    assert #(record.id, head) == #(record.id, record.head)
  })
}

/// The head this version folds from a record 0.5.0 wrote also says how it
/// ended and what failed, as it does for a record of this version.
pub fn the_head_of_a_record_0_5_0_wrote_says_how_it_ended_test() {
  let of = fn(id) {
    let head = folded_head(legacy.record(id))
    #(head.ended, head.attempts, head.last_failure)
  }
  assert of("legacy-lapsed")
    == #(Some(ending.BeforeRecommendation(ending.DeadlinePassed)), 0, None)
  assert of("legacy-lapsed-late")
    == #(Some(ending.BeforeRecommendation(ending.DeadlinePassed)), 0, None)
  assert of("legacy-superseded")
    == #(
      Some(ending.BeforeRecommendation(ending.Superseded("superseded"))),
      0,
      None,
    )
  assert of("legacy-unbounded-failed")
    == #(None, 2, Some(model.ProviderFailed("llm", "timed out")))
  assert of("legacy-recommended") == #(None, 0, None)
}

/// An expectation 0.5.0 wrote with a deadline keeps both meanings: the
/// record lapses at it, and the occurrence recommended before it is
/// decided by it.
pub fn a_deadline_0_5_0_wrote_ends_the_expectation_and_bounds_the_decision_test() {
  let memory = memory.new()
  memory.set_clock(memory, legacy.t0())
  legacy.load(memory)
  let desk = legacy.desk()
  let assert Ok(decisions.NotBegun(pending)) =
    memory.transaction(memory, decisions.read_record(
      desk,
      _,
      key: "legacy-until",
    ))
  let due = at(1_800_000_900_000)
  assert pending.recommend_by == Some(due)
  assert pending.decide_by == Some(due)
  memory.advance(memory, duration.minutes(5))
  let assert Ok(known) =
    memory.transaction(memory, expecting.recommend(
      desk,
      _,
      key: "legacy-until",
      proposal: legacy.proposal("legacy-until"),
    ))
  assert known.valid_until == Some(due)
}

/// An expectation whose two deadlines differ lapses at `recommend_by`,
/// and the occurrence recommended before it is decided by `decide_by`.
pub fn recommend_by_ends_the_expectation_and_decide_by_bounds_the_decision_test() {
  let memory = memory.new()
  memory.set_clock(memory, legacy.t0())
  let desk = legacy.desk()
  let recommend_by = at(1_800_000_900_000)
  let decide_by = at(1_800_014_400_000)
  let assert Ok(Nil) =
    memory.transaction(memory, fn(tx) {
      let event =
        entry.Expected(
          point:,
          trigger: Trigger("mixed", "split"),
          subject: Subject("person", "split"),
          recommend_by: Some(recommend_by),
          decide_by: Some(decide_by),
        )
      let entries = [entry.Entry(seq: 1, at: legacy.t0(), event:)]
      let assert Error(occurrence.NotYet(pending)) =
        occurrence.fold("split", entries)
      let assert Ok(stored) =
        list.try_map(entries, entry.to_stored(_, wire.text()))
      memory.port().append(
        tx,
        "split",
        occurrence.pending_head(pending),
        stored,
      )
    })
  let assert Ok(decisions.NotBegun(pending)) =
    memory.transaction(memory, decisions.read_record(desk, _, key: "split"))
  assert pending.recommend_by == Some(recommend_by)
  assert pending.decide_by == Some(decide_by)
  assert occurrence.pending_head(pending).due == Some(recommend_by)
  memory.advance(memory, duration.minutes(14))
  let assert Ok(known) =
    memory.transaction(memory, expecting.recommend(
      desk,
      _,
      key: "split",
      proposal: legacy.proposal("split"),
    ))
  assert known.valid_until == Some(decide_by)
  assert known.status != occurrence.Expired(ending.DeadlinePassed)
}

/// A deadline past the year 9999 is not written in either new member,
/// alone or beside the other, as it would not decode: what the store
/// refuses to read it refuses to write. A coinciding one stays
/// `valid_until`, as 0.5.0 wrote it.
pub fn a_deadline_past_the_year_9999_is_not_written_test() {
  let past = at(253_402_300_800_000)
  let last = at(253_402_300_799_999)
  let refused = [
    expected(Some(past), None),
    expected(Some(at(1_800_000_900_000)), Some(past)),
    expected(Some(last), Some(past)),
  ]
  list.each(refused, fn(event) {
    assert #(event, result.is_error(entry.to_stored(event, wire.text())))
      == #(event, True)
  })
  let assert Ok(_) = entry.to_stored(expected(Some(last), None), wire.text())
  let assert Ok(_) =
    entry.to_stored(expected(Some(past), Some(past)), wire.text())
}

/// The two new members decode strictly: a decision deadline without
/// `recommend_by`, one earlier than it, a null member and an instant past
/// the year 9999 are not entries any version writes, and do not decode.
pub fn the_new_deadline_members_decode_strictly_test() {
  let refused = [
    ",\"decide_by\":1800000900000}",
    ",\"recommend_by\":1800014400000,\"decide_by\":1800000900000}",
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
    entry.to_stored(expected(None, Some(at(1_800_000_900_000))), wire.text())
  let assert Error(_) =
    entry.to_stored(
      expected(Some(at(1_800_014_400_000)), Some(at(1_800_000_900_000))),
      wire.text(),
    )
  // A decision deadline equal to recommend_by is written as valid_until,
  // and read back as written in either form.
  let assert Ok(_) =
    decoded(
      head_of_text
      <> ",\"recommend_by\":1800000900000,\"decide_by\":1800000900000}",
    )
}
