//// A stored entry that lacks a member every writer writes is refused,
//// instead of read as an entry that says less than it did.

import decisions/entry
import decisions/item_policy
import decisions/model
import decisions/policy
import decisions/store
import decisions/vocabulary.{Approve, Subject, Trigger}
import decisions/wire
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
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

/// The first answer of a bundle policy, with what the item policy said.
fn pre_judged_with(standing: Option(String)) -> entry.Event(String) {
  entry.PolicyApplied(
    version: 1,
    outcome: policy.Proceed(policy.Never, None),
    sampled: False,
    later: [],
    prejudged: Some(entry.Prejudged(
      version: 7,
      items: [
        #("reply", item_policy.PreApprove),
        #("refund", item_policy.HandTo(point: "refund-review")),
      ],
      standing:,
    )),
    deny_asks: None,
  )
}

/// The pre-judgment is three members of the stored answer, read back as one
/// value, with the list as it would be released or without it.
pub fn a_pre_judgment_is_read_as_it_was_written_test() {
  use standing <- list.each([Some("thanks"), None])
  let written =
    entry.Entry(seq: 2, at: world.t0(), event: pre_judged_with(standing))
  let assert Ok(stored) = entry.to_stored(written, wire.text())
  assert string.contains(stored.event, ",\"item_version\":7,\"items\":[{")
  assert string.contains(stored.event, "\"standing\":\"thanks\"")
    == option.is_some(standing)
  assert entry.from_stored(stored, wire.text()) == Ok(written)
}

/// The items and the list as it would be released say nothing without the
/// item policy that judged them.
pub fn a_pre_judgment_without_its_version_does_not_decode_test() {
  use standing <- list.each([Some("thanks"), None])
  let assert Error(reason) =
    pre_judged_with(standing)
    |> read_without(member: "item_version", written: "7")
  assert string.contains(reason, "item_version")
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
