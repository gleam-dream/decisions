//// A verdict the gated tool refuses is kept in the transaction that gave
//// it, over the process-safe store.

import decisions.{ToolRefused, VerdictRefused, VerdictStands}
import decisions/entry
import decisions/occurrence
import decisions/vocabulary.{Approve, Refuse, Rules}
import decisions_otp/store.{type Tx}
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import support/lab

/// `lab.desk`, whose release check writes a row and then refuses.
fn refusing(name: String) -> decisions.Desk(String, decisions.Ordinary, Tx) {
  let desk = lab.desk(lab.point(name, None), lab.asking("finance"))
  use tx, _ <- decisions.checking(desk)
  store.add(tx, name, "written before the refusal")
  Error(Refuse("the ledger is closed"))
}

fn made(s: store.Store, name: String) -> decisions.Key {
  let desk = lab.desk(lab.point(name, None), lab.asking("finance"))
  let assert Ok(made) =
    store.transaction(s, lab.recommend(
      desk,
      _,
      name,
      about: lab.ana,
      output: "80",
      by: Rules("r", "1"),
      score: 0.5,
    ))
  made.id
}

/// The commit keeps the application's earlier row and the refused verdict;
/// only the release's row is undone. Given again on the same card, nothing is
/// appended.
pub fn a_refused_verdict_commits_with_the_hosts_earlier_rows_test() {
  let s = lab.start()
  let desk = refusing("ledger")
  let id = made(s, "ledger")
  let assert Ok(#(card, VerdictRefused(refusal:, occurrence: once))) =
    store.transaction(s, fn(tx) {
      store.add(tx, "requests", "before the verdict")
      let assert Ok(card) =
        decisions.open(desk, tx, occurrence: id, by: lab.bia, latest: fn(ref) {
          ref.revision
        })
      let assert Ok(answer) = decisions.decide(desk, tx, card, Approve)
      Ok(#(card, answer))
    })
  assert refusal == ToolRefused("the ledger is closed")
  assert lab.within(s, store.count(_, "ledger")) == 0
  assert lab.within(s, store.count(_, "requests")) == 1
  let assert [#("bia", Approve, "the ledger is closed")] =
    occurrence.refusals(once)
  assert list.length(store.entries(s, id)) == list.length(once.entries)
  let assert Ok(VerdictRefused(occurrence: twice, ..)) =
    store.transaction(s, decisions.decide(desk, _, card, Approve))
  assert twice.entries == once.entries
}

/// Undoing the release's rows does not give the record's lock back: a second
/// verdict waits until the first transaction commits its refusal.
pub fn no_verdict_comes_between_a_refusal_and_its_record_test() {
  let s = lab.start()
  let id = made(s, "ledger")
  let second = process.new_subject()
  let assert Ok(VerdictRefused(..)) =
    store.transaction(s, fn(tx) {
      let answer =
        lab.open_and_decide(refusing("ledger"), tx, id, lab.bia, Approve)
      process.spawn(fn() {
        let desk = lab.desk(lab.point("ledger", None), lab.asking("finance"))
        process.send(
          second,
          store.transaction(s, lab.open_and_decide(
            desk,
            _,
            id,
            lab.felipe,
            Approve,
          )),
        )
      })
      assert lab.wait_until(fn() { store.blocked(s) }, within: 5000)
      answer
    })
  let assert Ok(Ok(VerdictStands(released))) = process.receive(second, 5000)
  assert list.map(released.entries, fn(e) { entry.kind(e.event) })
    |> list.drop(3)
    == ["opened", "verdict_refused", "opened", "decided", "released"]
}
