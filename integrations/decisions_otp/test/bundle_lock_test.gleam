//// Transactions that grow or close one bundle over the process-safe store
//// run one after the other: concurrent admissions never take an item the
//// composition does not list, a close sees every member added before it,
//// and an addition after a close is refused.

import decisions.{type Composition, type Desk, Gated}
import decisions/occurrence
import decisions/vocabulary.{
  Manifest, Recommendation, RuleFired, Subject, Trigger,
}
import decisions_otp/store.{type Tx}
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/result
import support/lab

fn member(item: String) -> decisions.Proposal(String) {
  decisions.proposal(
    trigger: Trigger(kind: "report", id: item),
    about: Subject("employee", "ana"),
    context: Manifest(refs: [], renderer: "expense-1"),
    recommending: Recommendation(
      output: item,
      by: vocabulary.Rules("reader", "1"),
      explanation: RuleFired("one line"),
      signals: [],
      reads: [],
    ),
  )
}

fn report() -> vocabulary.Bundle {
  let assert Ok(report) = vocabulary.bundle(key: "report-7", size: 2)
  report
}

fn composing() -> Desk(Composition, Tx) {
  decisions.desk(
    decisions.composition_point("bundle.report"),
    drives: fn(_) {
      Gated(name: "reports", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(lab.asking("finance")) },
    over: store.port(),
  )
}

fn lines() -> Desk(String, Tx) {
  lab.desk(lab.point("bundle.lines", None), lab.asking("finance"))
}

/// The report's composition, listing `a` and `b`, and its line `a`.
fn admit(s: store.Store) -> Nil {
  let assert Ok(composed) = decisions.compose([item("a"), item("b")])
  let assert Ok(_) =
    store.transaction(s, fn(tx) {
      use _ <- result.try(decisions.recommend_composition(
        composing(),
        tx,
        bundle: "report-7",
        proposal: decisions.proposal(
          trigger: Trigger(kind: "report", id: "report-7"),
          about: Subject("employee", "ana"),
          context: Manifest(refs: [], renderer: "expense-1"),
          recommending: Recommendation(
            output: composed,
            by: vocabulary.Rules("reader", "1"),
            explanation: RuleFired("lines"),
            signals: [],
            reads: [],
          ),
        ),
      ))
      decisions.recommend_member(
        lines(),
        tx,
        of: report(),
        item: item("a"),
        proposal: member("a"),
      )
    })
  Nil
}

fn card(tx: Tx) -> Result(decisions.Card(Composition), decisions.Refusal) {
  decisions.open(
    composing(),
    tx,
    occurrence: decisions.composition_key("report-7"),
    by: lab.bia,
    latest: fn(ref) { ref.revision },
  )
}

fn add(tx: Tx, name: String) {
  use card <- result.try(card(tx))
  decisions.add_member(
    lines(),
    tx,
    to: card,
    composed_at: composing(),
    item: item(name),
    output: name,
    signals: [],
  )
}

fn close(tx: Tx) {
  use card <- result.try(card(tx))
  decisions.close_bundle(composing(), tx, card)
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

pub fn concurrent_admissions_take_only_listed_items_test() {
  let s = lab.start()
  admit(s)
  let ended = process.new_subject()
  // The first transaction admits line b and stays open.
  let gate =
    held(
      s,
      decisions.recommend_member(
        lines(),
        _,
        of: report(),
        item: item("b"),
        proposal: member("b"),
      ),
      ended,
    )
  // The second admits b and c while the first is open.
  let second =
    alone(s, fn(tx) {
      use _ <- result.try(decisions.recommend_member(
        lines(),
        tx,
        of: report(),
        item: item("b"),
        proposal: member("b"),
      ))
      decisions.recommend_member(
        lines(),
        tx,
        of: report(),
        item: item("c"),
        proposal: member("c"),
      )
    })
  // The second is waiting for the bundle's lock, which the first holds.
  assert process.receive(second, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  // Then it finds b and is refused c, which the composition does not
  // list, so its whole transaction is refused.
  let assert Ok(Error(decisions.BadBundle("report-7", decisions.NotListed("c")))) =
    process.receive(second, 5000)
  let assert Ok(found) =
    store.transaction(s, decisions.members(lines(), _, bundle: "report-7"))
  assert list.length(found.members) == 2
}

pub fn a_close_waits_for_an_addition_and_lists_it_test() {
  let s = lab.start()
  admit(s)
  let ended = process.new_subject()
  let gate = held(s, add(_, "extra"), ended)
  let closing = alone(s, close)
  // The close is waiting for the composition's lock, which the addition
  // holds.
  assert process.receive(closing, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  let assert Ok(Ok(closed)) = process.receive(closing, 5000)
  assert list.map(
      decisions.composition_items(occurrence.standing(closed).0),
      vocabulary.item_name,
    )
    == ["a", "b", "extra"]
}

pub fn an_addition_waits_for_a_close_and_is_refused_test() {
  let s = lab.start()
  admit(s)
  let ended = process.new_subject()
  // The validator opened the composition before it was closed.
  let assert Ok(opened) = store.transaction(s, card)
  let gate = held(s, close, ended)
  let adding =
    alone(
      s,
      decisions.add_member(
        lines(),
        _,
        to: opened,
        composed_at: composing(),
        item: item("extra"),
        output: "extra",
        signals: [],
      ),
    )
  // The addition is waiting for the composition's lock, which the close
  // holds.
  assert process.receive(adding, 0) == Error(Nil)
  process.send(gate, Nil)
  let assert Ok(Ok(_)) = process.receive(ended, 5000)
  let assert Ok(Error(decisions.BadBundle("report-7", decisions.Closed))) =
    process.receive(adding, 5000)
}

/// A bundle item from a name the test knows holds no slash.
fn item(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}
