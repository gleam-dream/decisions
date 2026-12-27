//// Corrections, consults, holds and reviews at their edges. Each test fails
//// without the rule it states.

import decisions.{Gated}
import decisions/ending
import decisions/entry
import decisions/fact
import decisions/learning
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/policy.{
  AnyoneHolding, Ask, Consult, Never, PerCent, Proceed, Several,
  SomeoneElseHolding, When,
}
import decisions/store
import decisions/testing
import decisions/view
import decisions/vocabulary.{
  Approve, ApproveRejectOrCorrect, Correct, Manifest, Person, Reason,
  Recommendation, Ref, Reject, RuleFired, Rules, Subject, Text, Trigger,
  Validator,
}
import decisions/wire
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/held
import support/policies
import support/proposing
import support/text_desk.{at, effects, proposal}
import support/world

const ana = Validator("ana", ["finance"])

const bia = Validator("bia", ["finance"])

const caio = Validator("caio", ["finance"])

fn base_point() {
  decisions.point("probe.point", wire.text())
  |> decisions.allowing(ApproveRejectOrCorrect)
}

fn four_eyes() {
  text_desk.over(
    base_point(),
    policies.checked(1, [], Several(2, AnyoneHolding("finance"))),
  )
}

fn open(db, desk, id, who) {
  memory.transaction(db, decisions.open(
    desk,
    _,
    id,
    by: who,
    latest: world.unchanged,
  ))
}

fn decide(db, desk, card, verdict) {
  memory.transaction(db, decisions.decide(desk, _, card, verdict))
}

/// A card shown before someone else's correction cannot approve the corrected
/// output, fresh or through its ticket; the view shows the output that stands
/// and who approved it.
pub fn c1_a_stale_card_cannot_approve_a_correction_test() {
  let db = world.new().db
  let desk = four_eyes()
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  let assert Ok(ana_card) = open(db, desk, w.id, ana)
  let ticket = decisions.ticket(ana_card)
  let assert Ok(bia_card) = open(db, desk, w.id, bia)
  let assert Ok(decisions.VerdictStands(_)) =
    decide(db, desk, bia_card, Correct("999", Reason("amount", None)))
  assert decide(db, desk, ana_card, Approve) == Error(decisions.OutputChanged)
  assert memory.transaction(db, fn(tx) {
      decisions.resume(desk, tx, ticket, by: ana) |> result.replace(Nil)
    })
    == Error(decisions.OutputChanged)
  assert effects(db) == []

  // Bia's own card is not stale: her correction, sent again, stands.
  let assert Ok(decisions.VerdictStands(again)) =
    decide(db, desk, bia_card, Correct("999", Reason("amount", None)))
  let assert occurrence.Awaiting(_) = again.status

  // A fresh card shows the output that stands and who approved it.
  let assert Ok(caio_card) = open(db, desk, w.id, caio)
  let shown = view.of(caio_card, content: fn(_) { Ok("x") })
  assert shown.recommendation.output == "100"
  assert shown.standing == "999"
  assert shown.approvals
    == view.Approvals(by: ["bia"], alternatives: [
      view.Alternative(sets: ["finance"], have: 1, need: 2),
    ])
  let assert Ok(document) = view.to_json(shown, wire.text())
  let document = json.to_string(document)
  assert string.contains(document, "\"standing_output\":\"999\"")
  assert string.contains(document, "\"by\":[\"bia\"]")
  let assert Ok(decisions.VerdictStands(done)) =
    decide(db, desk, caio_card, Approve)
  let assert occurrence.Released(final: "999", ..) = done.status
}

/// A later answer that consults asks the consulted point, and a wake-up never
/// names a time already past.
pub fn c2_a_consulting_step_asks_and_wake_never_loops_test() {
  let db = world.new().db
  let asked = fn(tx, consultation: decisions.Consultation(String)) {
    world.push(tx, "consulted", consultation.point)
    Ok(Nil)
  }
  let p =
    policies.checked(
      1,
      [
        When(policy.waited(60), Proceed(Never, None)),
        When(policy.waited(30), Consult("risk")),
      ],
      AnyoneHolding("finance"),
    )
  let desk = text_desk.over(base_point(), p) |> decisions.consulting(asked)
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  at(db, 31)
  let assert Ok(decisions.Woken(c)) =
    memory.transaction(db, decisions.wake(desk, _, w.id))
  let assert occurrence.Recommended(consulting: Some("risk")) = c.status
  assert world.all(db, "consulted") == ["risk"]
  // Consulting drops the later steps: nothing is due until the answer.
  at(db, 61)
  assert memory.transaction(db, decisions.wake(desk, _, w.id))
    == Ok(decisions.NothingDue)
  let #(_, handler) = decisions.waker(desk)
  assert memory.transaction(db, handler(_, w.id)) == Ok(None)
  world.invariants_hold(world.World(..world.new(), db:), [
    testing.audit_record(desk),
  ])
}

/// Once the hold has ended by the store's clock, the decider can no longer
/// withdraw, whether or not the wake-up was delivered.
pub fn c3_withdraw_after_the_hold_ended_is_refused_test() {
  let db = world.new().db
  let desk =
    text_desk.over(
      base_point() |> decisions.with_hold(duration.minutes(5)),
      policies.checked(1, [], AnyoneHolding("finance")),
    )
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  let assert Ok(card) = open(db, desk, w.id, ana)
  let assert Ok(decisions.VerdictStands(_)) = decide(db, desk, card, Approve)
  at(db, 60)
  assert memory.transaction(db, decisions.withdraw(desk, _, w.id, by: "ana"))
    == Error(decisions.NotHeld)
  let assert Ok(decisions.Woken(released)) =
    memory.transaction(db, decisions.wake(desk, _, w.id))
  let assert occurrence.Released(..) = released.status
  assert effects(db) == ["100"]
}

/// After the validity passed, no verb shows or writes on the occurrence,
/// delivered wake-up or not.
pub fn c4_nothing_is_shown_or_written_after_the_deadline_test() {
  let db = world.new().db
  let desk =
    text_desk.over(
      base_point() |> decisions.valid_for(duration.hours(1)),
      policies.checked(1, [], AnyoneHolding("finance")),
    )
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  let assert Ok(card) = open(db, desk, w.id, ana)
  let ticket = decisions.ticket(card)
  let before = memory.entries(db, w.id)
  at(db, 90)
  assert open(db, desk, w.id, bia) |> result.replace(Nil)
    == Error(decisions.NotAwaiting)
  assert memory.transaction(db, decisions.note(desk, _, card, "late note"))
    |> result.replace(Nil)
    == Error(decisions.NotAwaiting)
  assert memory.transaction(db, decisions.expand(
      desk,
      _,
      card,
      read: "x",
      result: Ref("x", "1", "1"),
    ))
    |> result.replace(Nil)
    == Error(decisions.NotAwaiting)
  assert memory.transaction(db, fn(tx) {
      decisions.resume(desk, tx, ticket, by: ana) |> result.replace(Nil)
    })
    == Error(decisions.NotAwaiting)
  assert memory.entries(db, w.id) == before
}

/// A refused verdict is on the record with the validator, the verdict and
/// the showing it was given on.
pub fn c5_a_refusal_is_recorded_with_its_showing_test() {
  let db = world.new().db
  let refusing =
    decisions.desk(
      base_point(),
      drives: fn(_) {
        Gated(..text_desk.tool(), execute: fn(_, _) {
          Error(vocabulary.Refuse("the ledger is closed"))
        })
      },
      under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("finance"))) },
      over: memory.port(),
    )
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(refusing, _, proposal("100")))
  let assert Ok(card) = open(db, refusing, w.id, ana)
  let assert Ok(decisions.VerdictRefused(
    refusal: decisions.ToolRefused(reason: "the ledger is closed"),
    occurrence: kept,
  )) = decide(db, refusing, card, Approve)
  assert occurrence.refusals(kept)
    == [#("ana", Approve, "the ledger is closed")]
  let assert Ok(last) = list.last(kept.entries)
  let assert entry.VerdictRefused(seen:, ..) = last.event
  assert seen == decisions.ticket(card).seen
  let assert occurrence.Awaiting(_) = kept.status
  world.invariants_hold(world.World(..world.new(), db:), [
    testing.audit_record(refusing),
  ])
}

/// A card opened while the occurrence waited for a consulted point was never
/// shown as a card to decide on; `inform` takes the answer only from the
/// consulted point, with declared facts of the declared type.
pub fn c6_only_a_recorded_showing_decides_and_only_the_consulted_point_answers_test() {
  let db = world.new().db
  let risk = fact.text("risk")
  let p =
    policies.checked(
      1,
      [
        When(policy.known(risk), Ask(AnyoneHolding("finance"))),
        policy.When(policy.Always, Consult("risk")),
      ],
      policy.AnyoneHolding("nobody"),
    )
  let desk =
    text_desk.over(base_point() |> decisions.answer(risk, from: "risk"), p)
    |> decisions.consulting(fn(_, _) { Ok(Nil) })
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  // A card cannot even be opened while it waits for the consulted point.
  assert open(db, desk, w.id, ana) |> result.replace(Nil)
    == Error(decisions.NotAwaiting)
  let inform = fn(from, facts) {
    memory.transaction(db, decisions.inform(
      desk,
      _,
      occurrence: w.id,
      from:,
      facts:,
    ))
  }
  assert inform("not-risk", [fact.set(risk, "low")]) |> result.replace(Nil)
    == Error(decisions.NotConsulting)
  assert inform("risk", [#("risk", vocabulary.Number(1.0))])
    |> result.replace(Nil)
    == Error(
      decisions.InvalidFacts([
        policy.WrongKind(
          fact: "risk",
          declared: fact.TextFact,
          used: fact.NumberFact,
        ),
      ]),
    )
  assert inform("risk", [#("mood", Text("calm"))]) |> result.replace(Nil)
    == Error(decisions.InvalidFacts([policy.UndeclaredFact("mood")]))
  let assert Ok(asked) = inform("risk", [fact.set(risk, "low")])
  let assert occurrence.Awaiting(_) = asked.status
  let assert Ok(card) = open(db, desk, w.id, ana)
  let assert Ok(decisions.VerdictStands(done)) = decide(db, desk, card, Approve)
  let assert occurrence.Released(..) = done.status
}

/// Under `SomeoneElseHolding`, neither the person who asked nor a person
/// recommending their own act may approve.
pub fn c7_four_eyes_cannot_be_bypassed_with_asked_by_test() {
  let db = world.new().db
  let desk =
    text_desk.over(
      base_point(),
      policies.checked(1, [], SomeoneElseHolding("finance")),
    )
  let own =
    proposing.proposal(
      trigger: Trigger("t", "own"),
      about: Subject("company", "x"),
      context: Manifest([], "r"),
      recommending: Recommendation(
        "100",
        Person("caio"),
        vocabulary.OwnAct,
        [],
        vocabulary.no_reads,
      ),
    )
    |> proposing.asked_by("bia")
  let assert Ok(w) = memory.transaction(db, proposing.recommend(desk, _, own))
  // `open` applies the rule `decide` applies, so neither gets a card.
  assert open(db, desk, w.id, caio) |> result.replace(Nil)
    == Error(decisions.NotEligible)
  assert open(db, desk, w.id, bia) |> result.replace(Nil)
    == Error(decisions.NotEligible)
  let assert Ok(ana_card) = open(db, desk, w.id, ana)
  let assert Ok(decisions.VerdictStands(done)) =
    decide(db, desk, ana_card, Approve)
  let assert occurrence.Released(..) = done.status
}

/// Every verb reads the clock after the port's `load` returns.
pub fn c8_the_clock_is_read_after_the_lock_test() {
  let db = world.new().db
  let base = memory.port()
  let logged =
    store.Port(
      ..base,
      load: fn(tx, id) {
        world.push(tx, "calls", "load")
        base.load(tx, id)
      },
      now: fn(tx) {
        world.push(tx, "calls", "now")
        base.now(tx)
      },
    )
  let desk =
    decisions.desk(
      base_point(),
      drives: fn(_) { text_desk.tool() },
      under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("finance"))) },
      over: logged,
    )
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend_once(
      desk,
      _,
      key: "probe-1",
      proposal: proposal("100"),
    ))
  let first = fn() {
    world.all(db, "calls")
    |> list.filter(fn(call) { call == "load" || call == "now" })
  }
  let assert ["load", "now", ..] = first()
  let verbs = [
    fn(tx) {
      decisions.open(desk, tx, w.id, by: ana, latest: world.unchanged)
      |> result.replace(Nil)
    },
    fn(tx) { decisions.wake(desk, tx, w.id) |> result.replace(Nil) },
    fn(tx) { decisions.read(desk, tx, w.id) |> result.replace(Nil) },
  ]
  list.each(verbs, fn(verb) {
    world.commit(db, memory.put(_, "calls", "[]"))
    let assert Ok(Nil) = memory.transaction(db, verb)
    let assert ["load", "now", ..] = first()
  })
}

/// The checker sees a dropped policy-step wake-up and a head that disagrees
/// with its record.
pub fn c10_the_checker_sees_missing_wake_ups_and_a_wrong_head_test() {
  let db = world.new().db
  let p =
    policies.checked(
      1,
      [When(policy.waited(60), Proceed(Never, None))],
      AnyoneHolding("finance"),
    )
  let desk = text_desk.over(base_point(), p)
  let assert Ok(_) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  let assert Ok(_) =
    memory.transaction(
      db,
      testing.check(_, memory.inspection(), [testing.audit_record(desk)]),
    )
  memory.set_clock(db, timestamp.add(world.t0(), duration.hours(2)))
  let _ = memory.take_due(db)
  let assert Error([testing.Violation(invariant: "I5", ..)]) =
    memory.transaction(
      db,
      testing.check(_, memory.inspection(), [testing.audit_record(desk)]),
    )

  let db = world.new().db
  let base = memory.port()
  let wrong =
    store.Port(..base, append: fn(tx, id, head, entries) {
      base.append(tx, id, store.Head(..head, due: Some(world.t0())), entries)
    })
  let skewed =
    decisions.desk(
      base_point(),
      drives: fn(_) { text_desk.tool() },
      under: fn(_) { Ok(p) },
      over: wrong,
    )
  let assert Ok(_) =
    memory.transaction(db, proposing.recommend(skewed, _, proposal("100")))
  let assert Error([testing.Violation(invariant: "I8", ..)]) =
    memory.transaction(
      db,
      testing.check(_, memory.inspection(), [testing.audit_record(desk)]),
    )
}

/// Each judged occurrence counts once toward agreement, against what the
/// recommender proposed: an approval after a correction is not agreement, and
/// two approvals are one judgement.
pub fn c11_each_occurrence_is_judged_once_test() {
  let db = world.new().db
  let desk = four_eyes()
  let assert Ok(a) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  let assert Ok(c1) = open(db, desk, a.id, ana)
  let assert Ok(decisions.VerdictStands(_)) =
    decide(db, desk, c1, Correct("999", Reason("amount", None)))
  let assert Ok(c2) = open(db, desk, a.id, bia)
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide(db, desk, c2, Approve)
  let assert Ok(b) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("200")))
  let assert Ok(c3) = open(db, desk, b.id, ana)
  let assert Ok(decisions.VerdictStands(_)) = decide(db, desk, c3, Approve)
  let assert Ok(c4) = open(db, desk, b.id, bia)
  let assert Ok(decisions.VerdictStands(approved)) =
    decide(db, desk, c4, Approve)
  let tally = learning.total(learning.tally([corrected, approved]))
  assert #(tally.agreed, tally.judged) == #(1, 2)
}

/// One review per reviewer, never by whoever decided, asked or recommended
/// it, and only by the point's reviewers when it names them.
pub fn c12_reviews_have_an_eligibility_test() {
  let db = world.new().db
  let point = base_point() |> decisions.reviewed_by("audit")
  let desk =
    text_desk.over(
      point,
      policies.checked(
        1,
        [policy.When(policy.Always, Proceed(PerCent(100), None))],
        policy.AnyoneHolding("nobody"),
      ),
    )
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(
      desk,
      _,
      proposal("100") |> proposing.asked_by("bia"),
    ))
  let assert True = w.sampled
  let auditor = Validator("rui", ["audit"])
  assert open(db, desk, w.id, Validator("mallory", [])) |> result.replace(Nil)
    == Error(decisions.NotEligible)
  let review = fn(who, verdict) {
    memory.transaction(db, fn(tx) {
      use card <- result.try(decisions.open(
        desk,
        tx,
        w.id,
        by: who,
        latest: world.unchanged,
      ))
      decisions.review(desk, tx, card, verdict)
    })
  }
  assert review(Validator("bia", ["audit"]), Approve) |> result.replace(Nil)
    == Error(decisions.NotEligible)
  let assert Ok(reviewed) = review(auditor, Approve)
  assert occurrence.reviews(reviewed)
    == [occurrence.Given(by: "rui", verdict: Approve, surface: None)]
  assert review(auditor, Reject(Reason("again", None))) |> result.replace(Nil)
    == Error(decisions.NotEligible)
}

/// A consulted point's answer applies the policy current then, and the entry
/// records that version.
pub fn c13_inform_applies_and_records_the_current_version_test() {
  let db = world.new().db
  let risk = fact.text("risk")
  let version = fn(n) {
    policies.checked(
      n,
      [
        When(policy.known(risk), Ask(AnyoneHolding("finance"))),
        policy.When(policy.Always, Consult("risk")),
      ],
      policy.AnyoneHolding("nobody"),
    )
  }
  let point = base_point() |> decisions.answer(risk, from: "risk")
  let first =
    text_desk.over(point, version(1))
    |> decisions.consulting(fn(_, _) { Ok(Nil) })
  let second = text_desk.over(point, version(2))
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(first, _, proposal("100")))
  let assert Ok(asked) =
    memory.transaction(
      db,
      decisions.inform(second, _, occurrence: w.id, from: "risk", facts: [
        fact.set(risk, "low"),
      ]),
    )
  assert asked.policy_version == Some(2)
  assert list.map(occurrence.policy_answers(asked), fn(pair) {
      case pair.1 {
        Consult(_) -> "consult"
        _ -> "ask"
      }
    })
    == ["consult", "ask"]
}

/// The verb's refusal speaks about its own record, so a consulted desk's
/// refusal is this consult's failure. Only one that says to try again soon
/// passes as it is, and a store that was busy is then not counted as a
/// failure of the job.
pub fn a_consulted_desks_refusal_keeps_only_try_again_test() {
  let refused_with = fn(refusal) {
    let desk =
      text_desk.over(
        base_point(),
        policies.checked(
          1,
          [policy.When(policy.Always, Consult("risk"))],
          policy.AnyoneHolding("nobody"),
        ),
      )
      |> decisions.consulting(fn(_, _) { Error(decisions.DeskRefused(refusal)) })
    let assert Error(answer) =
      memory.transaction(world.new().db, proposing.recommend(
        desk,
        _,
        proposal("1"),
      ))
    answer
  }
  let busy = decisions.StoreFailed(store.Contended("lock timeout"))
  assert refused_with(busy) == busy
  assert decisions.disposition(busy) == decisions.Redeliver

  let moved_on = refused_with(decisions.NotAwaiting)
  assert moved_on
    == decisions.ConsultFailed(
      point: "risk",
      reason: decisions.describe(decisions.NotAwaiting),
    )
  assert decisions.disposition(moved_on) == decisions.Backoff
}

/// A failed consult handler, a key another point holds, the tool on the
/// release, and the reads of a cascade.
pub fn c14_interface_corrections_test() {
  let db = world.new().db
  let failing =
    text_desk.over(
      base_point(),
      policies.checked(
        1,
        [policy.When(policy.Always, Consult("risk"))],
        policy.AnyoneHolding("nobody"),
      ),
    )
    |> decisions.consulting(fn(_, _) {
      Error(decisions.ApplicationFailed("the queue is down"))
    })
  assert memory.transaction(db, proposing.recommend(failing, _, proposal("1")))
    |> result.replace(Nil)
    == Error(decisions.ConsultFailed(point: "risk", reason: "the queue is down"))

  let a =
    text_desk.over(
      base_point(),
      policies.checked(1, [], AnyoneHolding("finance")),
    )
  let b =
    text_desk.over(
      decisions.point("probe.other", wire.text()),
      policies.checked(1, [], AnyoneHolding("finance")),
    )
  let assert Ok(_) =
    memory.transaction(db, proposing.recommend_once(
      a,
      _,
      key: "k",
      proposal: proposal("1"),
    ))
  assert memory.transaction(db, proposing.recommend_once(
      b,
      _,
      key: "k",
      proposal: proposal("2"),
    ))
    |> result.replace(Nil)
    == Error(decisions.KeyTaken("probe.point"))
  assert memory.transaction(db, decisions.read(
      b,
      _,
      occurrence: proposing.key_of("k"),
    ))
    |> result.replace(Nil)
    == Error(decisions.UnknownOccurrence)

  let released =
    text_desk.over(
      base_point(),
      policies.checked(
        1,
        [policy.When(policy.Always, Proceed(Never, None))],
        policy.AnyoneHolding("nobody"),
      ),
    )
  let assert Ok(done) =
    memory.transaction(db, proposing.recommend(released, _, proposal("1")))
  let assert Ok(last) = list.last(done.entries)
  let assert entry.Released(tool: "pay", ..) = last.event

  // A stage that read and then abstained leaves no read on the
  // recommendation; its reads are in the explanation (ADR 0079).
  let sources =
    model.Sources(
      resolve: fn(_) { Error(model.failure(model.Declined("none"))) },
      read: fn(_, _) { Ok("body") },
    )
  let abstains =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("balance", "abstained")
      Error(model.failure(model.Declined("no rule")))
    })
  let answers =
    model.new(fn(_, sources: model.Sources) {
      use content <- result.map(sources.read("balance", "answered"))
      Recommendation(
        "1",
        Rules("r", "1"),
        RuleFired("r"),
        [],
        held.reads([
          model.reference(name: "balance", argument: "answered", content:),
        ]),
      )
    })
  let assert Ok(recommended) =
    model.run(model.cascade([abstains, answers]), Manifest([], "r"), sources)
  assert list.map(vocabulary.received(recommended.reads), fn(ref) { ref.id })
    == ["answered"]

  // A typed reader whose reads are observed, with an agent loop that
  // reports what it received.
  let reader = fn(_, sources: model.Sources) { sources.read("profile", "ana") }
  let agent =
    model.over_reporting(reader, fn(_profile) {
      Ok(Recommendation(
        "1",
        Rules("r", "1"),
        RuleFired("r"),
        [],
        held.reads([
          Ref("balance", "kept", "1"),
        ]),
      ))
    })
  let assert Ok(reported) = model.run(agent, Manifest([], "r"), sources)
  assert list.map(vocabulary.received(reported.reads), fn(ref) { ref.id })
    == ["ana", "kept"]

  // Under `Several`, a validator who approved may not then reject the same
  // output.
  let desk = four_eyes()
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  let assert Ok(card) = open(db, desk, w.id, ana)
  let assert Ok(decisions.VerdictStands(_)) = decide(db, desk, card, Approve)
  assert decide(db, desk, card, Reject(Reason("x", None)))
    == Error(decisions.NotEligible)
}

/// `PerCent(0)` survives storage; superseding after the deadline says the
/// deadline ended it; a held occurrence is not superseded.
pub fn c15_documented_behaviour_holds_test() {
  let p =
    policies.checked(
      1,
      [policy.When(policy.Always, Proceed(PerCent(0), None))],
      policy.AnyoneHolding("nobody"),
    )
  assert json.parse(json.to_string(policy.to_json(p)), policy.decoder())
    == Ok(p)
  assert json.parse(
      json.to_string(
        policy.to_json(policies.checked(
          1,
          [policy.When(policy.Always, Proceed(Never, None))],
          policy.AnyoneHolding("nobody"),
        )),
      ),
      policy.decoder(),
    )
    == Ok(policies.checked(
      1,
      [policy.When(policy.Always, Proceed(Never, None))],
      policy.AnyoneHolding("nobody"),
    ))

  let db = world.new().db
  let point =
    base_point()
    |> decisions.valid_for(duration.hours(1))
    |> decisions.superseded_by("new")
  let desk =
    text_desk.over(point, policies.checked(1, [], AnyoneHolding("finance")))
  let assert Ok(_) =
    memory.transaction(db, proposing.recommend(desk, _, proposal("100")))
  at(db, 600)
  let assert Ok(decisions.Supersession(expired: [e], ..)) =
    memory.transaction(db, decisions.happened(
      desk,
      _,
      "new",
      about: Subject("company", "x"),
    ))
  assert e.status == occurrence.Expired(ending.DeadlinePassed)

  let db = world.new().db
  let holding =
    text_desk.over(
      base_point()
        |> decisions.with_hold(duration.minutes(5))
        |> decisions.superseded_by("new"),
      policies.checked(
        1,
        [policy.When(policy.Always, Proceed(Never, None))],
        policy.AnyoneHolding("nobody"),
      ),
    )
  let assert Ok(held) =
    memory.transaction(db, proposing.recommend(holding, _, proposal("100")))
  let assert occurrence.Held(..) = held.status
  // A held occurrence has released nothing, so a newer event supersedes it.
  let assert Ok(decisions.Supersession(
    expired: [superseded],
    not_begun: [],
    unreadable: [],
    corrupt: [],
  )) =
    memory.transaction(db, decisions.happened(
      holding,
      _,
      "new",
      about: Subject("company", "x"),
    ))
  assert superseded.status == occurrence.Expired(ending.Superseded("new"))
}
