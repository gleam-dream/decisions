//// A decision record's turn: one verb as a pure function over the record,
//// with the time the caller gives and the effects returned as data. The
//// last tests drive a desk over the memory store and the turn over a list
//// the test owns, with the same inputs at the same times, and compare the
//// records.

import decisions.{
  type Input, type Owed, type Turned, Assessing, Consult, Deciding, Expecting,
  Informing, NoticeSettled, Opening, Recommending, Release, Reporting, Reviewing,
  Schedule, Settling, ToolRan, Waking, Withdrawing,
}
import decisions/entry.{type Entry}
import decisions/key.{type Key}
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/policy.{
  type Policy, Always, AnyoneHolding, Never, Proceed, When,
}
import decisions/vocabulary.{
  Agent, Approve, Assessment, Correct, Manifest, Performed, Reason,
  Recommendation, Ref, Refuse, Right, RunAnswer, Subject, Trigger, Unsure,
  Validator,
}
import decisions/wire
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import support/policies
import support/world

const ana = Subject(kind: "person", id: "ana")

const bia = Validator(subject: "bia", holds: ["operators"])

const caio = Validator(subject: "caio", holds: ["support"])

fn t0() -> Timestamp {
  wire.from_milliseconds(1_800_000_000_000)
}

fn at(offset: Duration) -> Timestamp {
  timestamp.add(t0(), offset)
}

fn k1() -> Key {
  let assert Ok(made) = key.new("reply:m1")
  made
}

fn plain() -> decisions.Point(String, decisions.Ordinary) {
  decisions.point("test.reply", wire.text())
  |> decisions.allowing(vocabulary.ApproveRejectOrCorrect)
}

fn asks() -> Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("operators"))
}

fn proceeds() -> Policy {
  policies.checked(
    version: 2,
    rules: [When(Always, Proceed(Never, None))],
    otherwise: AnyoneHolding("operators"),
  )
}

fn consults() -> Policy {
  policies.checked(
    version: 3,
    rules: [When(Always, policy.Consult("compliance"))],
    otherwise: AnyoneHolding("operators"),
  )
}

fn context() {
  Manifest(refs: [Ref("message", "m1", "1")], renderer: "reply-1")
}

const trigger = Trigger(kind: "message", id: "m1")

fn expectation() -> decisions.Expectation {
  let assert Ok(tries) = decisions.tries(3)
  decisions.expectation(
    trigger:,
    about: ana,
    recommend_by: decisions.Within(duration.hours(1)),
    tries:,
  )
}

fn proposal() -> decisions.Proposal(String) {
  decisions.proposal(
    context: context(),
    recommending: Recommendation(
      reads: vocabulary.no_reads,
      output: "O DAS vence dia 20.",
      by: Agent(kind: "reply", version: "7"),
      explanation: RunAnswer("run-1"),
      signals: [],
    ),
  )
}

fn recommending() -> Input(String) {
  Recommending(trigger:, about: ana, proposal: proposal())
}

/// One turn that must answer.
fn turned(
  point: decisions.Point(String, decisions.Ordinary),
  policy: Policy,
  record: List(Entry(String)),
  now: Timestamp,
  input: Input(String),
) -> Turned(String) {
  let assert Ok(done) =
    decisions.turn(
      point,
      under: policy,
      key: k1(),
      record:,
      at: now,
      doing: input,
    )
  done
}

/// The host keeps the record: what it had and what the turn wrote.
fn kept(
  record: List(Entry(String)),
  done: Turned(String),
) -> List(Entry(String)) {
  list.append(record, done.entries)
}

fn kinds(entries: List(Entry(String))) -> List(String) {
  list.map(entries, fn(one) { entry.kind(one.event) })
}

fn begun(done: Turned(String)) -> occurrence.Occurrence(String) {
  let assert decisions.Begun(found) = done.record
  found
}

// -- Recommend and expect -------------------------------------------------------

pub fn recommending_writes_the_expectation_and_the_recommendation_test() {
  let point = plain() |> decisions.valid_for(duration.hours(2))
  let done = turned(point, asks(), [], t0(), recommending())
  assert kinds(done.entries) == ["expected", "recommended", "policy_applied"]
  assert list.all(done.entries, fn(one) { one.at == t0() })
  let assert occurrence.Awaiting(_) = begun(done).status
  // The validity is the record's one wake-up, and nothing has settled.
  assert done.effects == [Schedule([at(duration.hours(2))])]
}

pub fn the_same_recommendation_again_writes_nothing_test() {
  let first = turned(plain(), asks(), [], t0(), recommending())
  let again =
    turned(
      plain(),
      asks(),
      first.entries,
      at(duration.seconds(1)),
      recommending(),
    )
  assert again.entries == []
  assert again.effects == []
  assert begun(again) == begun(first)
}

pub fn an_expectation_then_a_failed_try_then_a_recommendation_test() {
  let expected = turned(plain(), asks(), [], t0(), Expecting(expectation()))
  assert kinds(expected.entries) == ["expected"]
  let assert decisions.NotBegun(_) = expected.record
  assert expected.effects == [Schedule([at(duration.hours(1))])]

  let failure = model.failure(model.Raised("provider timed out"))
  let failed =
    turned(
      plain(),
      asks(),
      expected.entries,
      at(duration.minutes(1)),
      Settling(decisions.Failed(failure)),
    )
  assert kinds(failed.entries) == ["attempt_failed"]
  assert failed.effects == []

  let record = kept(expected.entries, failed)
  let made =
    turned(
      plain(),
      asks(),
      record,
      at(duration.minutes(2)),
      Settling(decisions.Recommend(proposal())),
    )
  assert kinds(made.entries) == ["recommended", "policy_applied"]
  // The expectation's wake-up is cancelled: the occurrence has none.
  assert made.effects == [Schedule([])]
  assert list.length(begun(made).attempts) == 1
}

pub fn nothing_is_expected_under_an_empty_key_test() {
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record: [],
      at: t0(),
      doing: Settling(decisions.Abandon("gone")),
    )
    == Error(decisions.NotExpected)
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record: [],
      at: t0(),
      doing: Waking,
    )
    == Error(decisions.UnknownOccurrence)
}

pub fn another_points_record_is_refused_test() {
  let other = decisions.point("test.other", wire.text())
  let done = turned(other, asks(), [], t0(), recommending())
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record: done.entries,
      at: t0(),
      doing: recommending(),
    )
    == Error(decisions.KeyTaken(point: "test.other"))
}

// -- Release ---------------------------------------------------------------------

pub fn a_proceeding_policy_owes_the_release_test() {
  let done = turned(plain(), proceeds(), [], t0(), recommending())
  let found = begun(done)
  let assert occurrence.Accepted(final: "O DAS vence dia 20.", ..) =
    found.status
  // Nothing outside ran: the release is owed, under an id the record
  // fixes, and nothing settled yet.
  let release_key = "release:" <> key.to_string(k1())
  assert done.effects
    == [
      Release(
        release: decisions.ToRelease(
          output: "O DAS vence dia 20.",
          subject: ana,
          context: context(),
          release_key:,
        ),
        by: occurrence.ByPolicy(version: 2),
        parent: None,
      ),
    ]
  assert kinds(done.entries) == ["expected", "recommended", "policy_applied"]

  // The host performed it once and records what the tool said.
  let receipt = Ref("outbox", "1", "1")
  let ran =
    turned(
      plain(),
      proceeds(),
      done.entries,
      t0(),
      ToolRan(tool: "send_message", answer: Ok([receipt])),
    )
  assert kinds(ran.entries) == ["released"]
  assert ran.effects == [NoticeSettled]
  let assert occurrence.Released(key: released_under, ..) = begun(ran).status
  assert released_under == release_key
  assert occurrence.relied(begun(ran)) == [receipt]

  // The outcome recorded again writes nothing.
  let again =
    turned(
      plain(),
      proceeds(),
      kept(done.entries, ran),
      t0(),
      ToolRan(tool: "send_message", answer: Ok([receipt])),
    )
  assert again.entries == []
  assert again.effects == []
}

pub fn a_refused_release_ends_the_record_and_an_unsure_one_writes_nothing_test() {
  let done = turned(plain(), proceeds(), [], t0(), recommending())
  assert decisions.turn(
      plain(),
      under: proceeds(),
      key: k1(),
      record: done.entries,
      at: t0(),
      doing: ToolRan(tool: "send_message", answer: Error(Unsure("timeout"))),
    )
    == Error(decisions.ToolUnsure(reason: "timeout"))
  let refused =
    turned(
      plain(),
      proceeds(),
      done.entries,
      t0(),
      ToolRan(tool: "send_message", answer: Error(Refuse("window closed"))),
    )
  assert kinds(refused.entries) == ["refused"]
  assert begun(refused).status == occurrence.Refused(reason: "window closed")
  assert refused.effects == [NoticeSettled]
}

pub fn a_tool_outcome_with_nothing_owed_is_refused_test() {
  let done = turned(plain(), asks(), [], t0(), recommending())
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record: done.entries,
      at: t0(),
      doing: ToolRan(tool: "send_message", answer: Ok([])),
    )
    == Error(decisions.NotAwaiting)
}

pub fn waking_an_accepted_record_owes_its_release_again_test() {
  let done = turned(plain(), proceeds(), [], t0(), recommending())
  let woken =
    turned(plain(), proceeds(), done.entries, at(duration.minutes(1)), Waking)
  assert woken.entries == []
  let assert [Release(release:, ..)] = woken.effects
  assert release.release_key == "release:" <> key.to_string(k1())
}

// -- Cards and verdicts -----------------------------------------------------------

pub fn a_verdict_is_given_on_a_recorded_showing_test() {
  let done = turned(plain(), asks(), [], t0(), recommending())
  let shown =
    turned(
      plain(),
      asks(),
      done.entries,
      at(duration.minutes(1)),
      Opening(by: bia, latest: world.unchanged),
    )
  assert kinds(shown.entries) == ["opened"]
  let record = kept(done.entries, shown)
  let assert Some(ticket) =
    decisions.showing(begun(shown), by: bia, latest: world.unchanged)

  // Opened again with nothing new, the same showing: nothing is written.
  let same =
    turned(
      plain(),
      asks(),
      record,
      at(duration.minutes(2)),
      Opening(by: bia, latest: world.unchanged),
    )
  assert same.entries == []

  // A validator the policy does not ask may not look.
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record:,
      at: at(duration.minutes(2)),
      doing: Opening(by: caio, latest: world.unchanged),
    )
    == Error(decisions.NotEligible)
  // Bia's ticket is not Caio's showing.
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record:,
      at: at(duration.minutes(2)),
      doing: Deciding(ticket:, by: caio, verdict: Approve, surface: None),
    )
    == Error(decisions.NeverShown)
  // A correction needs a reason.
  assert decisions.turn(
      plain(),
      under: asks(),
      key: k1(),
      record:,
      at: at(duration.minutes(2)),
      doing: Deciding(
        ticket:,
        by: bia,
        verdict: Correct("Vence dia 20.", Reason("", None)),
        surface: None,
      ),
    )
    == Error(decisions.ReasonRequired)

  let decided =
    turned(
      plain(),
      asks(),
      record,
      at(duration.minutes(3)),
      Deciding(
        ticket:,
        by: bia,
        verdict: Approve,
        surface: vocabulary.surface("desk"),
      ),
    )
  assert kinds(decided.entries) == ["decided"]
  let assert [Release(by: occurrence.ByValidator("bia"), ..)] = decided.effects
  let assert Some(occurrence.Given(by: "bia", surface:, ..)) =
    occurrence.verdict(begun(decided))
  assert surface == vocabulary.surface("desk")
}

pub fn a_review_keeps_the_surface_it_came_through_test() {
  let sampling =
    policies.checked(
      version: 4,
      rules: [When(Always, Proceed(policy.PerCent(100), None))],
      otherwise: AnyoneHolding("operators"),
    )
  let turned = fn(record, input) {
    let done = turned(plain(), sampling, record, t0(), input)
    #(kept(record, done), done)
  }
  let #(record, _) = turned([], recommending())
  let ran = ToolRan(tool: "send_message", answer: Ok([Ref("outbox", "1", "1")]))
  let #(record, _) = turned(record, ran)
  let #(record, shown) =
    turned(record, Opening(by: bia, latest: world.unchanged))
  let assert Some(ticket) =
    decisions.showing(begun(shown), by: bia, latest: world.unchanged)
  let surface = vocabulary.surface("desk")
  let #(_, reviewed) =
    turned(record, Reviewing(ticket:, by: bia, verdict: Approve, surface:))
  let assert [entry.Entry(event: entry.Reviewed(surface: given, ..), ..)] =
    reviewed.entries
  assert given == surface
}

pub fn a_held_output_is_withdrawn_or_released_when_its_hold_ends_test() {
  let point = plain() |> decisions.with_hold(duration.seconds(5))
  let done = turned(point, asks(), [], t0(), recommending())
  let shown =
    turned(
      point,
      asks(),
      done.entries,
      t0(),
      Opening(by: bia, latest: world.unchanged),
    )
  let record = kept(done.entries, shown)
  let assert Some(ticket) =
    decisions.showing(begun(shown), by: bia, latest: world.unchanged)
  let held =
    turned(
      point,
      asks(),
      record,
      t0(),
      Deciding(ticket:, by: bia, verdict: Approve, surface: None),
    )
  let assert Some(occurrence.Given(surface: None, ..)) =
    occurrence.verdict(begun(held))
  assert held.effects == [Schedule([at(duration.seconds(5))])]
  let record = kept(record, held)

  assert decisions.turn(
      point,
      under: asks(),
      key: k1(),
      record:,
      at: at(duration.seconds(1)),
      doing: Withdrawing(by: "caio"),
    )
    == Error(decisions.NotTheDecider)

  // Woken early: nothing is due, nothing is written.
  let early = turned(point, asks(), record, at(duration.seconds(1)), Waking)
  assert early.entries == []
  assert early.effects == []

  let withdrawn =
    turned(
      point,
      asks(),
      record,
      at(duration.seconds(2)),
      Withdrawing(by: "bia"),
    )
  assert kinds(withdrawn.entries) == ["withdrawn"]
  assert withdrawn.effects == [Schedule([]), NoticeSettled]

  // Or the hold ends: the wake-up owes the release, and the tool's outcome
  // settles it.
  let due = turned(point, asks(), record, at(duration.seconds(5)), Waking)
  assert due.entries == []
  let assert [Release(..)] = due.effects
  assert decisions.turn(
      point,
      under: asks(),
      key: k1(),
      record:,
      at: at(duration.seconds(5)),
      doing: Withdrawing(by: "bia"),
    )
    == Error(decisions.NotHeld)
  let ran =
    turned(
      point,
      asks(),
      record,
      at(duration.seconds(5)),
      ToolRan(tool: "send_message", answer: Ok([])),
    )
  assert kinds(ran.entries) == ["released"]
  assert ran.effects == [Schedule([]), NoticeSettled]
}

pub fn an_undecided_record_expires_at_its_validity_test() {
  let point = plain() |> decisions.valid_for(duration.minutes(30))
  let done = turned(point, asks(), [], t0(), recommending())
  let expired =
    turned(point, asks(), done.entries, at(duration.minutes(30)), Waking)
  assert kinds(expired.entries) == ["expired"]
  assert expired.effects == [Schedule([]), NoticeSettled]
}

// -- Consulting, reports and assessments ------------------------------------------

pub fn a_consulting_policy_owes_the_consultation_test() {
  let done = turned(plain(), consults(), [], t0(), recommending())
  let assert [Consult(consultation)] = done.effects
  assert consultation.point == "compliance"
  assert consultation.occurrence == k1()
  assert consultation.subject == ana

  assert decisions.turn(
      plain(),
      under: consults(),
      key: k1(),
      record: done.entries,
      at: t0(),
      doing: Informing(from: "legal", facts: []),
    )
    == Error(decisions.NotConsulting)
  // The answer runs the policy again; consulting the same point twice asks
  // its default.
  let informed =
    turned(
      plain(),
      consults(),
      done.entries,
      t0(),
      Informing(from: "compliance", facts: []),
    )
  assert kinds(informed.entries) == ["informed", "policy_applied"]
  let assert occurrence.Awaiting(_) = begun(informed).status
}

pub fn reports_follow_a_release_and_assessments_a_settlement_test() {
  let done = turned(plain(), proceeds(), [], t0(), recommending())
  let receipt = Ref("provider.receipt", "r1", "1")
  assert decisions.turn(
      plain(),
      under: proceeds(),
      key: k1(),
      record: done.entries,
      at: t0(),
      doing: Reporting(Performed(receipt)),
    )
    == Error(decisions.NotReleased)
  let finding =
    Assessment(
      finding: Right,
      evidence: receipt,
      source: "audit",
      known_at: at(duration.hours(24)),
    )
  assert decisions.turn(
      plain(),
      under: proceeds(),
      key: k1(),
      record: done.entries,
      at: t0(),
      doing: Assessing(finding),
    )
    == Error(decisions.NotSettled)

  let ran =
    turned(
      plain(),
      proceeds(),
      done.entries,
      t0(),
      ToolRan(tool: "send_message", answer: Ok([])),
    )
  let record = kept(done.entries, ran)
  let reported =
    turned(
      plain(),
      proceeds(),
      record,
      at(duration.minutes(1)),
      Reporting(Performed(receipt)),
    )
  assert kinds(reported.entries) == ["effected"]
  assert reported.effects == []
  let assessed =
    turned(
      plain(),
      proceeds(),
      kept(record, reported),
      at(duration.hours(24)),
      Assessing(finding),
    )
  assert kinds(assessed.entries) == ["assessed"]
}

pub fn an_earlier_time_than_the_record_is_read_as_the_records_last_test() {
  let done =
    turned(plain(), asks(), [], at(duration.minutes(5)), recommending())
  let shown =
    turned(
      plain(),
      asks(),
      done.entries,
      t0(),
      Opening(by: bia, latest: world.unchanged),
    )
  let assert [opened] = shown.entries
  assert opened.at == at(duration.minutes(5))
}

// -- The desk is one host of the turn ---------------------------------------------

fn desk(
  point: decisions.Point(String, decisions.Ordinary),
  policy: Policy,
) -> decisions.Desk(String, decisions.Ordinary, memory.Tx) {
  decisions.desk(
    point,
    drives: fn(_) {
      decisions.Gated(
        name: "send_message",
        guard: fn(_, _) { Ok([]) },
        execute: fn(_, _) { Ok(Nil) },
      )
    },
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

fn stored(db: memory.Memory) -> List(Entry(String)) {
  memory.entries(db, k1())
  |> list.map(fn(one) {
    let assert Ok(decoded) = entry.from_stored(one, wire.text())
    decoded
  })
}

/// The turn's host: it keeps the entries, performs every owed release at
/// once with a tool that answers `Ok([])`, and records the outcome.
fn host(
  point: decisions.Point(String, decisions.Ordinary),
  policy: Policy,
  record: List(Entry(String)),
  now: Timestamp,
  input: Input(String),
) -> List(Entry(String)) {
  let done = turned(point, policy, record, now, input)
  let record = kept(record, done)
  case list.any(done.effects, is_release) {
    True ->
      host(
        point,
        policy,
        record,
        now,
        ToolRan(tool: "send_message", answer: Ok([])),
      )
    False -> record
  }
}

fn is_release(owed: Owed(String)) -> Bool {
  case owed {
    Release(..) -> True
    _ -> False
  }
}

pub fn the_desk_and_the_turn_keep_the_same_record_for_a_verdict_and_a_hold_test() {
  let point =
    plain()
    |> decisions.with_hold(duration.seconds(5))
    |> decisions.valid_for(duration.hours(1))
  let desk = desk(point, asks())
  let db = memory.new()
  let correction = Correct("Vence dia 20.", Reason("tone", None))

  memory.set_clock(db, t0())
  let assert Ok(_) =
    memory.transaction(db, decisions.recommend_once(
      desk,
      _,
      key: k1(),
      trigger:,
      about: ana,
      proposal: proposal(),
    ))
  memory.set_clock(db, at(duration.minutes(1)))
  let assert Ok(card) =
    memory.transaction(db, decisions.open(
      desk,
      _,
      occurrence: k1(),
      by: bia,
      latest: world.unchanged,
    ))
  memory.set_clock(db, at(duration.minutes(2)))
  let assert Ok(decisions.VerdictStands(_)) =
    memory.transaction(db, decisions.decide(desk, _, card, correction))
  memory.set_clock(db, at(duration.minutes(3)))
  let assert Ok(decisions.Woken(_)) =
    memory.transaction(db, decisions.wake(desk, _, occurrence: k1()))
  let receipt = Ref("outbox", "1", "1")
  memory.set_clock(db, at(duration.minutes(4)))
  let assert Ok(_) =
    memory.transaction(db, decisions.report(
      desk,
      _,
      occurrence: k1(),
      effect: Performed(receipt),
    ))

  let record = host(point, asks(), [], t0(), recommending())
  let record =
    host(
      point,
      asks(),
      record,
      at(duration.minutes(1)),
      Opening(by: bia, latest: world.unchanged),
    )
  let assert Ok(occurrence) = occurrence.fold(k1(), record)
  let assert Some(ticket) =
    decisions.showing(occurrence, by: bia, latest: world.unchanged)
  let record =
    host(
      point,
      asks(),
      record,
      at(duration.minutes(2)),
      Deciding(ticket:, by: bia, verdict: correction, surface: None),
    )
  let record = host(point, asks(), record, at(duration.minutes(3)), Waking)
  let record =
    host(
      point,
      asks(),
      record,
      at(duration.minutes(4)),
      Reporting(Performed(receipt)),
    )

  assert kinds(record)
    == [
      "expected", "recommended", "policy_applied", "opened", "decided", "held",
      "released", "effected",
    ]
  assert stored(db) == record
}

pub fn the_desk_and_the_turn_keep_the_same_record_for_a_failed_try_and_a_policy_release_test() {
  let desk = desk(plain(), proceeds())
  let db = memory.new()
  let failure = model.failure(model.Raised("provider timed out"))

  memory.set_clock(db, t0())
  let assert Ok(decisions.Open(_)) =
    memory.transaction(db, decisions.expect(
      desk,
      _,
      key: k1(),
      expectation: expectation(),
    ))
  memory.set_clock(db, at(duration.minutes(1)))
  let assert Ok(decisions.Tried(..)) =
    decisions.work(desk, in: memory.transaction(db, _), key: k1(), try: fn(_) {
      decisions.Failed(failure)
    })
  memory.set_clock(db, at(duration.minutes(2)))
  let assert Ok(decisions.OnceRecommended(_)) =
    memory.transaction(db, decisions.recommend_once(
      desk,
      _,
      key: k1(),
      trigger:,
      about: ana,
      proposal: proposal(),
    ))

  let record = host(plain(), proceeds(), [], t0(), Expecting(expectation()))
  let record =
    host(
      plain(),
      proceeds(),
      record,
      at(duration.minutes(1)),
      Settling(decisions.Failed(failure)),
    )
  let record =
    host(plain(), proceeds(), record, at(duration.minutes(2)), recommending())

  assert kinds(record)
    == [
      "expected", "attempt_failed", "recommended", "policy_applied", "released",
    ]
  assert stored(db) == record
}
