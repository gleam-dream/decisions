//// A verdict carries the surface the application says it came through
//// (`decisions.through`), stored and read back, and absent on a verdict
//// given without one.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/entry.{type Entry}
import decisions/key.{type Key}
import decisions/learning.{Archive}
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{
  type Eligible, type Rule, AnyoneHolding, PerCent, Proceed, When,
}
import decisions/store.{Stored}
import decisions/vocabulary.{
  type Ref, type Surface, Approve, ApproveRejectOrCorrect, Manifest, Reason,
  Recommendation, Ref, Reject, RuleFired, Rules, Subject, Trigger, Validator,
}
import decisions/wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/policies
import support/proposing
import support/world

const bia = Validator("bia", ["finance"])

const agent = "mcp:claude-desktop"

fn desk(
  execute,
  otherwise: #(List(Rule), Eligible),
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("surface.point", wire.text())
      |> decisions.allowing(ApproveRejectOrCorrect),
    drives: fn(_) { Gated(name: "t", guard: fn(_, _) { Ok([]) }, execute:) },
    under: fn(_) { Ok(policies.checked(1, otherwise.0, otherwise.1)) },
    over: memory.port(),
  )
}

fn asking() {
  #([], AnyoneHolding("finance"))
}

/// Released at once and always sampled, so it waits for a review.
fn sampling() {
  #([When(policy.Always, Proceed(PerCent(100), None))], AnyoneHolding("nobody"))
}

fn ok_tool(_, _) {
  Ok(Nil)
}

fn propose(db: Memory, desk, output: String) -> Occurrence(String) {
  let assert Ok(proposed) =
    memory.transaction(db, proposing.recommend(
      desk,
      _,
      proposing.proposal(
        trigger: Trigger("t", output),
        about: Subject("company", "x"),
        context: Manifest([Ref("line", output, "1")], "r"),
        recommending: Recommendation(
          output,
          Rules("echo", "1"),
          RuleFired("r"),
          [],
          vocabulary.no_reads,
        ),
      ),
    ))
  proposed
}

/// Open the card, say what it comes through when `surface` names it, and
/// give the verdict with `give` (`decisions.decide` or `decisions.review`).
fn give(db: Memory, desk, id: Key, surface, verdict, give) {
  memory.transaction(db, fn(tx) {
    use card <- result.try(world.open(desk, tx, id, bia))
    let card = case surface {
      Some(surface) -> decisions.through(card, surface)
      None -> card
    }
    give(desk, tx, card, verdict)
  })
}

fn name(surface: Option(Surface)) -> Option(String) {
  option.map(surface, vocabulary.surface_name)
}

fn last(known: Occurrence(o)) -> Entry(o) {
  let assert Ok(last) = list.last(known.entries)
  last
}

fn stored_text(entry: Entry(String)) -> String {
  let assert Ok(stored) = entry.to_stored(entry, wire.text())
  stored.event
}

/// A verdict given through a surface records it on its `decided` entry,
/// and the entry reads back with it from the text a store keeps.
pub fn a_verdict_records_its_surface_test() {
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(decisions.VerdictStands(decided)) =
    give(db, d, w.id, Some(agent), Approve, decisions.decide)
  let assert Ok(entry) =
    list.find(decided.entries, fn(e) {
      case e.event {
        entry.Decided(..) -> True
        _ -> False
      }
    })
  let assert entry.Decided(surface:, ..) = entry.event
  assert name(surface) == Some(agent)
  // An application reads it with the verdict, without matching entries.
  assert occurrence.verdicts(decided)
    == [
      occurrence.Given(
        by: "bia",
        verdict: Approve,
        surface: vocabulary.surface(agent),
      ),
    ]
  let assert Ok(stored) = entry.to_stored(entry, wire.text())
  assert entry.from_stored(stored, wire.text()) == Ok(entry)
  // The occurrence read again from the store keeps it.
  let assert Ok(read) = memory.transaction(db, decisions.read(d, _, w.id))
  assert read.entries == decided.entries
}

/// A card says what it comes through only when told, and the surface stays
/// on the card through `note` and `expand`. Said again, it replaces what
/// the card said, and the verdict records the last one.
pub fn a_card_has_no_surface_until_told_test() {
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(card) = memory.transaction(db, world.open(d, _, w.id, bia))
  assert decisions.surface(card) == None
  let told = decisions.through(card, agent)
  assert name(decisions.surface(told)) == Some(agent)
  let assert Ok(noted) =
    memory.transaction(db, decisions.note(d, _, told, "checked the portal"))
  assert name(decisions.surface(noted)) == Some(agent)
  let assert Ok(expanded) =
    memory.transaction(db, decisions.expand(
      d,
      _,
      noted,
      read: "portal",
      result: Ref("portal", "x", "2"),
    ))
  assert name(decisions.surface(expanded)) == Some(agent)
  let retold = decisions.through(expanded, "desk")
  assert name(decisions.surface(retold)) == Some("desk")
  let assert Ok(decisions.VerdictStands(decided)) =
    memory.transaction(db, decisions.decide(d, _, retold, Approve))
  let assert entry.Decided(surface:, ..) = last_decided(decided).event
  assert name(surface) == Some("desk")
}

/// An empty text names no surface: the card is left with none, and the
/// verdict is stored with no `surface` member, as one given without
/// `through`. So "no surface" has one form on the record.
pub fn an_empty_surface_is_no_surface_test() {
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(card) = memory.transaction(db, world.open(d, _, w.id, bia))
  assert decisions.surface(decisions.through(card, "")) == None
  assert decisions.surface(
      card |> decisions.through(agent) |> decisions.through(""),
    )
    == None
  let assert Ok(decisions.VerdictStands(decided)) =
    give(db, d, w.id, Some(""), Approve, decisions.decide)
  let assert entry.Decided(surface: None, ..) = last_decided(decided).event
  assert !string.contains(stored_text(last_decided(decided)), "surface")
}

/// A surface is cut to `vocabulary.max_surface_bytes` on a character
/// boundary, so an entry cannot grow without limit, and the verdict is
/// still given.
pub fn a_long_surface_is_cut_test() {
  assert vocabulary.max_surface_bytes == 255
  let exact = string.repeat("a", 255)
  assert name(vocabulary.surface(exact)) == Some(exact)
  assert name(vocabulary.surface(exact <> "b")) == Some(exact)
  // "é" is two bytes: 127 of them are 254 bytes, and a 128th does not fit.
  assert name(vocabulary.surface(string.repeat("é", 200)))
    == Some(string.repeat("é", 127))
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(decisions.VerdictStands(decided)) =
    give(db, d, w.id, Some(string.repeat("x", 5000)), Approve, decisions.decide)
  let assert entry.Decided(surface:, ..) = last_decided(decided).event
  assert name(surface) == Some(string.repeat("x", 255))
}

/// A name whose first character alone is longer than a surface holds is cut
/// to nothing, so it names no surface, and the verdict is stored without
/// one.
pub fn a_surface_cut_to_nothing_is_no_surface_test() {
  // One character: an "e" under 200 combining accents, 401 bytes.
  let long = "e" <> string.repeat("\u{0301}", 200)
  assert string.length(long) == 1
  assert name(vocabulary.surface(long)) == None
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(card) = memory.transaction(db, world.open(d, _, w.id, bia))
  assert name(decisions.surface(decisions.through(card, long))) == None
  let assert Ok(decisions.VerdictStands(decided)) =
    give(db, d, w.id, Some(long), Approve, decisions.decide)
  assert !string.contains(stored_text(last_decided(decided)), "surface")
}

/// A stored surface is a name `vocabulary.surface` gives back unchanged:
/// an empty one and one longer than a surface holds do not decode.
pub fn a_malformed_stored_surface_does_not_decode_test() {
  let at = timestamp.from_unix_seconds(1_800_000_000)
  let read = fn(surface: String) -> Result(Entry(String), String) {
    entry.from_stored(
      Stored(
        seq: 4,
        at:,
        kind: "decided",
        event: "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"seen\":3,\"holds\":[],\"surface\":\""
          <> surface
          <> "\"}",
      ),
      wire.text(),
    )
  }
  assert result.is_ok(read(agent))
  assert result.is_error(read(""))
  assert result.is_error(read(string.repeat("a", 256)))
}

/// A verdict given without a surface is stored without a `surface` member.
pub fn a_verdict_without_a_surface_is_stored_as_before_test() {
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(decisions.VerdictStands(decided)) =
    give(db, d, w.id, None, Approve, decisions.decide)
  let assert entry.Decided(surface: None, ..) = last_decided(decided).event
  assert stored_text(last_decided(decided))
    == "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"seen\":4,\"holds\":[\"finance\"]}"
}

fn last_decided(known: Occurrence(o)) -> Entry(o) {
  let assert Ok(found) =
    list.filter(known.entries, fn(e) {
      case e.event {
        entry.Decided(..) -> True
        _ -> False
      }
    })
    |> list.last
  found
}

/// Entries stored without a `surface` member read with no surface.
pub fn a_verdict_stored_before_surfaces_reads_without_one_test() {
  let at = timestamp.from_unix_seconds(1_800_000_000)
  let read = fn(kind: String, event: String) {
    entry.from_stored(Stored(seq: 4, at:, kind:, event:), wire.text())
    |> result.map(fn(entry: Entry(String)) { entry.event })
  }
  assert read(
      "decided",
      "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"seen\":3,\"holds\":[\"finance\"]}",
    )
    == Ok(entry.Decided(
      by: "bia",
      verdict: Approve,
      seen: 3,
      holds: ["finance"],
      reasons: [],
      judged: [],
      surface: None,
    ))
  assert read("reviewed", "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"}}")
    == Ok(entry.Reviewed(
      by: "bia",
      verdict: Approve,
      reasons: [],
      surface: None,
    ))
  assert read(
      "verdict_refused",
      "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"seen\":3,\"reason\":\"closed\"}",
    )
    == Ok(entry.VerdictRefused(
      by: "bia",
      verdict: Approve,
      seen: 3,
      reason: "closed",
      denied_by: None,
      surface: None,
    ))
}

/// The encoder writes a surface as a text or leaves the member out, so a
/// stored `null` is no entry this library wrote, and it does not decode.
pub fn a_null_surface_does_not_decode_test() {
  let at = timestamp.from_unix_seconds(1_800_000_000)
  let event =
    "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"seen\":3,\"holds\":[],\"surface\":null}"
  let read: Result(Entry(String), String) =
    entry.from_stored(Stored(seq: 4, at:, kind: "decided", event:), wire.text())
  assert result.is_error(read)
}

/// A verdict refused at release keeps its surface on the `verdict_refused`
/// entry.
pub fn a_refused_verdict_keeps_its_surface_test() {
  let db = world.new().db
  let refusing = desk(fn(_, _) { Error(vocabulary.Refuse("closed")) }, asking())
  let w = propose(db, refusing, "a")
  let assert Ok(decisions.VerdictRefused(occurrence: recorded, ..)) =
    give(db, refusing, w.id, Some(agent), Approve, decisions.decide)
  let assert entry.VerdictRefused(surface:, ..) = last(recorded).event
  assert name(surface) == Some(agent)
}

/// The same verdict on the same card, sent again through another surface
/// after a lost reply, is the same verdict: it stands, nothing is written,
/// and the entry keeps the surface it was first given through.
pub fn a_verdict_sent_again_through_another_surface_keeps_the_first_test() {
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let w = propose(db, d, "a")
  let assert Ok(card) = memory.transaction(db, world.open(d, _, w.id, bia))
  let assert Ok(decisions.VerdictStands(decided)) =
    memory.transaction(db, decisions.decide(
      d,
      _,
      decisions.through(card, agent),
      Approve,
    ))
  let assert Ok(decisions.VerdictStands(again)) =
    memory.transaction(db, fn(tx) {
      use card <- result.try(decisions.resume(
        d,
        tx,
        decisions.ticket(card),
        by: bia,
      ))
      decisions.decide(d, tx, decisions.through(card, "desk"), Approve)
    })
  assert again.entries == decided.entries
  let assert entry.Decided(surface:, ..) = last_decided(again).event
  assert name(surface) == Some(agent)
}

/// A review records its surface on the `reviewed` entry.
pub fn a_review_records_its_surface_test() {
  let db = world.new().db
  let d = desk(ok_tool, sampling())
  let w = propose(db, d, "a")
  let assert Ok(reviewed) =
    give(
      db,
      d,
      w.id,
      Some(agent),
      Reject(Reason("wrong", None)),
      decisions.review,
    )
  let assert entry.Reviewed(surface:, ..) = last(reviewed).event
  assert name(surface) == Some(agent)
  assert occurrence.verdicts(reviewed) == []
  assert occurrence.reviews(reviewed)
    == [
      occurrence.Given(
        by: "bia",
        verdict: Reject(Reason("wrong", None)),
        surface: vocabulary.surface(agent),
      ),
    ]
}

/// The export carries each verdict's surface, and a null for a verdict
/// given without one: the member is always there, as every member of
/// `decision-example.v2`.
pub fn the_export_carries_the_surface_test() {
  let db = world.new().db
  let d = desk(ok_tool, asking())
  let archive =
    Archive(
      render: fn(_) { Ok("r") },
      reads: fn(_) { [] },
      content: fn(ref: Ref) { Ok(ref.id) },
    )
  let export = fn(known) {
    let far = timestamp.add(memory.now(db), duration.hours(10))
    let assert Ok(example) = learning.example(known, as_of: far, from: archive)
    let assert Ok(document) = learning.example_to_json(example, wire.text())
    document
  }
  let through_agent = propose(db, d, "a")
  let assert Ok(decisions.VerdictStands(through_agent)) =
    give(db, d, through_agent.id, Some(agent), Approve, decisions.decide)
  let at_desk = propose(db, d, "b")
  let assert Ok(decisions.VerdictStands(at_desk)) =
    give(db, d, at_desk.id, None, Approve, decisions.decide)
  assert string.contains(
    export(through_agent),
    "{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"surface\":\""
      <> agent
      <> "\"}",
  )
  assert string.contains(
    export(at_desk),
    "\"verdicts\":[{\"by\":\"bia\",\"verdict\":{\"t\":\"approve\"},\"surface\":null}]",
  )
}
