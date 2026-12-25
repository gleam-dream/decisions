//// A stored entry that lacks a member every writer writes is refused,
//// instead of read as an entry that says less than it did.

import decisions/entry
import decisions/model
import decisions/policy
import decisions/store
import decisions/vocabulary.{Approve, Subject, Trigger}
import decisions/wire
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None}
import gleam/string
import support/world

/// `event` as a store would hold it without `member`, which it wrote as
/// `written`.
fn read_without(
  event: entry.Event(String),
  member member: String,
  written written: String,
) -> Result(entry.Entry(String), String) {
  let assert Ok(stored) =
    entry.to_stored(entry.Entry(seq: 2, at: world.t0(), event:), wire.text())
  let text = ",\"" <> member <> "\":" <> written
  let assert [before, after] = string.split(stored.event, text)
  entry.from_stored(store.Stored(..stored, event: before <> after), wire.text())
}

pub fn a_failed_attempt_without_its_evidence_does_not_decode_test() {
  let assert Error(reason) =
    entry.AttemptFailed(
      point: "p",
      trigger: Trigger("t", "1"),
      subject: Subject("s", "1"),
      failure: model.failure(model.Declined("no")),
    )
    |> read_without(member: "evidence", written: "[]")
  assert string.contains(reason, "evidence")
}

pub fn a_verdict_without_the_sets_held_does_not_decode_test() {
  let assert Error(reason) =
    entry.Decided(
      by: "bia",
      verdict: Approve,
      seen: 1,
      holds: ["finance"],
      reasons: [],
      judged: [],
      surface: None,
    )
    |> read_without(member: "holds", written: "[\"finance\"]")
  assert string.contains(reason, "holds")
}

/// A form that holds one of its own kind, without that member. `decode.field`
/// runs the decoder of a missing field on the object around it, which here
/// would start the same decoder again, without end.
pub fn a_nested_form_without_its_inner_one_is_refused_test() -> Nil {
  let missing = fn(name) {
    [decode.DecodeError(expected: "Field", found: "Nothing", path: [name])]
  }

  assert json.parse(
      "{\"t\":\"cascaded\",\"abstained\":[{\"reads\":[],\"reason\":\"no rule\"}]}",
      wire.explanation_decoder(),
    )
    == Error(json.UnableToDecode(missing("answer")))
  assert json.parse("{\"t\":\"not\"}", policy.condition_decoder())
    == Error(json.UnableToDecode(missing("of")))
  assert json.parse(
      "{\"t\":\"several\",\"count\":2}",
      policy.eligible_decoder(),
    )
    == Error(json.UnableToDecode(missing("of")))
}

pub fn a_nested_form_with_a_wrong_inner_one_names_its_place_test() -> Nil {
  assert json.parse(
      "{\"t\":\"not\",\"of\":{\"t\":\"not\",\"of\":{\"t\":\"known\"}}}",
      policy.condition_decoder(),
    )
    == Error(
      json.UnableToDecode([
        decode.DecodeError(expected: "Field", found: "Nothing", path: [
          "of", "of", "fact",
        ]),
      ]),
    )
}
