//// Transactions that admit, revise and close one bundle over the
//// process-safe store run one after the other on the plan's lock: two
//// admissions never take an item the plan does not list, a close sees
//// every revision made before it, and a revision after a close is
//// refused. A plan's close and its last item's verdict meet in either
//// order and the plan is released once. Reading the bundle takes no lock:
//// a transaction holding a member's or the plan's lock does not block it.

import decisions.{type BundleDesk, type Desk, Gated}
import decisions/occurrence
import decisions/vocabulary.{
  type Item, Approve, Manifest, Recommendation, RuleFired, Subject, Trigger,
}
import decisions_otp/store.{type Tx}
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/result
import support/lab

fn proposal(output: a) -> decisions.Proposal(a) {
  decisions.proposal(
    trigger: Trigger(kind: "report", id: "report-7"),
    about: Subject("employee", "ana"),
    context: Manifest(refs: [], renderer: "expense-1"),
    recommending: Recommendation(
      output:,
      by: vocabulary.Rules("reader", "1"),
      explanation: RuleFired("lines"),
      signals: [],
      reads: [],
    ),
  )
}

fn report() -> vocabulary.Bundle {
  let assert Ok(report) = vocabulary.bundle(key: "report-7")
  report
}

fn lines() -> Desk(String, Tx) {
  lab.desk(lab.point("bundle.lines", None), lab.asking("finance"))
}

fn reports() -> BundleDesk(List(Item), Tx) {
  decisions.bundle_desk(
    decisions.bundle_point("bundle.report"),
    members: [decisions.member_point(lines())],
    drives: fn(_) {
      Gated(name: "reports", guard: fn(_, _) { Ok([]) }, execute: fn(tx, _) {
        store.put(tx, "payouts", "report-7", "paid")
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(lab.asking("finance")) },
    over: store.port(),
  )
}

/// The report's plan, listing `a` and `b`, and its line `a`.
fn admit(s: store.Store) -> Nil {
  let assert Ok(_) =
    store.transaction(s, fn(tx) {
      use _ <- result.try(decisions.propose_bundle(
        reports(),
        tx,
        key: "report-7",
        proposal: proposal([item("a"), item("b")]),
      ))
      member(tx, "a")
    })
  Nil
}

fn member(tx: Tx, name: String) {
  decisions.recommend_member(
    lines(),
    tx,
    of: report(),
    item: item(name),
    proposal: proposal(name),
  )
}

fn card(tx: Tx) -> Result(decisions.PlanCard, decisions.Refusal) {
  decisions.open_plan(
    reports(),
    tx,
    bundle: "report-7",
    by: lab.bia,
    latest: fn(ref) { ref.revision },
  )
}

fn move(tx: Tx) {
  use card <- result.try(card(tx))
  decisions.revise(
    reports(),
    tx,
    card,
    decisions.Move(item("b"), at: decisions.Before(item("a"))),
  )
}

fn close(tx: Tx) {
  use card <- result.try(card(tx))
  decisions.close(reports(), tx, card, decisions.ApprovePlan)
}

fn decide(tx: Tx, id: String) {
  lab.open_and_decide(lines(), tx, id, lab.felipe, Approve)
}

/// Run `body` in a transaction that stays open until the returned gate
/// is sent `Nil`; its outcome arrives on `ended`.
fn held(
  s: store.Store,
  body: fn(Tx) -> Result(a, decisions.Refusal),
  ended: process.Subject(Result(a, decisions.Refusal)),
) -> process.Subject(Nil) {
  let holding = process.new_subject()
  process.spawn(fn() {
    let gate = process.new_subject()
    let box = process.new_subject()
    let _ =
      store.transaction(s, fn(tx) {
        let outcome = body(tx)
        process.send(box, outcome)
        process.send(holding, gate)
        let _ = process.receive(gate, 5000)
        outcome |> result.replace(Nil)
      })
    let assert Ok(outcome) = process.receive(box, 0)
    process.send(ended, outcome)
  })
  let assert Ok(gate) = process.receive(holding, 5000)
  gate
}

/// Run `body` in a transaction of its own, in another process, and
/// return once that process is blocked waiting for a store lock, which
/// the caller's held transaction holds. It fails the test when the
/// contender is not seen waiting within five seconds.
fn alone(
  s: store.Store,
  body: fn(Tx) -> Result(a, decisions.Refusal),
) -> process.Subject(Result(a, decisions.Refusal)) {
  let reply = process.new_subject()
  let pid =
    process.spawn(fn() { process.send(reply, store.transaction(s, body)) })
  let assert True = lab.wait_until(fn() { waiting_for_lock(pid) }, within: 5000)
  reply
}

@external(erlang, "probe_ffi", "waiting_for_lock")
fn waiting_for_lock(pid: process.Pid) -> Bool

fn payouts(s: store.Store) -> Int {
  store.transaction(s, fn(tx) { Ok(store.get(tx, "payouts", "report-7")) })
  |> result.map(fn(found) {
    case found {
      Ok(_) -> 1
      Error(Nil) -> 0
    }
  })
  |> result.unwrap(0)
}

pub fn concurrent_admissions_take_only_listed_items_test() {
  let s = lab.start()
  admit(s)
  let ended = process.new_subject()
  // The first transaction admits line b and stays open.
  let gate = held(s, member(_, "b"), ended)
  // The second admits b and c while the first is open.
  let second =
    alone(s, fn(tx) {
      use _ <- result.try(member(tx, "b"))
      member(tx, "c")
    })
  // The second is waiting for the plan's lock, which the first holds.
  assert process.receive(second, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  // Then it finds b and is refused c, which the plan does not list, so
  // its whole transaction is refused.
  let assert Ok(Error(decisions.BadBundle("report-7", decisions.NotListed("c")))) =
    process.receive(second, 5000)
  let assert Ok(read) =
    store.transaction(s, decisions.read_bundle(reports(), _, bundle: "report-7"))
  assert list.length(read.members) == 2
}

pub fn a_close_waits_for_a_revision_and_approves_it_test() {
  let s = lab.start()
  admit(s)
  let ended = process.new_subject()
  let gate = held(s, move, ended)
  let closing = alone(s, close)
  // The close is waiting for the plan's lock, which the revision holds.
  assert process.receive(closing, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  let assert Ok(Ok(closed)) = process.receive(closing, 5000)
  assert list.map(occurrence.standing(closed).0, vocabulary.item_name)
    == ["b", "a"]
}

pub fn a_revision_waits_for_a_close_and_is_refused_test() {
  let s = lab.start()
  admit(s)
  let ended = process.new_subject()
  // The validator opened the plan before it was closed.
  let assert Ok(opened) = store.transaction(s, card)
  let gate = held(s, close, ended)
  let revising =
    alone(s, fn(tx) {
      decisions.revise(
        reports(),
        tx,
        opened,
        decisions.Move(item("b"), at: decisions.Before(item("a"))),
      )
    })
  // The revision is waiting for the plan's lock, which the close holds.
  assert process.receive(revising, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  let assert Ok(Error(decisions.BadBundle("report-7", decisions.Closed))) =
    process.receive(revising, 5000)
}

/// The last item's verdict is in flight when the plan is closed: the
/// close waits for the item's lock, then sees it decided and releases the
/// plan, once.
pub fn a_close_meets_the_last_verdict_and_releases_once_test() {
  let s = lab.start()
  admit(s)
  let assert Ok(_) = store.transaction(s, member(_, "b"))
  let assert Ok(_) = store.transaction(s, decide(_, "report-7/a"))
  let ended = process.new_subject()
  let gate = held(s, decide(_, "report-7/b"), ended)
  let closing = alone(s, close)
  assert process.receive(closing, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  let assert Ok(Ok(closed)) = process.receive(closing, 5000)
  assert occurrence.status_name(closed.status) == "released"
  // The follower of the last verdict finds the plan released.
  let assert Ok(Nil) =
    store.transaction(s, decisions.follower(reports())(_, "report-7/b"))
  assert payouts(s) == 1
}

/// A transaction holds a member's lock, deciding it, and another the
/// plan's lock, revising it: reading the bundle and its diff waits for
/// neither.
pub fn reading_a_bundle_takes_no_lock_test() {
  let s = lab.start()
  admit(s)
  let decided = process.new_subject()
  let member_gate = held(s, decide(_, "report-7/a"), decided)
  let revised = process.new_subject()
  let plan_gate = held(s, move, revised)
  let reader = process.new_subject()
  process.spawn(fn() {
    process.send(
      reader,
      store.transaction(s, decisions.diff(reports(), _, bundle: "report-7")),
    )
  })
  // Both writers are still open; the read has already finished, and sees
  // what is committed: line a open, line b not arrived, the plan as
  // proposed.
  let assert Ok(Ok(changes)) = process.receive(reader, 2000)
  assert changes
    == [
      decisions.Change(item("a"), decisions.Proposed, decisions.Open),
      decisions.Change(item("b"), decisions.Proposed, decisions.NotArrived),
    ]
  process.send(member_gate, Nil)
  process.send(plan_gate, Nil)
  let assert Ok(Ok(_)) = process.receive(decided, 5000)
  let assert Ok(Ok(_)) = process.receive(revised, 5000)
}

/// A bundle item from a name the test knows holds no slash.
fn item(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}
