//// Use case 22: a bundle whose items run individually. An expense report
//// is one bundle at a bundle desk: each line is paid through its own
//// point's tool when it is approved, and the report's payout runs once,
//// after every line has settled. A bundle may span points, and an item
//// that never arrives can be dropped so the bundle completes.

import decisions.{
  type BundleDesk, type Desk, Gated, Kept, NotArrived, Open, Proposed, Removed,
}
import decisions/memory.{type Tx}
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/testing
import decisions/vocabulary.{
  type Item, Approve, Manifest, Reason, Recommendation, Reject, RuleFired, Rules,
  Trigger,
}
import decisions/wire
import gleam/list
import gleam/option.{None}
import gleam/result
import support/policies
import support/world.{type World}

fn ask(set: String) -> policy.Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding(set))
}

fn line_desk(name: String, table: String) -> Desk(String, Tx) {
  decisions.desk(
    decisions.point(name, wire.text()),
    drives: fn(_) {
      Gated(name: table, guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
        Ok(world.push(tx, table, decisions.output(released)))
      })
    },
    under: fn(_) { Ok(ask("finance")) },
    over: memory.port(),
  )
}

fn lines() -> Desk(String, Tx) {
  line_desk("expense.line", "paid")
}

fn receipts() -> Desk(String, Tx) {
  line_desk("expense.receipt", "filed")
}

fn reports() -> BundleDesk(List(Item), Tx) {
  decisions.bundle_desk(
    decisions.bundle_point("expense.report"),
    members: [
      decisions.member_point(lines()),
      decisions.member_point(receipts()),
    ],
    drives: fn(_) {
      Gated(
        name: "payouts",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          world.bump(tx, "payouts")
          list.each(decisions.output(released), fn(item) {
            world.push(tx, "paid out", vocabulary.item_name(item))
          })
          Ok(Nil)
        },
      )
    },
    under: fn(_) { Ok(ask("managers")) },
    over: memory.port(),
  )
}

fn named(name: String) -> Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn recommending(output: a) -> decisions.Proposal(a) {
  decisions.proposal(
    trigger: Trigger(kind: "report", id: "r-7"),
    about: world.ana,
    context: Manifest(refs: [], renderer: "report-1"),
    recommending: Recommendation(
      output:,
      by: Rules("expenses", "1"),
      explanation: RuleFired("report"),
      signals: [],
      reads: [],
    ),
  )
}

fn propose(w: World, key: String, items: List(String)) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, decisions.propose_bundle(
      reports(),
      _,
      key:,
      proposal: recommending(list.map(items, named)),
    ))
  Nil
}

fn member(
  w: World,
  desk: Desk(String, Tx),
  key: String,
  item: String,
  output: String,
) -> Result(occurrence.Occurrence(String), decisions.Refusal) {
  let assert Ok(bundle) = vocabulary.bundle(key:)
  world.in_tx(w, decisions.recommend_member(
    desk,
    _,
    of: bundle,
    item: named(item),
    proposal: recommending(output),
  ))
}

fn decide(
  w: World,
  desk: Desk(String, Tx),
  id: String,
  verdict: vocabulary.Verdict(String),
) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, world.open_and_decide(desk, _, id, world.bia, verdict))
  Nil
}

fn with_card(
  w: World,
  key: String,
  body: fn(Tx, decisions.PlanCard) -> Result(a, decisions.Refusal),
) -> Result(a, decisions.Refusal) {
  world.in_tx(w, fn(tx) {
    use card <- result.try(decisions.open_plan(
      reports(),
      tx,
      bundle: key,
      by: world.dora,
      latest: world.unchanged,
    ))
    body(tx, card)
  })
}

fn close(
  w: World,
  key: String,
  verdict: decisions.PlanVerdict,
) -> Result(occurrence.Occurrence(List(Item)), decisions.Refusal) {
  with_card(w, key, fn(tx, card) {
    decisions.close(reports(), tx, card, verdict)
  })
}

fn follow(w: World) -> Nil {
  let done = world.count(w.outside, "delivered")
  list.drop(memory.notices(w.db), done)
  |> list.each(fn(notice) {
    let assert Ok(Nil) =
      world.in_tx(w, decisions.follower(reports())(_, notice.occurrence))
    world.commit(w.outside, world.bump(_, "delivered"))
  })
}

fn payouts(w: World) -> Int {
  world.count(w.db, "payouts")
}

fn audits() -> List(testing.Audit(Tx)) {
  [
    testing.audit_plan(reports()),
    testing.audit_record(lines()),
    testing.audit_record(receipts()),
  ]
}

/// Worked example 2: an expense report. Each line is paid when it is
/// approved; the report is approved before the last line settles, and its
/// payout runs once, after it, with the lines that were paid.
pub fn an_expense_report_pays_each_line_then_the_report_once_test() {
  let w = world.new()
  propose(w, "report-7", ["l1", "l2", "l3"])
  let assert Ok(_) = member(w, lines(), "report-7", "l1", "taxi 30")
  let assert Ok(_) = member(w, lines(), "report-7", "l2", "dinner 90")
  let assert Ok(_) = member(w, lines(), "report-7", "l3", "hotel 200")
  decide(w, lines(), "report-7/l1", Approve)
  // The line is paid at once, as its own release.
  assert world.all(w.db, "paid") == ["taxi 30"]
  decide(w, lines(), "report-7/l2", Reject(Reason("personal", None)))
  let assert Ok(approved) = close(w, "report-7", decisions.ApprovePlan)
  assert occurrence.status_name(approved.status) == "accepted"
  follow(w)
  assert payouts(w) == 0
  decide(w, lines(), "report-7/l3", Approve)
  follow(w)
  follow(w)
  assert payouts(w) == 1
  assert world.all(w.db, "paid out") == ["l1", "l3"]
  assert world.all(w.db, "paid") == ["taxi 30", "hotel 200"]
  let assert Ok(changes) =
    world.in_tx(w, decisions.diff(reports(), _, bundle: "report-7"))
  assert changes
    == [
      decisions.Change(named("l1"), Proposed, Kept),
      decisions.Change(named("l3"), Proposed, Kept),
      decisions.Change(named("l2"), Proposed, Removed),
    ]
  world.invariants_hold(w, audits())
}

/// Worked example 3: a bundle across two points, each member under its
/// own point's policy and tool.
pub fn a_bundle_spans_two_points_test() {
  let w = world.new()
  propose(w, "report-8", ["line", "receipt"])
  let assert Ok(_) = member(w, lines(), "report-8", "line", "taxi 30")
  let assert Ok(_) = member(w, receipts(), "report-8", "receipt", "scan.pdf")
  let assert Ok(read) =
    world.in_tx(w, decisions.read_bundle(reports(), _, bundle: "report-8"))
  assert list.map(read.members, fn(m) { #(m.occurrence, m.point) })
    == [
      #("report-8/line", "expense.line"),
      #("report-8/receipt", "expense.receipt"),
    ]
  assert list.map(read.changes, fn(change) { change.outcome }) == [Open, Open]
  let assert Ok(_) = close(w, "report-8", decisions.ApprovePlan)
  decide(w, lines(), "report-8/line", Approve)
  decide(w, receipts(), "report-8/receipt", Approve)
  follow(w)
  assert payouts(w) == 1
  assert world.all(w.db, "filed") == ["scan.pdf"]
  world.invariants_hold(w, audits())
}

/// Worked example 5: an item that never arrives. The worker admitting the
/// receipt fails for good; Dora drops it, and the report completes. An
/// item that has arrived is rejected instead.
pub fn an_item_that_never_arrives_is_dropped_test() {
  let w = world.new()
  propose(w, "report-9", ["line", "receipt"])
  let assert Ok(_) = member(w, lines(), "report-9", "line", "taxi 30")
  let assert Ok(_) =
    world.in_tx(w, decisions.record_failure(
      receipts(),
      _,
      key: "report-9/receipt",
      trigger: Trigger(kind: "report", id: "r-9"),
      about: world.ana,
      failure: model.Declined("the scan is unreadable"),
    ))
  decide(w, lines(), "report-9/line", Approve)
  follow(w)
  assert payouts(w) == 0
  assert with_card(w, "report-9", fn(tx, card) {
      decisions.revise(reports(), tx, card, decisions.DropItem(named("line")))
    })
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "report-9",
      fault: decisions.Arrived("line"),
    ))
  let assert Ok(_) =
    with_card(w, "report-9", fn(tx, card) {
      decisions.revise(
        reports(),
        tx,
        card,
        decisions.DropItem(named("receipt")),
      )
    })
  let assert Ok(closed) = close(w, "report-9", decisions.ApprovePlan)
  assert occurrence.status_name(closed.status) == "released"
  assert world.all(w.db, "paid out") == ["line"]
  // A dropped item is not listed any more.
  assert member(w, receipts(), "report-9", "receipt", "scan.pdf")
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "report-9",
      fault: decisions.NotListed("receipt"),
    ))
  let assert Ok(changes) =
    world.in_tx(w, decisions.diff(reports(), _, bundle: "report-9"))
  assert changes
    == [
      decisions.Change(named("line"), Proposed, Kept),
      decisions.Change(named("receipt"), Proposed, decisions.Dropped),
    ]
  world.invariants_hold(w, audits())
}

/// A member is admitted only while its plan lists it; before the plan, it
/// waits for it.
pub fn a_member_needs_its_plan_to_list_it_test() {
  let w = world.new()
  let no_plan = member(w, lines(), "report-11", "l1", "taxi 30")
  assert no_plan
    |> result.replace(Nil)
    == Error(decisions.BadBundle(bundle: "report-11", fault: decisions.NoPlan))
  let assert Error(refusal) = no_plan
  assert decisions.disposition(refusal) == decisions.Retry
  propose(w, "report-11", ["l1"])
  assert member(w, lines(), "report-11", "l9", "taxi 30")
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "report-11",
      fault: decisions.NotListed("l9"),
    ))
  let assert Ok(first) = member(w, lines(), "report-11", "l1", "taxi 30")
  let rows = memory.entries(w.db, "report-11/l1")
  // Delivered again, it is found and nothing is written.
  let assert Ok(again) = member(w, lines(), "report-11", "l1", "taxi 30")
  assert again.id == first.id
  assert memory.entries(w.db, "report-11/l1") == rows
  let assert Ok(read) =
    world.in_tx(w, decisions.read_bundle(reports(), _, bundle: "report-11"))
  assert list.map(read.changes, fn(change) { change.outcome }) == [Open]
}

/// The report rejected outright: the paid line stands, the open one ends
/// with `BundleEnded`, a line that never arrived is refused afterwards,
/// and the report is never paid out.
pub fn a_rejected_report_keeps_what_was_paid_test() {
  let w = world.new()
  propose(w, "report-12", ["l1", "l2", "l3"])
  let assert Ok(_) = member(w, lines(), "report-12", "l1", "taxi 30")
  let assert Ok(_) = member(w, lines(), "report-12", "l2", "dinner 90")
  decide(w, lines(), "report-12/l1", Approve)
  let assert Ok(rejected) =
    close(w, "report-12", decisions.RejectPlan(Reason("duplicate", None)))
  assert occurrence.status_name(rejected.status) == "rejected"
  let assert occurrence.Released(..) =
    world.read(w, lines(), "report-12/l1").status
  let assert occurrence.Expired(cause: vocabulary.BundleEnded) =
    world.read(w, lines(), "report-12/l2").status
  assert member(w, lines(), "report-12", "l3", "hotel")
    |> result.replace(Nil)
    == Error(decisions.BadBundle(bundle: "report-12", fault: decisions.Closed))
  follow(w)
  assert payouts(w) == 0
  let assert Ok(changes) =
    world.in_tx(w, decisions.diff(reports(), _, bundle: "report-12"))
  assert list.map(changes, fn(change) { change.outcome })
    == [Kept, decisions.Ended, NotArrived]
  world.invariants_hold(w, audits())
}

/// An item added to a bundle desk's plan is admitted at its member point,
/// as the validator's own act; a point the desk does not declare is
/// refused.
pub fn a_member_added_to_a_bundle_desk_test() {
  let w = world.new()
  propose(w, "report-13", ["l1"])
  let assert Ok(_) =
    with_card(w, "report-13", fn(tx, card) {
      decisions.revise(
        reports(),
        tx,
        card,
        decisions.Add(
          named("l2"),
          at: decisions.AtEnd,
          output: decisions.member_addition(
            at: lines(),
            output: "parking 10",
            signals: [],
          ),
        ),
      )
    })
  let added = world.read(w, lines(), "report-13/l2")
  assert added.recommendation.by == vocabulary.Person("dora")
  let elsewhere = line_desk("expense.other", "other")
  assert with_card(w, "report-13", fn(tx, card) {
      decisions.revise(
        reports(),
        tx,
        card,
        decisions.Add(
          named("l3"),
          at: decisions.AtEnd,
          output: decisions.member_addition(
            at: elsewhere,
            output: "x",
            signals: [],
          ),
        ),
      )
    })
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "report-13",
      fault: decisions.NotAMember("expense.other"),
    ))
  world.invariants_hold(w, audits())
}
