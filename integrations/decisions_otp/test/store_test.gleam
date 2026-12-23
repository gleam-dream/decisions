//// The process-safe store's own guarantees beyond the conformance suite:
//// lock waits that end, deadlocks refused, savepoints, restart, rows.

import decisions
import decisions/fact
import decisions/policy.{SomeoneElseHolding}
import decisions/store as port_types
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions_otp/store
import gleam/erlang/process
import gleam/int
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/lab
import support/policies

pub fn a_lock_wait_longer_than_the_timeout_is_refused_test() {
  lab.quiet()
  let assert Ok(lock_timeout) = port_types.lock_timeout(milliseconds: 50)
  let assert Ok(s) =
    store.start(store.Config(..store.defaults(), lock_timeout:))
  let holding = process.new_subject()
  let holder =
    process.spawn_unlinked(fn() {
      store.transaction(s, fn(tx) {
        let assert Ok(Nil) = store.lock(tx, "row")
        process.send(holding, Nil)
        process.sleep_forever()
        Ok(Nil)
      })
    })
  let assert Ok(Nil) = process.receive(holding, 1000)
  let refused = store.transaction(s, fn(tx) { store.lock(tx, "row") })
  let assert Error(port_types.Contended(reason)) = refused
  assert string.starts_with(reason, "lock wait")
  // The holder dies: its lock goes with it.
  lab.kill(holder)
  assert store.transaction(s, fn(tx) { store.lock(tx, "row") }) == Ok(Nil)
}

pub fn a_wait_that_would_deadlock_is_refused_at_once_test() {
  let s = lab.start()
  let first_holds = process.new_subject()
  let second_holds = process.new_subject()
  let outcome = process.new_subject()
  process.spawn(fn() {
    let go = process.new_subject()
    let result =
      store.transaction(s, fn(tx) {
        let assert Ok(Nil) = store.lock(tx, "a")
        process.send(first_holds, go)
        let assert Ok(Nil) = process.receive(go, 5000)
        store.lock(tx, "b")
      })
    process.send(outcome, #("first", result))
  })
  let assert Ok(go) = process.receive(first_holds, 1000)
  process.spawn(fn() {
    let result =
      store.transaction(s, fn(tx) {
        let assert Ok(Nil) = store.lock(tx, "b")
        process.send(second_holds, Nil)
        process.sleep(50)
        store.lock(tx, "a")
      })
    process.send(outcome, #("second", result))
  })
  let assert Ok(Nil) = process.receive(second_holds, 1000)
  process.send(go, Nil)
  // One of them closes the cycle and is refused; the other then proceeds.
  let assert Ok(#(_, first)) = process.receive(outcome, 2000)
  let assert Ok(#(_, second)) = process.receive(outcome, 2000)
  let refused = case first, second {
    Error(port_types.Contended(reason)), Ok(Nil) -> reason
    Ok(Nil), Error(port_types.Contended(reason)) -> reason
    _, _ -> panic as "expected one deadlock and one success"
  }
  assert string.starts_with(refused, "deadlock")
}

pub fn a_restart_keeps_only_what_was_committed_test() {
  let s = lab.start()
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      store.put(tx, "accounts", "ana", "10")
      Ok(Nil)
    })
  let _ =
    store.transaction(s, fn(tx) {
      store.put(tx, "accounts", "bia", "20")
      Error(Nil)
    })
  store.advance(s, duration.hours(1))
  let before = store.now(s)
  let assert Ok(again) = store.restart(s, store.defaults())
  assert lab.within(again, store.get(_, "accounts", "ana")) == Ok("10")
  assert lab.within(again, store.get(_, "accounts", "bia")) == Error(Nil)
  // The clock carries its offset over.
  let after = store.now(again)
  assert duration.to_milliseconds(timestamp.difference(before, after)) < 1000
}

pub fn a_raise_inside_a_transaction_keeps_nothing_and_raises_again_test() {
  let s = lab.start()
  let raised =
    process.spawn_unlinked(fn() {
      store.transaction(s, fn(tx) {
        store.put(tx, "accounts", "ana", "10")
        raise()
      })
    })
  let monitor = process.monitor(raised)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  assert lab.within(s, store.get(_, "accounts", "ana")) == Error(Nil)
}

pub fn rows_added_come_back_in_order_test() {
  let s = lab.start()
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      store.add(tx, "outbox", "first")
      store.add(tx, "outbox", "second")
      store.add(tx, "outbox", "third")
      Ok(Nil)
    })
  let assert [#(_, "first"), #(_, "second"), #(_, "third")] =
    lab.within(s, store.rows(_, "outbox"))
}

fn raise() -> Result(Nil, Nil) {
  panic as "the body raised"
}

/// A card the person who asked may not decide is left out of their own
/// queue, and stays in everyone else's.
pub fn the_asker_does_not_see_their_own_card_test() {
  let s = lab.start()
  let desk =
    lab.desk(
      lab.point("billing.fee_refund", None),
      policies.checked(
        version: 1,
        rules: [],
        otherwise: SomeoneElseHolding("finance"),
      ),
    )
  let assert Ok(_) =
    store.transaction(s, fn(tx) {
      decisions.recommend_once(
        desk,
        tx,
        key: lab.key_of("refund-1"),
        expectation: decisions.expectation(
          trigger: Trigger("lab", "refund-1"),
          about: lab.ana,
          recommend_by: decisions.Within(duration.hours(24)),
          tries: lab.tries(20),
        ),
        proposal: decisions.proposal(
          context: Manifest(refs: [], renderer: "lab-1"),
          recommending: Recommendation(
            output: "80.00",
            by: Rules("rules", "1"),
            explanation: RuleFired("r"),
            signals: [fact.set(lab.score(), 0.5)],
            reads: vocabulary.no_reads,
          ),
        )
          |> decisions.asked_by("bia"),
      )
    })
  assert store.queue(s, "finance") == [lab.key_of("refund-1")]
  assert store.queue_for(s, lab.bia) == []
  assert store.queue_page_for(s, lab.felipe, 50) == [lab.key_of("refund-1")]
}

@external(erlang, "probe_ffi", "mailbox")
fn mailbox() -> Int

@external(erlang, "probe_ffi", "suspend")
fn suspend(pid: process.Pid) -> Nil

@external(erlang, "probe_ffi", "resume")
fn resume(pid: process.Pid) -> Nil

/// A lock granted just as the wait times out leaves no message behind in
/// the waiter's mailbox. The owner is held still while the holder commits,
/// a large commit queues behind it, and the waiter withdraws; let go, the
/// owner grants the lock, applies the large commit, then answers the
/// withdrawal, so the waiter has read the grant long before that answer.
pub fn a_grant_that_races_a_withdrawal_leaves_no_message_test() {
  lab.quiet()
  let assert Ok(lock_timeout) = port_types.lock_timeout(milliseconds: 100)
  let assert Ok(s) =
    store.start(store.Config(..store.defaults(), lock_timeout:))
  let holding = process.new_subject()
  process.spawn(fn() {
    let finish = process.new_subject()
    store.transaction(s, fn(tx) {
      let assert Ok(Nil) = store.lock(tx, "row")
      process.send(holding, finish)
      let assert Ok(Nil) = process.receive(finish, 5000)
      Ok(Nil)
    })
  })
  let assert Ok(finish) = process.receive(holding, 1000)
  let filled = process.new_subject()
  process.spawn(fn() {
    let commit = process.new_subject()
    store.transaction(s, fn(tx) {
      int.range(from: 0, to: 100_000, with: Nil, run: fn(_, n) {
        store.put(tx, "bulk", int.to_string(n), "x")
      })
      process.send(filled, commit)
      let assert Ok(Nil) = process.receive(commit, 5000)
      Ok(Nil)
    })
  })
  let assert Ok(commit) = process.receive(filled, 5000)
  let left = process.new_subject()
  process.spawn(fn() {
    let _ = store.transaction(s, fn(tx) { store.lock(tx, "row") })
    // Room for a late answer to arrive.
    process.sleep(500)
    process.send(left, mailbox())
  })
  // The waiter's request is queued: hold the owner, queue the holder's
  // commit and the large one, let the waiter time out, then let go.
  process.sleep(10)
  suspend(store.owner(s))
  process.send(finish, Nil)
  process.sleep(10)
  process.send(commit, Nil)
  process.sleep(200)
  resume(store.owner(s))
  let assert Ok(count) = process.receive(left, 5000)
  assert count == 0
}

@external(erlang, "probe_ffi", "reductions")
fn reductions() -> Int

/// `due` reads only the wake-ups that are due: fifty times as many
/// wake-ups set for later cost it less than three times as much.
pub fn due_costs_what_is_due_not_what_waits_test() {
  let s = lab.start()
  let few = due_cost(s, "few", 1000)
  let many = due_cost(s, "many", 49_000)
  assert many < few * 3
}

/// Add `count` wake-ups of `occurrence`, each a whole hour later than the
/// one before, then return the reductions of one look for what is due now.
fn due_cost(s: store.Store, occurrence: String, count: Int) -> Int {
  let jobs = store.backlog(s)
  let now = store.now(s)
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      int.range(from: 1, to: count + 1, with: Ok(Nil), run: fn(added, n) {
        use Nil <- result.try(added)
        jobs.add_wake(
          tx,
          port_types.Wake(
            "due",
            occurrence,
            timestamp.add(now, duration.hours(n)),
          ),
        )
      })
    })
  let before = reductions()
  let assert Ok([]) = jobs.due(now, 100)
  reductions() - before
}

/// A validator who holds two sets reads both queues merged: a card with a
/// deadline in 2300 comes before one with none, also when a limit makes the
/// store walk the two queues in step.
pub fn a_merged_queue_puts_no_deadline_last_test() {
  let s = lab.start()
  let ask = fn(set, key, bounded) {
    let desk = lab.desk(lab.point("lab." <> set, None), lab.asking(set))
    let expectation =
      decisions.expectation(
        trigger: Trigger("lab", key),
        about: lab.ana,
        recommend_by: decisions.Within(duration.hours(24)),
        tries: lab.tries(20),
      )
    let assert Ok(_) =
      store.transaction(s, decisions.recommend_once(
        desk,
        _,
        key: lab.key_of(key),
        expectation: bounded(expectation),
        proposal: decisions.proposal(
          context: Manifest(refs: [], renderer: "lab-1"),
          recommending: Recommendation(
            output: "80.00",
            by: Rules("rules", "1"),
            explanation: RuleFired("r"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        ),
      ))
    lab.key_of(key)
  }
  // 2300-01-01T00:00:00Z
  let far = timestamp.from_unix_seconds(10_413_792_000)
  let undated = ask("finance", "undated", fn(expectation) { expectation })
  let dated = ask("support", "dated", decisions.decided_by(_, at: far))
  assert store.queue_for(s, lab.bia) == [dated, undated]
  assert store.queue_page_for(s, lab.bia, 1) == [dated]
  assert store.queue_page_for(s, lab.bia, 2) == [dated, undated]
}
