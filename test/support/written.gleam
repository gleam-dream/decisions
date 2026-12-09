//// Records written through the storage port as a desk would write them,
//// for the tests of how a record is read before any verb writes its
//// shape: the entries are stamped with the store clock and appended after
//// what the key holds, with the head the fold gives.

import decisions/entry.{type Event}
import decisions/memory.{type Memory}
import decisions/model
import decisions/occurrence
import decisions/vocabulary.{
  Manifest, Recommendation, RuleFired, Rules, Subject, Trigger,
}
import decisions/wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/time/timestamp.{type Timestamp}
import support/proposing

/// The point `support/replies.desk` declares.
pub const point = "replies"

/// Append `events` to the record under `key`, with the head and the
/// wake-ups its fold gives. Crashes on anything else: it is test set-up.
pub fn write(memory: Memory, key: String, events: List(Event(String))) -> Nil {
  let assert Ok(Nil) =
    memory.transaction(memory, fn(tx) {
      let port = memory.port()
      let assert Ok(existing) = port.load(tx, proposing.key_of(key))
      let assert Ok(now) = port.now(tx)
      let assert Ok(prior) =
        list.try_map(existing, entry.from_stored(_, wire.text()))
      let first = list.length(prior) + 1
      let added =
        list.index_map(events, fn(event, index) {
          entry.Entry(seq: first + index, at: now, event:)
        })
      let assert Ok(stored) =
        list.try_map(added, entry.to_stored(_, wire.text()))
      let #(head, wakes) = case
        occurrence.fold(proposing.key_of(key), list.append(prior, added))
      {
        Ok(known) -> #(occurrence.head(known), occurrence.wake_times(known))
        Error(occurrence.NotYet(pending)) -> #(
          occurrence.pending_head(pending),
          occurrence.pending_wake_times(pending),
        )
        Error(_) -> panic as "the events do not fold"
      }
      let assert Ok(Nil) = port.append(tx, proposing.key_of(key), head, stored)
      port.schedule(tx, point, proposing.key_of(key), wakes)
    })
  Nil
}

/// An expectation for `key` whose two deadlines coincide.
pub fn expected(key: String, by: Timestamp) -> Event(String) {
  entry.Expected(
    point:,
    trigger: Trigger("replies", key),
    subject: Subject("person", key),
    recommend_by: by,
    decide_by: Some(by),
    tries: proposing.tries(20),
  )
}

/// An expectation for `key` whose two deadlines coincide, with `tries`.
pub fn expected_with(key: String, by: Timestamp, tries: Int) -> Event(String) {
  entry.Expected(
    point:,
    trigger: Trigger("replies", key),
    subject: Subject("person", key),
    recommend_by: by,
    decide_by: Some(by),
    tries: proposing.tries(tries),
  )
}

/// A failed attempt for `key`.
pub fn failed(key: String, failure: model.Failure) -> Event(String) {
  entry.AttemptFailed(
    point:,
    trigger: Trigger("replies", key),
    subject: Subject("person", key),
    failure:,
  )
}

/// A recommendation for `key`, as `support/replies.proposal` proposes it,
/// decided by `deadline`.
pub fn recommended(key: String, deadline: Option(Timestamp)) -> Event(String) {
  entry.Recommended(
    point:,
    parent: None,
    requester: None,
    context: Manifest(refs: [], renderer: "replies-1"),
    recommendation: Recommendation(
      output: "hello " <> key,
      by: Rules("replies", "1"),
      explanation: RuleFired("replies"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
    valid_until: deadline,
  )
}
