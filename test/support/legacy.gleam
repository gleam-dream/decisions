//// Records as Hex decisions 0.5.0 wrote them, for the tests that check a
//// stored 0.5.0 record still decodes, folds and moves on.
////
//// `records` and `load` read the rows and heads 0.5.0 itself wrote, from
//// `fixtures/legacy_050/hex-written.json`, which
//// `fixtures/legacy_050/writer` produced by running 0.5.0's own verbs on
//// its in-memory store; `desk` and `proposal` are the desk and proposals
//// both versions build alike.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/entry
import decisions/memory.{type Memory, type Tx}
import decisions/model
import decisions/occurrence
import decisions/policy
import decisions/store.{type Head, type Stored, Head, Stored}
import decisions/vocabulary.{
  ApproveRejectOrCorrect, Manifest, Recommendation, RuleFired, Rules, Subject,
  Trigger,
}
import decisions/wire.{type Codec}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/time/timestamp.{type Timestamp}

/// One record 0.5.0 wrote: its key, the head beside it and its entries.
pub type Record {
  Record(id: String, head: Head, entries: List(Stored))
}

@external(erlang, "decisions_test_ffi", "read_file")
fn read_file(path: String) -> Result(String, Nil)

/// When the fixture's records were first written.
pub fn t0() -> Timestamp {
  wire.from_milliseconds(1_800_000_000_000)
}

/// Every record of the fixture.
pub fn records() -> List(Record) {
  let assert Ok(text) = read_file("fixtures/legacy_050/hex-written.json")
  let assert Ok(records) = decode(text)
  records
}

/// The record of the fixture under `id`.
pub fn record(id: String) -> Record {
  let assert Ok(found) = list.find(records(), fn(record) { record.id == id })
  found
}

fn decode(text: String) -> Result(List(Record), json.DecodeError) {
  let head = {
    use point <- decode.field("point", decode.string)
    use kind <- decode.field("subject_kind", decode.string)
    use id <- decode.field("subject_id", decode.string)
    use status <- decode.field("status", decode.string)
    use awaiting <- decode.field("awaiting", decode.list(decode.string))
    use due <- decode.field("due_ms", decode.optional(decode.int))
    use arrived <- decode.field("arrived_ms", decode.int)
    use approved <- decode.field("approved", decode.list(decode.string))
    use may_not <- decode.field("may_not_decide", decode.list(decode.string))
    use review <- decode.field("review_pending", decode.bool)
    let assert Ok(status) = store.parse_status(status)
    decode.success(Head(
      point:,
      subject: Subject(kind:, id:),
      status:,
      awaiting:,
      due: option.map(due, wire.from_milliseconds),
      arrived: wire.from_milliseconds(arrived),
      approved:,
      may_not_decide: may_not,
      review_pending: review,
      ended: None,
      attempts: 0,
      last_failure: None,
    ))
  }
  let stored = {
    use seq <- decode.field("seq", decode.int)
    use at <- decode.field("at_ms", decode.int)
    use kind <- decode.field("kind", decode.string)
    use event <- decode.field("event", decode.string)
    decode.success(Stored(seq:, at: wire.from_milliseconds(at), kind:, event:))
  }
  json.parse(
    text,
    decode.list({
      use id <- decode.field("id", decode.string)
      use head <- decode.field("head", head)
      use entries <- decode.field("entries", decode.list(stored))
      decode.success(Record(id:, head:, entries:))
    }),
  )
}

/// Write the fixture's rows into a memory store through the port, head
/// and entries exactly as 0.5.0 stored them, with the wake-up 0.5.0
/// scheduled at a pending record's own deadline.
pub fn load(memory: Memory) -> Nil {
  list.each(records(), fn(record) {
    let assert Ok(Nil) =
      memory.transaction(memory, fn(tx) {
        let port = memory.port()
        let assert Ok(Nil) =
          port.append(tx, record.id, record.head, record.entries)
        case record.head.status, record.head.due {
          store.Pending, Some(due) ->
            port.schedule(tx, record.head.point, record.id, [due])
          _, _ -> Ok(Nil)
        }
      })
    Nil
  })
}

/// The desk the fixture was written with: an ordinary text point that
/// asks finance and is superseded by `superseded`.
pub fn desk() -> Desk(String, Ordinary, Tx) {
  let point =
    decisions.point("replies", wire.text())
    |> decisions.allowing(ApproveRejectOrCorrect)
    |> decisions.superseded_by("superseded")
  let assert Ok(asking) =
    policy.new(
      version: 1,
      rules: [],
      otherwise: policy.AnyoneHolding("finance"),
    )
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(asking) },
    over: memory.port(),
  )
}

/// A proposal for `key` as the fixture's writer made one.
pub fn proposal(key: String) -> decisions.Proposal(String) {
  decisions.proposal(
    trigger: Trigger("mixed", key),
    about: Subject("person", key),
    context: Manifest(refs: [], renderer: "mixed-1"),
    recommending: Recommendation(
      output: "hello " <> key,
      by: Rules("mixed", "1"),
      explanation: RuleFired("mixed"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

// -- Entries shaped as 0.5.0 wrote them ---------------------------------------

/// 0.5.0's `expect` (`until: None`) or `expect_until` (`until: Some(at)`):
/// one deadline that both ends the expectation and bounds the decision.
pub fn expected(
  point: String,
  trigger: vocabulary.Trigger,
  subject: vocabulary.Subject,
  until: Option(Timestamp),
) -> entry.Event(o) {
  entry.Expected(
    point:,
    trigger:,
    subject:,
    recommend_by: until,
    decide_by: until,
  )
}

/// 0.5.0's `record_failure`: a failed attempt, on a key expected or not.
pub fn failed(
  point: String,
  trigger: vocabulary.Trigger,
  subject: vocabulary.Subject,
  failure: model.Failure,
) -> entry.Event(o) {
  entry.AttemptFailed(point:, trigger:, subject:, failure:)
}

/// Append the events after what the key holds, stamped with the store
/// clock, with the head and wake-ups 0.5.0 wrote for a record not begun.
/// 0.6.0 removed the verbs that wrote them; the entries are unchanged, so
/// `entry.to_stored` writes the same text. Crashes on anything else: it is
/// test set-up.
pub fn append(
  tx: tx,
  port: store.Port(tx),
  output: Codec(o),
  key: String,
  events: List(entry.Event(o)),
) -> Nil {
  let assert Ok(existing) = port.load(tx, key)
  let assert Ok(now) = port.now(tx)
  let assert Ok(prior) = list.try_map(existing, entry.from_stored(_, output))
  let first = list.length(prior) + 1
  let added =
    list.index_map(events, fn(event, index) {
      entry.Entry(seq: first + index, at: now, event:)
    })
  let assert Error(occurrence.NotYet(pending)) =
    occurrence.fold(key, list.append(prior, added))
  let assert Ok(stored) = list.try_map(added, entry.to_stored(_, output))
  let assert Ok(Nil) =
    port.append(tx, key, occurrence.pending_head(pending), stored)
  let assert Ok(Nil) =
    port.schedule(
      tx,
      pending.point,
      key,
      occurrence.pending_wake_times(pending),
    )
  Nil
}

/// An expectation for `key` as the fixture's writer would make one.
pub fn expectation(
  key: String,
  by: decisions.Deadline,
) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("mixed", key),
    about: Subject("person", key),
    recommend_by: by,
  )
}
