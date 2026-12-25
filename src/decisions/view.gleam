//// The card as a document: what a person, or another system, is shown.
//// Everything on it is resolved from the record: the context the model
//// started from, what the model read beyond it, and what validators opened
//// since, each with the content as it was read and, when it has changed
//// since, the newer revision.
////
//// `context` runs a point's `Reader` against the record alone, so the card
//// gets the same typed value the model got, and a reader that asks for
//// more than the model read is told `NotRecorded`.
////
//// A view crosses a process boundary as JSON (`to_json`, format
//// `"decision-card.v1"`), with the allowed verdicts and, when the point's
//// codec carries one, the output's JSON Schema. A verdict returns as JSON
//// that only the point's own codec decodes (`verdict`).
////
//// `codec` builds the document's json_blueprint codec around the point's
//// codec. A copy of it to another process holds about twelve copies of the
//// point's codec, so build it where a document is encoded or decoded and
//// do not keep it in state that is sent between processes.
////
//// ```gleam
//// import decisions/view
////
//// let document = view.of(card, content: recorded_content)
//// let assert Ok(brief) =
////   view.context(decisions.shown(card), with: read_brief, content: recorded_content)
//// ```
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions.{type Card}
import decisions/entry
import decisions/item_policy
import decisions/key.{type Key}
import decisions/model.{type Failure, type Reader, type Resolver}
import decisions/occurrence.{type Occurrence}
import decisions/policy
import decisions/vocabulary.{
  type Recommendation, type Ref, type Subject, type Verdict, type Verdicts,
  Recommendation, Ref, Rules, Subject,
}
import decisions/wire.{type Codec}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import json/blueprint/codec as blueprint
import json/blueprint/value

/// One input, with its content as it was read. `now` is the newer
/// revision when the input changed after the model read it.
pub type Item {
  Item(ref: Ref, content: Result(String, Failure), now: Option(Ref))
}

/// Who has approved the output that stands, and what each way of
/// accepting it still needs. The occurrence is accepted when any one
/// alternative has as many approvals as it needs. Both lists are empty
/// once it no longer waits.
pub type Approvals {
  Approvals(by: List(String), alternatives: List(Alternative))
}

/// One way the occurrence can be accepted: `need` approvals from holders of
/// any of `sets`, of which it has `have`. Under `Either` there is one per
/// alternative; under `Several(count, of)` one, needing `count`.
pub type Alternative {
  Alternative(sets: List(String), have: Int, need: Int)
}

/// What a card shows.
pub type View(output) {
  View(
    occurrence: Key,
    /// The entry that showed the card. With `occurrence` it is the ticket a
    /// verdict comes back with.
    seen: Int,
    point: String,
    subject: Subject,
    status: String,
    /// The decision sets it waits for.
    waiting_for: List(String),
    approvals: Approvals,
    /// The context the model started from.
    pushed: List(Item),
    /// What the model received beyond it.
    pulled: List(Item),
    /// What validators opened beyond the card, as `#(read, item)`.
    opened: List(#(String, Item)),
    /// What validators entered, as `#(by, note)`.
    notes: List(#(String, String)),
    /// What the recommender proposed.
    recommendation: Recommendation(output),
    /// The output a verdict on this card would be about
    /// (`occurrence.reviewed`): the recommendation's, or the latest
    /// correction's, a review's correction included. An approval approves
    /// this output.
    standing: output,
    allowed: Verdicts,
    /// On a bundle the item policy pre-judged, each item and where it
    /// stands (ADR 0078); empty otherwise.
    items: List(ItemMark),
  )
}

/// Where one item of a bundle stands on a card. `state` is
/// `"pre_approved"`, `"pre_denied"` (with the item policy's `reason`),
/// `"needs_you"` (with the delegate `point` and the `reason` it came back
/// unjudged, when it did), `"handed_over"` (with the delegate `point`),
/// `"kept"` or `"removed"` (with who judged it, `by`, and the delegate
/// `point` when it was judged there).
pub type ItemMark {
  ItemMark(
    item: String,
    state: String,
    by: Option(String),
    reason: Option(String),
    point: Option(String),
  )
}

/// The marks of a bundle's items, from the record as the card showed it.
pub fn marks(shown: occurrence.Occurrence(o)) -> List(ItemMark) {
  list.map(occurrence.item_states(shown), fn(pair) {
    let #(item, state) = pair
    case state {
      occurrence.PreJudged(item_policy.PreApprove) ->
        ItemMark(item, "pre_approved", None, None, None)
      occurrence.PreJudged(item_policy.PreDeny(reason:)) ->
        ItemMark(item, "pre_denied", None, Some(reason.category), None)
      occurrence.PreJudged(item_policy.NeedsOperator) ->
        ItemMark(item, "needs_you", None, None, None)
      occurrence.PreJudged(item_policy.HandTo(point:)) ->
        ItemMark(item, "handed_over", None, None, Some(point))
      occurrence.JudgedByPerson(by:, how: entry.Kept, ..)
      | occurrence.JudgedByPerson(by:, how: entry.Changed, ..) ->
        ItemMark(item, "kept", Some(by), None, None)
      occurrence.JudgedByPerson(by:, how: entry.Removed, ..) ->
        ItemMark(item, "removed", Some(by), None, None)
      occurrence.Out(point:) ->
        ItemMark(item, "handed_over", None, None, Some(point))
      occurrence.ByDelegate(point:, by:, kept: True) ->
        ItemMark(item, "kept", by, None, Some(point))
      occurrence.ByDelegate(point:, by:, kept: False) ->
        ItemMark(item, "removed", by, None, Some(point))
      occurrence.ReturnedUnjudged(point:, cause:) ->
        ItemMark(item, "needs_you", None, Some(cause), Some(point))
    }
  })
}

/// What a card shows. `content` resolves a reference to the evidence it
/// names: the content as it was read, whatever the world says now. The
/// point's name and allowed verdicts come from the card, so a view can
/// never be built against the wrong point.
pub fn of(card: Card(o), content content: Resolver) -> View(o) {
  let shown = decisions.shown(card)
  let drift = occurrence.drift(shown)
  let item = fn(ref: Ref) {
    Item(
      ref:,
      content: content(ref),
      now: list.find(drift, fn(newer) {
        newer.kind == ref.kind && newer.id == ref.id
      })
        |> option.from_result,
    )
  }
  let #(_, approved) = occurrence.standing(shown)
  let standing = occurrence.reviewed(shown)
  let #(waiting_for, approvals) = case shown.status {
    occurrence.Awaiting(eligible:) -> #(
      policy.sets(eligible),
      Approvals(by: approved, alternatives: alternatives(shown, eligible)),
    )
    _ -> #([], Approvals(by: [], alternatives: []))
  }
  View(
    occurrence: shown.id,
    seen: decisions.ticket(card).seen,
    point: shown.point,
    subject: shown.subject,
    status: occurrence.status_name(shown.status),
    waiting_for:,
    approvals:,
    pushed: list.map(shown.context.refs, item),
    pulled: list.map(vocabulary.received(shown.recommendation.reads), item),
    opened: list.map(occurrence.expansions(shown), fn(expansion) {
      #(expansion.0, item(expansion.1))
    }),
    notes: occurrence.notes(shown),
    recommendation: shown.recommendation,
    standing:,
    allowed: decisions.allowed(card),
    items: marks(shown),
  )
}

/// The context as the model received it, as the point's own type. The
/// reader runs against the record alone: the context references and the
/// reads on the recommendation, resolved by `content`. It returns what the
/// model's reader returned, or `NotRecorded` for a read the model never
/// received.
pub fn context(
  shown: Occurrence(o),
  with reader: Reader(context),
  content content: Resolver,
) -> Result(context, Failure) {
  let resolved = fn(refs: List(Ref)) {
    list.try_map(refs, fn(ref) {
      content(ref) |> result.map(fn(body) { #(ref, body) })
    })
  }
  use pushed <- result.try(resolved(shown.context.refs))
  use pulled <- result.try(
    resolved(vocabulary.received(shown.recommendation.reads)),
  )
  reader(shown.context, model.recorded(context: pushed, reads: pulled))
}

// -- Across a process boundary ---------------------------------------------------

/// The view as a `"decision-card.v1"` document. A client needs none of the
/// point's code to show it, approve or reject it; with `output_schema` it
/// can also build a correction form. It is exactly what `codec` encodes,
/// so a client can decode it typed and check it against `codec`'s schema.
/// An error means the codec cannot encode an output the card holds.
pub fn to_json(view: View(o), output: Codec(o)) -> Result(Json, String) {
  blueprint.to_json(codec(output), view)
  |> result.map_error(blueprint.describe_encode_error)
}

/// The `"decision-card.v1"` document as a `json_blueprint` codec, given the
/// point's output codec: encode a view to serve a card with a schema (for
/// example as a typed MCP tool result), decode one on the client side.
///
/// The document holds the occurrence and its ticket fields (`occurrence`,
/// `seen`), `point`, `subject`, `status`, `waiting_for`, `approvals`
/// (`by`, and `alternatives`, each with `sets`, `have` and `need`), the inputs as read (`context`, `model_read`,
/// `opened`, each item with `ref`, `content`, `unavailable` and
/// `changed_to`), `notes`, the `recommendation`, the `standing_output`,
/// the allowed `verdicts`, and the output's `output_schema` (null for a
/// `plain` codec), and on a pre-judged bundle the `items` with their
/// marks. The recommender, its explanation and its signals keep
/// the JSON form of `decisions/wire`.
///
/// Decoding is faithful except for an input that could not be resolved:
/// it comes back as `ReadFailed` with the reason's text, whatever failure
/// it was.
pub fn codec(output: Codec(o)) -> blueprint.Codec(View(o)) {
  use <- blueprint.record
  use _format <- blueprint.field(
    "format",
    blueprint.try_map(
      blueprint.string(),
      decode: fn(format) {
        case format == "decision-card.v1" {
          True -> Ok(Nil)
          False -> Error("not a decision-card.v1 document")
        }
      },
      encode: fn(_) { Ok("decision-card.v1") },
      placeholder: Nil,
    ),
    get: fn(_: View(o)) { Nil },
  )
  use occurrence <- blueprint.field(
    "occurrence",
    key.codec(),
    get: fn(v: View(o)) { v.occurrence },
  )
  use seen <- blueprint.field("seen", blueprint.int(), get: fn(v: View(o)) {
    v.seen
  })
  use point <- blueprint.field("point", blueprint.string(), get: fn(v: View(o)) {
    v.point
  })
  use subject <- blueprint.field(
    "subject",
    subject_codec(),
    get: fn(v: View(o)) { v.subject },
  )
  use status <- blueprint.field(
    "status",
    blueprint.string(),
    get: fn(v: View(o)) { v.status },
  )
  use waiting_for <- blueprint.field(
    "waiting_for",
    blueprint.list(blueprint.string()),
    get: fn(v: View(o)) { v.waiting_for },
  )
  use approvals <- blueprint.field(
    "approvals",
    approvals_codec(),
    get: fn(v: View(o)) { v.approvals },
  )
  use pushed <- blueprint.field(
    "context",
    blueprint.list(item_codec()),
    get: fn(v: View(o)) { v.pushed },
  )
  use pulled <- blueprint.field(
    "model_read",
    blueprint.list(item_codec()),
    get: fn(v: View(o)) { v.pulled },
  )
  use opened <- blueprint.field(
    "opened",
    blueprint.list({
      use <- blueprint.record
      use read <- blueprint.field(
        "read",
        blueprint.string(),
        get: fn(pair: #(String, Item)) { pair.0 },
      )
      use item <- blueprint.field(
        "item",
        item_codec(),
        get: fn(pair: #(String, Item)) { pair.1 },
      )
      blueprint.build(fn(row) { #(read(row), item(row)) })
    }),
    get: fn(v: View(o)) { v.opened },
  )
  use notes <- blueprint.field(
    "notes",
    blueprint.list({
      use <- blueprint.record
      use by <- blueprint.field(
        "by",
        blueprint.string(),
        get: fn(pair: #(String, String)) { pair.0 },
      )
      use note <- blueprint.field(
        "note",
        blueprint.string(),
        get: fn(pair: #(String, String)) { pair.1 },
      )
      blueprint.build(fn(row) { #(by(row), note(row)) })
    }),
    get: fn(v: View(o)) { v.notes },
  )
  use recommendation <- blueprint.field(
    "recommendation",
    recommendation_codec(wire.blueprint(output)),
    get: fn(v: View(o)) { v.recommendation },
  )
  use standing <- blueprint.field(
    "standing_output",
    wire.blueprint(output),
    get: fn(v: View(o)) { v.standing },
  )
  use allowed <- blueprint.field(
    "verdicts",
    verdicts_codec(),
    get: fn(v: View(o)) { v.allowed },
  )
  use items <- blueprint.field(
    "items",
    blueprint.list({
      use <- blueprint.record
      use item <- blueprint.field(
        "item",
        blueprint.string(),
        get: fn(m: ItemMark) { m.item },
      )
      use state <- blueprint.field(
        "state",
        blueprint.string(),
        get: fn(m: ItemMark) { m.state },
      )
      use by <- blueprint.field(
        "by",
        blueprint.nullable(blueprint.string()),
        get: fn(m: ItemMark) { m.by },
      )
      use reason <- blueprint.field(
        "reason",
        blueprint.nullable(blueprint.string()),
        get: fn(m: ItemMark) { m.reason },
      )
      use point <- blueprint.field(
        "point",
        blueprint.nullable(blueprint.string()),
        get: fn(m: ItemMark) { m.point },
      )
      blueprint.build(fn(row) {
        ItemMark(
          item: item(row),
          state: state(row),
          by: by(row),
          reason: reason(row),
          point: point(row),
        )
      })
    }),
    get: fn(v: View(o)) { v.items },
  )
  use _schema <- blueprint.field(
    "output_schema",
    blueprint.value(),
    get: fn(_: View(o)) { option.unwrap(output_schema(output), value.Null) },
  )
  blueprint.build(fn(row) {
    View(
      occurrence: occurrence(row),
      seen: seen(row),
      point: point(row),
      subject: subject(row),
      status: status(row),
      waiting_for: waiting_for(row),
      approvals: approvals(row),
      pushed: pushed(row),
      pulled: pulled(row),
      opened: opened(row),
      notes: notes(row),
      recommendation: recommendation(row),
      standing: standing(row),
      allowed: allowed(row),
      items: items(row),
    )
  })
}

/// The output's schema as a json_blueprint value, rendered when a document
/// is encoded rather than held by the card codec. The schema text is our own,
/// so it parses without json_blueprint's limits for untrusted input.
fn output_schema(output: Codec(o)) -> Option(value.Value) {
  use schema <- option.map(wire.schema(output))
  let assert Ok(parsed) = value.parse(json.to_string(schema), value.unlimited())
  parsed
}

fn ref_codec() -> blueprint.Codec(Ref) {
  use <- blueprint.record
  use kind <- blueprint.field("kind", blueprint.string(), get: fn(r: Ref) {
    r.kind
  })
  use id <- blueprint.field("id", blueprint.string(), get: fn(r: Ref) { r.id })
  use revision <- blueprint.field(
    "revision",
    blueprint.string(),
    get: fn(r: Ref) { r.revision },
  )
  blueprint.build(fn(row) {
    Ref(kind: kind(row), id: id(row), revision: revision(row))
  })
}

fn subject_codec() -> blueprint.Codec(Subject) {
  use <- blueprint.record
  use kind <- blueprint.field("kind", blueprint.string(), get: fn(s: Subject) {
    s.kind
  })
  use id <- blueprint.field("id", blueprint.string(), get: fn(s: Subject) {
    s.id
  })
  blueprint.build(fn(row) { Subject(kind: kind(row), id: id(row)) })
}

fn alternatives(
  shown: Occurrence(o),
  eligible: policy.Eligible,
) -> List(Alternative) {
  let given = occurrence.approvals(shown)
  let have = fn(admitted_by) {
    list.count(given, fn(pair) {
      occurrence.admits(shown, admitted_by, pair.0, pair.1)
    })
  }
  case eligible {
    policy.AnyoneHolding(set:) | policy.SomeoneElseHolding(set:) -> [
      Alternative(sets: [set], have: have(eligible), need: 1),
    ]
    policy.Either(of) -> list.flat_map(of, alternatives(shown, _))
    policy.Several(count:, of:) -> [
      Alternative(sets: policy.sets(of), have: have(of), need: count),
    ]
  }
}

fn approvals_codec() -> blueprint.Codec(Approvals) {
  use <- blueprint.record
  use by <- blueprint.field(
    "by",
    blueprint.list(blueprint.string()),
    get: fn(a: Approvals) { a.by },
  )
  use alternatives <- blueprint.field(
    "alternatives",
    blueprint.list({
      use <- blueprint.record
      use sets <- blueprint.field(
        "sets",
        blueprint.list(blueprint.string()),
        get: fn(a: Alternative) { a.sets },
      )
      use have <- blueprint.field(
        "have",
        blueprint.int(),
        get: fn(a: Alternative) { a.have },
      )
      use need <- blueprint.field(
        "need",
        blueprint.int(),
        get: fn(a: Alternative) { a.need },
      )
      blueprint.build(fn(row) {
        Alternative(sets: sets(row), have: have(row), need: need(row))
      })
    }),
    get: fn(a: Approvals) { a.alternatives },
  )
  blueprint.build(fn(row) {
    Approvals(by: by(row), alternatives: alternatives(row))
  })
}

fn item_codec() -> blueprint.Codec(Item) {
  use <- blueprint.record
  use ref <- blueprint.field("ref", ref_codec(), get: fn(i: Item) { i.ref })
  use content <- blueprint.field(
    "content",
    blueprint.nullable(blueprint.string()),
    get: fn(i: Item) { option.from_result(i.content) },
  )
  use unavailable <- blueprint.field(
    "unavailable",
    blueprint.nullable(blueprint.string()),
    get: fn(i: Item) {
      case i.content {
        Ok(_) -> None
        Error(failure) -> Some(model.describe(failure.cause))
      }
    },
  )
  use now <- blueprint.field(
    "changed_to",
    blueprint.nullable(ref_codec()),
    get: fn(i: Item) { i.now },
  )
  blueprint.build(fn(row) {
    let ref = ref(row)
    Item(
      ref:,
      content: case content(row) {
        Some(body) -> Ok(body)
        None ->
          Error(
            model.failure(model.ReadFailed(
              read: ref.kind,
              argument: ref.id,
              reason: option.unwrap(unavailable(row), ""),
            )),
          )
      },
      now: now(row),
    )
  })
}

fn recommendation_codec(
  output: blueprint.Codec(o),
) -> blueprint.Codec(Recommendation(o)) {
  use <- blueprint.record
  use item <- blueprint.field("output", output, get: fn(r: Recommendation(o)) {
    r.output
  })
  use by <- blueprint.field(
    "by",
    passthrough(wire.recommender, wire.recommender_decoder(), Rules("", "")),
    get: fn(r: Recommendation(o)) { r.by },
  )
  use explanation <- blueprint.field(
    "explanation",
    passthrough(wire.explanation, wire.explanation_decoder(), vocabulary.OwnAct),
    get: fn(r: Recommendation(o)) { r.explanation },
  )
  use signals <- blueprint.field(
    "signals",
    passthrough(wire.facts, wire.facts_decoder(), []),
    get: fn(r: Recommendation(o)) { r.signals },
  )
  use reads <- blueprint.field(
    "reads",
    blueprint.try_map(
      blueprint.list(ref_codec()),
      decode: fn(refs) {
        vocabulary.reads(refs)
        |> result.replace_error("one content per read")
      },
      encode: fn(reads) { Ok(vocabulary.received(reads)) },
      placeholder: vocabulary.no_reads,
    ),
    get: fn(r: Recommendation(o)) { r.reads },
  )
  blueprint.build(fn(row) {
    Recommendation(
      output: item(row),
      by: by(row),
      explanation: explanation(row),
      signals: signals(row),
      reads: reads(row),
    )
  })
}

fn verdicts_codec() -> blueprint.Codec(Verdicts) {
  blueprint.try_map(
    blueprint.list(blueprint.string()),
    decode: fn(names) {
      case names {
        ["approve", "reject"] -> Ok(vocabulary.ApproveOrReject)
        ["approve", "reject", "correct"] ->
          Ok(vocabulary.ApproveRejectOrCorrect)
        _ -> Error("unknown verdicts")
      }
    },
    encode: fn(allowed) {
      Ok(case allowed {
        vocabulary.ApproveOrReject -> ["approve", "reject"]
        vocabulary.ApproveRejectOrCorrect -> ["approve", "reject", "correct"]
      })
    },
    placeholder: vocabulary.ApproveOrReject,
  )
}

/// A value kept in its `decisions/wire` JSON form inside the document.
/// Encoding re-reads the text the wire encoder just wrote, which is trusted,
/// so it parses without json_blueprint's limits for untrusted input.
fn passthrough(
  encode: fn(a) -> Json,
  decoder: decode.Decoder(a),
  placeholder: a,
) -> blueprint.Codec(a) {
  blueprint.try_map(
    blueprint.value(),
    decode: fn(raw) {
      json.parse(value.to_string(raw), decoder)
      |> result.replace_error("does not decode")
    },
    encode: fn(item) {
      value.parse(json.to_string(encode(item)), value.unlimited())
      |> result.replace_error("does not encode")
    },
    placeholder:,
  )
}

/// A verdict that arrived as JSON text from a client, decoded with the
/// point's codec. The text is read within json_blueprint's default limits
/// (1 MiB, 128 levels deep), a key given twice is refused, and a corrected
/// output keeps its numbers exact. A correction whose output is not this
/// point's output does not decode.
pub fn verdict(
  text: String,
  output: Codec(o),
) -> Result(Verdict(o), blueprint.DecodeError) {
  blueprint.decode_json(wire.verdict_codec(output), text)
}

/// A verdict as JSON text, as a client sends it back, with a corrected
/// output's numbers exact.
pub fn verdict_to_json(
  verdict: Verdict(o),
  output: Codec(o),
) -> Result(String, String) {
  wire.verdict(verdict, output) |> result.map(value.to_string)
}

/// The ticket fields of a card document, read back by a client.
pub fn ticket_decoder() -> decode.Decoder(decisions.Ticket) {
  use occurrence <- decode.field("occurrence", key.decoder())
  use seen <- decode.field("seen", decode.int)
  decode.success(decisions.Ticket(occurrence:, seen:))
}
