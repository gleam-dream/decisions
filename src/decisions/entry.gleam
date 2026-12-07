//// The record of an occurrence: append-only entries. Everything that
//// happened to it, and every input that informed it, is an entry. Nothing
//// is updated in place, so "what was known at time T" is the entries up to
//// T, and `decisions/occurrence.fold` turns entries into where the
//// occurrence stands.
////
//// A record may begin, before its recommendation, with expectations
//// (`Expected`: a trigger was received and work is in flight) and failed
//// attempts (`AttemptFailed`), in any order, and with the `Expired` entry
//// that ended it before it began: a newer event superseded it, or its own
//// deadline passed. After an expiry by deadline a `Recommended` entry may
//// still follow, and the occurrence starts expired. Otherwise a record
//// begins with `Recommended`.
////
//// `to_stored` and `from_stored` are the only translation between an entry
//// and the text a store keeps, so an adapter never parses an entry.
////
//// `Event` may gain variants in a minor release. Code that matches it
//// should keep a `_` branch, or use the queries of `decisions/occurrence`.
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/ending.{type ExpiryCause}
import decisions/internal/exact
import decisions/item_policy.{type Answer}
import decisions/model.{type Failure, Failure}
import decisions/policy.{type Eligible, type Outcome, type Step}
import decisions/store.{type Stored, Stored}
import decisions/vocabulary.{
  type Assessment, type Effect, type Facts, type Item, type Manifest,
  type Parent, type Reason, type Recommendation, type Ref, type Subject,
  type Surface, type Trigger, type Verdict,
}
import decisions/wire.{type Codec}
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import json/blueprint/value.{type Value}

/// One entry: its place in the record, when it was appended, and what
/// happened.
pub type Entry(output) {
  Entry(seq: Int, at: Timestamp, event: Event(output))
}

/// What happened.
pub type Event(output) {
  /// A recommender failed under this key before any recommendation
  /// existed. Appended by `decisions.settle` (`Failed` or `GaveUp`, from
  /// a fresh try), and written so by 0.5.0's `record_failure`.
  AttemptFailed(
    point: String,
    trigger: Trigger,
    subject: Subject,
    /// Why the recommender failed, with the evidence stored about the
    /// attempt, such as the exchange that did not decode, and the reads
    /// the model received before it failed, in the order received. The
    /// reads are empty on a record written before decisions 0.4.
    failure: Failure,
  )
  /// A recommendation is expected under this key, about this subject: the
  /// trigger was received and the model is at work. Appended by
  /// `decisions.expect`, in the transaction that received the trigger, so
  /// that `happened` can supersede the work in flight before it is
  /// recommended. A later expectation may only bring a deadline earlier.
  ///
  /// It carries two deadlines (ADR 0093). `recommend_by` is the instant by
  /// which a recommendation must exist: the record lapses at it.
  /// `decide_by` bounds the decision of the occurrence that follows, with
  /// the point's validity and the proposal's deadline; `None` when the
  /// expectation does not bound it. An entry whose two deadlines coincide
  /// is stored as 0.5.0 stored its one deadline, `valid_until`, which
  /// means both; one with neither is stored with neither, as 0.5.0's
  /// `expect` without a deadline wrote it.
  Expected(
    point: String,
    trigger: Trigger,
    subject: Subject,
    recommend_by: Option(Timestamp),
    decide_by: Option(Timestamp),
  )
  /// The recommendation the occurrence began with.
  Recommended(
    /// The decision point this is an occurrence of.
    point: String,
    trigger: Trigger,
    parent: Option(Parent),
    subject: Subject,
    /// Who asked, when a person did.
    requester: Option(String),
    context: Manifest,
    recommendation: Recommendation(output),
    valid_until: Option(Timestamp),
  )
  /// A consulted decision point's final output, as facts.
  Informed(from: String, facts: Facts)
  /// What the policy said, and what it will say as the occurrence waits.
  /// Appended again each time waiting changes the answer.
  ///
  /// On a bundle point whose desk reads an item policy, the first answer
  /// also keeps each item's pre-judgment (`items`, by item name) and the
  /// item policy's version (`item_version`), and `standing` is the list as
  /// it would be released: the recommended list without the items the item
  /// policy pre-denied. Every other answer has none of them.
  PolicyApplied(
    version: Int,
    outcome: Outcome,
    sampled: Bool,
    later: List(Step),
    items: List(#(String, Answer)),
    item_version: Option(Int),
    standing: Option(output),
    /// On a bundle, a deny that can refuse nobody's act, because it
    /// answered a delegate's return, sends the bundle to this eligibility
    /// (the policy's default) instead of rejecting it (ADR 0078). `None`
    /// for every other answer.
    deny_asks: Option(Eligible),
  )
  /// The card was shown to a validator. `drifted` holds the newer revision
  /// of each input, in the context or among the model's reads, that changed
  /// since the model read it.
  Opened(by: String, drifted: List(Ref))
  /// The validator opened more than the card showed; `result` is the
  /// captured evidence of what that read returned.
  Expanded(by: String, read: String, result: Ref)
  /// What the validator brought from outside the card.
  Noted(by: String, note: String)
  /// A verdict the occurrence waited for. `seen` is the entry that showed
  /// the card the verdict was given on; `holds` the decision sets the
  /// validator held then, which decide which alternative of an `Either`
  /// their approval counts toward. `reasons` holds the item reasons the
  /// validator supplied on a bundle (`decisions.decide_bundle` or
  /// `decisions.reject_bundle`), by item: one for every item a
  /// correction changed, which `decide_bundle` requires, and any others
  /// they gave, for unchanged items or, on a rejection, for items of the
  /// list shown. It is empty for every other verdict.
  ///
  /// `judged` holds the items of a bundle the validator judged explicitly
  /// (`decisions.decide_bundle`): kept, changed, added or moved items are
  /// kept, removed ones are not. An item they leave out stands as the item
  /// policy pre-judged it. It is empty for every other verdict.
  ///
  /// `surface` is what the application said the verdict came through
  /// (`decisions.through`), never read by the library; `None` when it said
  /// nothing, as on every record written before surfaces existed.
  Decided(
    by: String,
    verdict: Verdict(output),
    seen: Int,
    holds: List(String),
    reasons: List(#(Item, Reason)),
    judged: List(JudgedItem),
    surface: Option(Surface),
  )
  /// A verdict whose release the guard or the gated tool refused, so the
  /// verdict's transaction rolled back. Appended afterwards by
  /// `decisions.record_refusal`, in a transaction of its own. It changes
  /// no status.
  VerdictRefused(
    by: String,
    verdict: Verdict(output),
    seen: Int,
    reason: String,
    /// The policy version whose deny refused the verdict
    /// (`decisions.PolicyDenies`); `None` for a refusal at release.
    denied_by: Option(Int),
    /// The refused verdict's surface, as on `Decided`.
    surface: Option(Surface),
  )
  /// A verdict after the fact, on a sampled and released occurrence.
  /// `reasons`, as on `Decided`, holds the item reasons the reviewer
  /// supplied (`decisions.review_bundle` or `decisions.reject_reviewed_bundle`): one for every item a correction
  /// changed, and any others they gave for unchanged items; empty
  /// otherwise. `surface` is as on `Decided`.
  Reviewed(
    by: String,
    verdict: Verdict(output),
    reasons: List(#(Item, Reason)),
    surface: Option(Surface),
  )
  /// The accepted output waits until `until` before release, and its
  /// decider may withdraw it meanwhile.
  Held(until: Timestamp)
  Withdrawn(by: String)
  /// The final output reached the gated tool named `tool`. `relied` is the
  /// evidence the tool's guard read to allow it.
  Released(key: String, tool: String, relied: List(Ref))
  /// What became of the release outside the database.
  Effected(effect: Effect)
  /// The guard or the gated tool refused a release that nobody was waiting
  /// on, so the occurrence ended.
  Refused(reason: String)
  Expired(cause: ExpiryCause)
  Assessed(assessment: Assessment(output))
  /// An operator's act on a bundle that hands at least one item to a
  /// delegate point (`decisions.decide_bundle` with `bundle.hand_over`):
  /// the showing it was given on, the sets they held, the reasons and the
  /// items judged, as on `Decided`, where each handed-over item went
  /// (`to`, item name to point), and the list as it stands after their
  /// judgments, the handed-over items as they were. It is not a verdict.
  /// `surface` is what the act came through, as on `Decided`.
  HandedOver(
    by: String,
    seen: Int,
    holds: List(String),
    reasons: List(#(Item, Reason)),
    judged: List(JudgedItem),
    to: List(#(String, String)),
    standing: output,
    surface: Option(Surface),
  )
  /// A delegate point's result for one handed-over item
  /// (`decisions.returned`): the point, the item, who judged it there when
  /// a person did, the result, and the list as it then stands. It carries
  /// no surface: the person's act is the delegate's own `Decided` entry on
  /// the delegate occurrence, which has it, and a second copy here could
  /// only repeat it or disagree with it.
  Returned(
    from: String,
    item: Item,
    by: Option(String),
    result: DelegateResult,
    standing: output,
  )
}

/// How a handed-over item came back from its delegate point.
pub type DelegateResult {
  /// Approved as handed over: the item is kept.
  DelegateApproved
  /// Corrected, for `reason`: the item now holds the corrected command.
  DelegateCorrected(reason: Reason)
  /// Rejected, for `reason`: the item is out of the list.
  DelegateRejected(reason: Reason)
  /// The delegate occurrence settled without a verdict (`cause` names
  /// how: an expiry, a withdrawal or a refusal), so the item needs a
  /// person on the bundle again.
  DelegateUnjudged(cause: String)
}

/// One item a person judged explicitly on a bundle, by name: `kept` when
/// it is in the list they left standing.
pub type JudgedItem {
  JudgedItem(item: String, how: Judged)
}

/// What a person did with one item of a bundle they judged explicitly.
pub type Judged {
  /// It is in the list they left as the card showed it; or they added it,
  /// or put back an item the item policy had pre-denied.
  Kept
  /// It is in the list they left, with another command than the card
  /// showed.
  Changed
  /// It is not in the list they left.
  Removed
}

/// Whether the item is in the list the person left.
pub fn is_kept(how: Judged) -> Bool {
  case how {
    Kept | Changed -> True
    Removed -> False
  }
}

/// The stable name of an entry's kind, as a store keeps it.
pub fn kind(event: Event(output)) -> String {
  case event {
    AttemptFailed(..) -> "attempt_failed"
    Expected(..) -> "expected"
    Recommended(..) -> "recommended"
    Informed(..) -> "informed"
    PolicyApplied(..) -> "policy_applied"
    Opened(..) -> "opened"
    Expanded(..) -> "expanded"
    Noted(..) -> "noted"
    Decided(..) -> "decided"
    VerdictRefused(..) -> "verdict_refused"
    Reviewed(..) -> "reviewed"
    Held(..) -> "held"
    Withdrawn(..) -> "withdrawn"
    Released(..) -> "released"
    Effected(..) -> "effected"
    Refused(..) -> "refused"
    Expired(..) -> "expired"
    Assessed(..) -> "assessed"
    HandedOver(..) -> "handed_over"
    Returned(..) -> "returned"
  }
}

/// Every kind name, in the order of `Event`.
pub const kinds = [
  "attempt_failed", "expected", "recommended", "informed", "policy_applied",
  "opened", "expanded", "noted", "decided", "verdict_refused", "reviewed",
  "held", "withdrawn", "released", "effected", "refused", "expired", "assessed",
  "handed_over", "returned",
]

/// The entry as a store keeps it. An error means the point's codec cannot
/// encode an output the entry carries.
pub fn to_stored(entry: Entry(o), output: Codec(o)) -> Result(Stored, String) {
  use form <- result.map(event_to_json(entry.event, output))
  let event = case form {
    Plain(event) -> json.to_string(event)
    Exact(event) -> value.to_string(event)
  }
  Stored(seq: entry.seq, at: entry.at, kind: kind(entry.event), event:)
}

/// The stored form of an event: `gleam/json` for an event that holds no
/// output, and an exact `Value` for one that does, so the point's codec
/// keeps every number of the output as it wrote it.
type Form {
  Plain(Json)
  Exact(Value)
}

/// An exact object: the `gleam/json` members before and after, made exact,
/// around the member that holds an output.
fn exact_object(
  before: List(#(String, Json)),
  holding: #(String, Value),
  after: List(#(String, Json)),
) -> Form {
  let made_exact = fn(members: List(#(String, Json))) {
    list.map(members, fn(member) { #(member.0, exact.from_json(member.1)) })
  }
  Exact(
    value.Object(
      list.flatten([made_exact(before), [holding], made_exact(after)]),
    ),
  )
}

/// The entry back from the store. An error means the text does not decode
/// with this point's codec: the record belongs to another point, or the
/// codec changed in a way the stored text does not survive.
pub fn from_stored(
  stored: Stored,
  output: Codec(o),
) -> Result(Entry(o), String) {
  // An event that holds an output is read in two parts: the member that
  // holds it exactly, from a `Value`, and its other members with their
  // `gleam/json` decoders, which would read the output's numbers as floats.
  let split = fn(name: String, read: fn(Value) -> Result(a, String)) {
    use raw <- result.try(
      value.parse(stored.event, value.unlimited())
      |> result.replace_error("the entry does not parse"),
    )
    use members <- result.try(exact.members(raw))
    use part <- result.map(exact.output_member(members, name, read))
    let others = list.filter(members, fn(member) { member.0 != name })
    #(part, value.to_string(value.Object(others)))
  }
  let rest = fn(text: String, decoder: Decoder(Event(o))) {
    json.parse(text, decoder)
    |> result.replace_error("the entry does not decode")
  }
  let with_verdict = fn(decoder: fn(Verdict(o)) -> Decoder(Event(o))) {
    use #(verdict, others) <- result.try(
      split("verdict", wire.decode_verdict(_, output)),
    )
    rest(others, decoder(verdict))
  }
  case stored.kind {
    "recommended" -> {
      use #(recommendation, others) <- result.try(
        split("recommendation", wire.decode_stored_recommendation(_, output)),
      )
      rest(others, recommended_decoder(recommendation))
    }
    "decided" -> with_verdict(decided_decoder)
    // The list as it would be released is kept exactly, and only on the
    // first answer of a bundle with an item policy.
    "policy_applied" ->
      case
        value.parse(stored.event, value.unlimited())
        |> result.replace_error(Nil)
        |> result.try(fn(raw) {
          exact.members(raw) |> result.replace_error(Nil)
        })
        |> result.try(list.key_find(_, "standing"))
      {
        Ok(_) -> {
          use #(standing, others) <- result.try(
            split("standing", wire.decode(output, _)),
          )
          rest(others, policy_applied_decoder(Some(standing)))
        }
        _ -> rest(stored.event, policy_applied_decoder(None))
      }
    "handed_over" -> {
      use #(standing, others) <- result.try(
        split("standing", wire.decode(output, _)),
      )
      rest(others, handed_over_decoder(standing))
    }
    "returned" -> {
      use #(standing, others) <- result.try(
        split("standing", wire.decode(output, _)),
      )
      rest(others, returned_decoder(standing))
    }
    "verdict_refused" -> with_verdict(verdict_refused_decoder)
    "reviewed" -> with_verdict(reviewed_decoder)
    "assessed" ->
      split("assessment", wire.decode_assessment(_, output))
      |> result.map(fn(split) { Assessed(assessment: split.0) })
    kind -> rest(stored.event, event_decoder(kind))
  }
  |> result.map(Entry(seq: stored.seq, at: stored.at, event: _))
  |> result.replace_error(
    "entry "
    <> stored.kind
    <> " at "
    <> int_text(stored.seq)
    <> " does not decode with this point's codec",
  )
}

fn int_text(value: Int) -> String {
  json.to_string(json.int(value))
}

/// The first millisecond of the year 10000: a deadline in a member of its
/// own is before it, both when written and when read.
const deadline_bound = 253_402_300_800_000

/// A deadline of an `expected` entry written by 0.6.0: whole milliseconds
/// before the end of the year 9999, the latest instant a store holds.
fn deadline_decoder() -> Decoder(Timestamp) {
  use ms <- decode.then(decode.int)
  case ms < deadline_bound {
    True -> decode.success(wire.from_milliseconds(ms))
    False ->
      decode.failure(wire.from_milliseconds(0), "an instant before 10000-01-01")
  }
}

/// The deadlines of an `expected` entry as stored: `valid_until` alone
/// when the two coincide, exactly as 0.5.0 stored its one deadline;
/// otherwise `recommend_by` and `decide_by`, each only when there is one.
/// What no version reads back is refused: a decision deadline without
/// `recommend_by` or earlier than it, and either member past the year
/// 9999.
fn expected_deadlines(
  recommend_by: Option(Timestamp),
  decide_by: Option(Timestamp),
) -> Result(List(#(String, Json)), String) {
  case recommend_by, decide_by {
    Some(by), Some(decide) if by == decide ->
      Ok([#("valid_until", wire.time(by))])
    None, None -> Ok([])
    Some(by), None -> {
      use by <- result.map(split_deadline("recommend_by", by))
      [by]
    }
    Some(by), Some(decide) ->
      case timestamp.compare(decide, by) {
        order.Lt -> Error("an expected entry decided before its recommend_by")
        _ -> {
          use by <- result.try(split_deadline("recommend_by", by))
          use decide <- result.map(split_deadline("decide_by", decide))
          [by, decide]
        }
      }
    None, Some(_) -> Error("an expected entry decided by with no recommend_by")
  }
}

/// A deadline in a member of its own, refused where `deadline_decoder`
/// would refuse it.
fn split_deadline(
  member: String,
  at: Timestamp,
) -> Result(#(String, Json), String) {
  case wire.milliseconds(at) < deadline_bound {
    True -> Ok(#(member, wire.time(at)))
    False -> Error("an expected entry with " <> member <> " past the year 9999")
  }
}

fn event_to_json(event: Event(o), output: Codec(o)) -> Result(Form, String) {
  case event {
    AttemptFailed(point:, trigger:, subject:, failure:) ->
      Ok(
        Plain(
          json.object([
            #("point", json.string(point)),
            #("trigger", wire.trigger(trigger)),
            #("subject", wire.subject(subject)),
            #("failure", model.cause_to_json(failure.cause)),
            #("evidence", json.array(failure.evidence, wire.ref)),
            #("reads", wire.reads(failure.reads)),
          ]),
        ),
      )
    Expected(point:, trigger:, subject:, recommend_by:, decide_by:) -> {
      use deadlines <- result.map(expected_deadlines(recommend_by, decide_by))
      Plain(
        json.object(list.append(
          [
            #("point", json.string(point)),
            #("trigger", wire.trigger(trigger)),
            #("subject", wire.subject(subject)),
          ],
          deadlines,
        )),
      )
    }
    Recommended(
      point:,
      trigger:,
      parent:,
      subject:,
      requester:,
      context:,
      recommendation:,
      valid_until:,
    ) -> {
      use recommendation <- result.map(wire.recommendation(
        recommendation,
        output,
      ))
      exact_object(
        [
          #("point", json.string(point)),
          #("trigger", wire.trigger(trigger)),
          #("parent", wire.optional(parent, wire.parent)),
          #("subject", wire.subject(subject)),
          #("requester", wire.optional(requester, json.string)),
          #("context", wire.manifest(context)),
        ],
        #("recommendation", recommendation),
        [#("valid_until", wire.optional(valid_until, wire.time))],
      )
    }
    Informed(from:, facts:) ->
      Ok(
        Plain(
          json.object([
            #("from", json.string(from)),
            #("facts", wire.facts(facts)),
          ]),
        ),
      )
    PolicyApplied(
      version:,
      outcome:,
      sampled:,
      later:,
      items:,
      item_version:,
      standing:,
      deny_asks:,
    ) -> {
      let members =
        list.flatten([
          case deny_asks {
            Some(eligible) -> [
              #("deny_asks", policy.eligible_to_json(eligible)),
            ]
            None -> []
          },
          [
            #("version", json.int(version)),
            #("outcome", policy.outcome_to_json(outcome)),
            #("sampled", json.bool(sampled)),
            #("later", json.array(later, policy.step_to_json)),
          ],
          // Written only on the first answer of a bundle with an item
          // policy, so every other answer is stored as before.
          case item_version {
            Some(item_version) -> [
              #("item_version", json.int(item_version)),
              #(
                "items",
                json.array(items, fn(pair) {
                  json.object([
                    #("item", json.string(pair.0)),
                    #("answer", item_policy.answer_to_json(pair.1)),
                  ])
                }),
              ),
            ]
            None -> []
          },
        ])
      case standing {
        None -> Ok(Plain(json.object(members)))
        Some(standing) -> {
          use standing <- result.map(wire.encode(output, standing))
          exact_object(members, #("standing", standing), [])
        }
      }
    }
    Opened(by:, drifted:) ->
      Ok(
        Plain(
          json.object([
            #("by", json.string(by)),
            #("drifted", json.array(drifted, wire.ref)),
          ]),
        ),
      )
    Expanded(by:, read:, result:) ->
      Ok(
        Plain(
          json.object([
            #("by", json.string(by)),
            #("read", json.string(read)),
            #("result", wire.ref(result)),
          ]),
        ),
      )
    Noted(by:, note:) ->
      Ok(
        Plain(
          json.object([#("by", json.string(by)), #("note", json.string(note))]),
        ),
      )
    Decided(by:, verdict:, seen:, holds:, reasons:, judged:, surface:) -> {
      use verdict <- result.map(wire.verdict(verdict, output))
      exact_object(
        [#("by", json.string(by))],
        #("verdict", verdict),
        list.flatten([
          [
            #("seen", json.int(seen)),
            #("holds", json.array(holds, json.string)),
          ],
          item_reasons(reasons),
          case judged {
            [] -> []
            _ -> [#("judged", json.array(judged, judged_item))]
          },
          surface_member(surface),
        ]),
      )
    }
    VerdictRefused(by:, verdict:, seen:, reason:, denied_by:, surface:) -> {
      use verdict <- result.map(wire.verdict(verdict, output))
      exact_object(
        [#("by", json.string(by))],
        #("verdict", verdict),
        list.flatten([
          [#("seen", json.int(seen)), #("reason", json.string(reason))],
          case denied_by {
            Some(version) -> [#("denied_by", json.int(version))]
            None -> []
          },
          surface_member(surface),
        ]),
      )
    }
    Reviewed(by:, verdict:, reasons:, surface:) -> {
      use verdict <- result.map(wire.verdict(verdict, output))
      exact_object(
        [#("by", json.string(by))],
        #("verdict", verdict),
        list.append(item_reasons(reasons), surface_member(surface)),
      )
    }
    HandedOver(by:, seen:, holds:, reasons:, judged:, to:, standing:, surface:) -> {
      use standing <- result.map(wire.encode(output, standing))
      exact_object(
        [
          #("by", json.string(by)),
          #("seen", json.int(seen)),
          #("holds", json.array(holds, json.string)),
        ],
        #("standing", standing),
        list.flatten([
          item_reasons(reasons),
          [
            #("judged", json.array(judged, judged_item)),
            #(
              "to",
              json.array(to, fn(pair) {
                json.object([
                  #("item", json.string(pair.0)),
                  #("point", json.string(pair.1)),
                ])
              }),
            ),
          ],
          surface_member(surface),
        ]),
      )
    }
    Returned(from:, item:, by:, result:, standing:) -> {
      use standing <- result.map(wire.encode(output, standing))
      exact_object(
        [
          #("from", json.string(from)),
          #("item", json.string(vocabulary.item_name(item))),
          #("by", json.nullable(by, json.string)),
          #("result", delegate_result(result)),
        ],
        #("standing", standing),
        [],
      )
    }
    Held(until:) -> Ok(Plain(json.object([#("until", wire.time(until))])))
    Withdrawn(by:) -> Ok(Plain(json.object([#("by", json.string(by))])))
    Released(key:, tool:, relied:) ->
      Ok(
        Plain(
          json.object([
            #("key", json.string(key)),
            #("tool", json.string(tool)),
            #("relied", json.array(relied, wire.ref)),
          ]),
        ),
      )
    Effected(effect:) ->
      Ok(Plain(json.object([#("effect", wire.effect(effect))])))
    Refused(reason:) ->
      Ok(Plain(json.object([#("reason", json.string(reason))])))
    Expired(cause:) ->
      Ok(Plain(json.object([#("cause", ending.cause_to_json(cause))])))
    Assessed(assessment:) -> {
      use assessment <- result.map(wire.assessment(assessment, output))
      exact_object([], #("assessment", assessment), [])
    }
  }
}

fn event_decoder(kind: String) -> Decoder(Event(o)) {
  case kind {
    "attempt_failed" -> {
      use point <- decode.field("point", decode.string)
      use trigger <- decode.field("trigger", wire.trigger_decoder())
      use subject <- decode.field("subject", wire.subject_decoder())
      use cause <- decode.field("failure", model.cause_decoder())
      use evidence <- decode.optional_field(
        "evidence",
        [],
        decode.list(wire.ref_decoder()),
      )
      // A record written before decisions 0.4 has no reads.
      use reads <- decode.optional_field(
        "reads",
        vocabulary.no_reads,
        wire.stored_reads_decoder(),
      )
      decode.success(AttemptFailed(
        point:,
        trigger:,
        subject:,
        failure: Failure(cause:, evidence:, reads:),
      ))
    }
    "expected" -> {
      use point <- decode.field("point", decode.string)
      use trigger <- decode.field("trigger", wire.trigger_decoder())
      use subject <- decode.field("subject", wire.subject_decoder())
      // Present with an instant or absent, as every release wrote it: none
      // wrote a null here.
      use valid_until <- decode.optional_field(
        "valid_until",
        None,
        decode.map(wire.time_decoder(), Some),
      )
      // The two members 0.6.0 writes are strict: present with an instant
      // a store can hold, or absent; never null.
      use recommend_by <- decode.optional_field(
        "recommend_by",
        None,
        decode.map(deadline_decoder(), Some),
      )
      use decide_by <- decode.optional_field(
        "decide_by",
        None,
        decode.map(deadline_decoder(), Some),
      )
      let expected = fn(recommend_by, decide_by) {
        Expected(point:, trigger:, subject:, recommend_by:, decide_by:)
      }
      case valid_until, recommend_by, decide_by {
        // As 0.5.0 stored it: one deadline that means both, or none.
        _, None, None -> decode.success(expected(valid_until, valid_until))
        None, Some(_), None -> decode.success(expected(recommend_by, None))
        None, Some(by), Some(decide) ->
          case timestamp.compare(decide, by) {
            order.Lt ->
              decode.failure(
                expected(None, None),
                "a decide_by no earlier than recommend_by",
              )
            _ -> decode.success(expected(recommend_by, decide_by))
          }
        None, None, Some(_) ->
          decode.failure(
            expected(None, None),
            "a recommend_by beside decide_by",
          )
        Some(_), _, _ ->
          decode.failure(
            expected(None, None),
            "valid_until, or recommend_by and decide_by, not both",
          )
      }
    }
    "informed" -> {
      use from <- decode.field("from", decode.string)
      use facts <- decode.field("facts", wire.facts_decoder())
      decode.success(Informed(from:, facts:))
    }
    "policy_applied" -> policy_applied_decoder(None)
    "opened" -> {
      use by <- decode.field("by", decode.string)
      use drifted <- decode.field("drifted", decode.list(wire.ref_decoder()))
      decode.success(Opened(by:, drifted:))
    }
    "expanded" -> {
      use by <- decode.field("by", decode.string)
      use read <- decode.field("read", decode.string)
      use result <- decode.field("result", wire.ref_decoder())
      decode.success(Expanded(by:, read:, result:))
    }
    "noted" -> {
      use by <- decode.field("by", decode.string)
      use note <- decode.field("note", decode.string)
      decode.success(Noted(by:, note:))
    }
    "held" -> {
      use until <- decode.field("until", wire.time_decoder())
      decode.success(Held(until:))
    }
    "withdrawn" -> {
      use by <- decode.field("by", decode.string)
      decode.success(Withdrawn(by:))
    }
    "released" -> {
      use key <- decode.field("key", decode.string)
      use tool <- decode.field("tool", decode.string)
      use relied <- decode.field("relied", decode.list(wire.ref_decoder()))
      decode.success(Released(key:, tool:, relied:))
    }
    "effected" -> {
      use effect <- decode.field("effect", wire.effect_decoder())
      decode.success(Effected(effect:))
    }
    "refused" -> {
      use reason <- decode.field("reason", decode.string)
      decode.success(Refused(reason:))
    }
    "expired" -> {
      use cause <- decode.field("cause", ending.cause_decoder())
      decode.success(Expired(cause:))
    }
    _ -> decode.failure(Refused(""), "a known entry kind")
  }
}

/// The members of a `recommended` entry other than its recommendation,
/// which is read exactly.
fn recommended_decoder(recommendation: Recommendation(o)) -> Decoder(Event(o)) {
  use point <- decode.field("point", decode.string)
  use trigger <- decode.field("trigger", wire.trigger_decoder())
  use parent <- decode.field("parent", decode.optional(wire.parent_decoder()))
  use subject <- decode.field("subject", wire.subject_decoder())
  use requester <- decode.field("requester", decode.optional(decode.string))
  use context <- decode.field("context", wire.manifest_decoder())
  use valid_until <- decode.field(
    "valid_until",
    decode.optional(wire.time_decoder()),
  )
  // A record written by 0.3 may hold a `bundle` member; it is not read.
  decode.success(Recommended(
    point:,
    trigger:,
    parent:,
    subject:,
    requester:,
    context:,
    recommendation:,
    valid_until:,
  ))
}

fn policy_applied_decoder(standing: Option(o)) -> Decoder(Event(o)) {
  use version <- decode.field("version", decode.int)
  use outcome <- decode.field("outcome", policy.outcome_decoder())
  use sampled <- decode.field("sampled", decode.bool)
  use later <- decode.field("later", decode.list(policy.step_decoder()))
  use deny_asks <- decode.optional_field(
    "deny_asks",
    None,
    decode.optional(policy.eligible_decoder()),
  )
  use item_version <- decode.optional_field(
    "item_version",
    None,
    decode.optional(decode.int),
  )
  use items <- decode.optional_field(
    "items",
    [],
    decode.list({
      use item <- decode.field("item", decode.string)
      use answer <- decode.field("answer", item_policy.answer_decoder())
      decode.success(#(item, answer))
    }),
  )
  decode.success(PolicyApplied(
    version:,
    outcome:,
    sampled:,
    later:,
    items:,
    item_version:,
    standing:,
    deny_asks:,
  ))
}

fn decided_decoder(verdict: Verdict(o)) -> Decoder(Event(o)) {
  use by <- decode.field("by", decode.string)
  use seen <- decode.field("seen", decode.int)
  use holds <- decode.optional_field("holds", [], decode.list(decode.string))
  use reasons <- decode.optional_field(
    "reasons",
    [],
    decode.list(item_reason_decoder()),
  )
  use judged <- decode.optional_field(
    "judged",
    [],
    decode.list(judged_item_decoder()),
  )
  use surface <- surface_decoder
  decode.success(Decided(
    by:,
    verdict:,
    seen:,
    holds:,
    reasons:,
    judged:,
    surface:,
  ))
}

fn judged_item(one: JudgedItem) -> Json {
  json.object([
    #("item", json.string(one.item)),
    #(
      "judged",
      json.string(case one.how {
        Kept -> "kept"
        Changed -> "changed"
        Removed -> "removed"
      }),
    ),
  ])
}

fn judged_item_decoder() -> Decoder(JudgedItem) {
  use item <- decode.field("item", decode.string)
  use how <- decode.field("judged", {
    use name <- decode.then(decode.string)
    case name {
      "kept" -> decode.success(Kept)
      "changed" -> decode.success(Changed)
      "removed" -> decode.success(Removed)
      _ -> decode.failure(Kept, "kept, changed or removed")
    }
  })
  decode.success(JudgedItem(item:, how:))
}

fn delegate_result(result: DelegateResult) -> Json {
  case result {
    DelegateApproved -> wire.tagged("approved", [])
    DelegateCorrected(reason:) ->
      wire.tagged("corrected", [#("reason", wire.reason(reason))])
    DelegateRejected(reason:) ->
      wire.tagged("rejected", [#("reason", wire.reason(reason))])
    DelegateUnjudged(cause:) ->
      wire.tagged("unjudged", [#("cause", json.string(cause))])
  }
}

fn delegate_result_decoder() -> Decoder(DelegateResult) {
  use tag <- decode.field("t", decode.string)
  case tag {
    "approved" -> decode.success(DelegateApproved)
    "corrected" -> {
      use reason <- decode.field("reason", wire.reason_decoder())
      decode.success(DelegateCorrected(reason:))
    }
    "rejected" -> {
      use reason <- decode.field("reason", wire.reason_decoder())
      decode.success(DelegateRejected(reason:))
    }
    "unjudged" -> {
      use cause <- decode.field("cause", decode.string)
      decode.success(DelegateUnjudged(cause:))
    }
    _ -> decode.failure(DelegateApproved, "DelegateResult")
  }
}

fn handed_over_decoder(standing: o) -> Decoder(Event(o)) {
  use by <- decode.field("by", decode.string)
  use seen <- decode.field("seen", decode.int)
  use holds <- decode.field("holds", decode.list(decode.string))
  use reasons <- decode.optional_field(
    "reasons",
    [],
    decode.list(item_reason_decoder()),
  )
  use judged <- decode.field("judged", decode.list(judged_item_decoder()))
  use to <- decode.field(
    "to",
    decode.list({
      use item <- decode.field("item", decode.string)
      use point <- decode.field("point", decode.string)
      decode.success(#(item, point))
    }),
  )
  use surface <- surface_decoder
  decode.success(HandedOver(
    by:,
    seen:,
    holds:,
    reasons:,
    judged:,
    to:,
    standing:,
    surface:,
  ))
}

fn returned_decoder(standing: o) -> Decoder(Event(o)) {
  use from <- decode.field("from", decode.string)
  use item <- decode.field("item", item_decoder())
  use by <- decode.field("by", decode.optional(decode.string))
  use result <- decode.field("result", delegate_result_decoder())
  decode.success(Returned(from:, item:, by:, result:, standing:))
}

/// The `reasons` member, written only when there are some, so every other
/// verdict is stored as before item reasons existed.
fn item_reasons(reasons: List(#(Item, Reason))) -> List(#(String, Json)) {
  case reasons {
    [] -> []
    _ -> [#("reasons", json.array(reasons, item_reason))]
  }
}

/// The surface of a person's act, written only when the application gave
/// one, so an act without one is stored as before surfaces existed.
fn surface_member(surface: Option(Surface)) -> List(#(String, Json)) {
  case surface {
    Some(surface) -> [
      #("surface", json.string(vocabulary.surface_name(surface))),
    ]
    None -> []
  }
}

/// The surface of a person's act, as `surface_member` writes it: a surface's name,
/// or no member. The name is read through `vocabulary.surface` and must be
/// the name that gives back, so a `null`, an empty text and a text longer
/// than a surface holds are no entry this library wrote, and do not decode.
fn surface_decoder(
  next: fn(Option(Surface)) -> Decoder(Event(o)),
) -> Decoder(Event(o)) {
  decode.optional_field(
    "surface",
    None,
    {
      use name <- decode.then(decode.string)
      case vocabulary.surface(name:) {
        Some(surface) ->
          case vocabulary.surface_name(surface) == name {
            True -> decode.success(Some(surface))
            False -> decode.failure(None, "a surface name of at most 255 bytes")
          }
        None -> decode.failure(None, "a surface name that is not empty")
      }
    },
    next,
  )
}

fn item_reason(pair: #(Item, Reason)) -> Json {
  json.object([
    #("item", json.string(vocabulary.item_name(pair.0))),
    #("reason", wire.reason(pair.1)),
  ])
}

/// An item reason as `item_reason` writes it. The name is read through
/// `vocabulary.item`, so an entry that names no item does not decode.
fn item_reason_decoder() -> Decoder(#(Item, Reason)) {
  use item <- decode.field("item", item_decoder())
  use reason <- decode.field("reason", wire.reason_decoder())
  decode.success(#(item, reason))
}

fn item_decoder() -> Decoder(Item) {
  use name <- decode.then(decode.string)
  case vocabulary.item(name:) {
    Ok(item) -> decode.success(item)
    Error(vocabulary.NoItemName) -> {
      let assert Ok(placeholder) = vocabulary.item(name: "item")
      decode.failure(placeholder, "an item name that is not empty")
    }
  }
}

fn verdict_refused_decoder(verdict: Verdict(o)) -> Decoder(Event(o)) {
  use by <- decode.field("by", decode.string)
  use seen <- decode.field("seen", decode.int)
  use reason <- decode.field("reason", decode.string)
  use denied_by <- decode.optional_field(
    "denied_by",
    None,
    decode.optional(decode.int),
  )
  use surface <- surface_decoder
  decode.success(VerdictRefused(
    by:,
    verdict:,
    seen:,
    reason:,
    denied_by:,
    surface:,
  ))
}

fn reviewed_decoder(verdict: Verdict(o)) -> Decoder(Event(o)) {
  use by <- decode.field("by", decode.string)
  use reasons <- decode.optional_field(
    "reasons",
    [],
    decode.list(item_reason_decoder()),
  )
  use surface <- surface_decoder
  decode.success(Reviewed(by:, verdict:, reasons:, surface:))
}

/// The point a stored record belongs to, read from its first entry
/// without decoding the output. `Error(Nil)` when the entry names none.
pub fn point_of(stored: Stored) -> Result(String, Nil) {
  json.parse(stored.event, decode.at(["point"], decode.string))
  |> result.replace_error(Nil)
}
