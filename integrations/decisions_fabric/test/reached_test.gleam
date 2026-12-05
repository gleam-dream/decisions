//// A result reaches a model only when the run asks its model again after
//// the result's turn. A run that ends with its last batch unsent received
//// none of that batch, whatever the batch's actions hold.

import decisions/vocabulary
import decisions_fabric
import fabric
import fabric/agent
import fabric/approvers
import fabric/policy
import fabric/reviewer
import fabric/run
import fabric/store
import fabric/testing
import fabric/tool
import gleam/erlang/process
import json/blueprint/codec
import support.{Call, Finish}

const acme = "{\"account\":\"acme\"}"

fn received_reads(snapshot: run.Snapshot(String)) -> List(vocabulary.Ref) {
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
    ])
  let assert Ok(reads) = decisions_fabric.reads(received)
  vocabulary.received(reads)
}

fn balance_succeeded(snapshot: run.Snapshot(String)) -> Bool {
  case snapshot.actions {
    [first, ..] ->
      case first.call.name, first.state {
        "balance", run.Succeeded(_) -> True
        _, _ -> False
      }
    [] -> False
  }
}

/// A run whose one reply reads the balance and proposes a payout that
/// needs a manager's approval; the balance is read while it waits.
fn waiting(
  decide: fn(Nil, policy.Action) -> Result(policy.Decision, String),
) -> #(fabric.Run(Nil, String), run.ApprovalRef, store.Store) {
  let source = support.source()
  let runs = support.runs()
  let #(handle, status) =
    support.start(
      runs,
      support.configured(
        "teller",
        [Call([#("balance", acme), #("propose", acme)]), Finish],
        fn() {
          [
            support.read_of(support.balance(), source),
            support.unused(support.propose()),
          ]
        },
        decide,
        agent.with_approvers(_, testing.trusting_approvers()),
      ),
    )
  let assert run.Suspended(approvals: [pending], uncertain: []) = status
  #(handle, pending.reference, runs)
}

fn manager() -> policy.Decision {
  policy.RequireApproval(run.Requirement("manager", 1))
}

pub fn a_cancelled_last_batch_was_not_received_test() {
  let #(handle, _, runs) =
    waiting(fn(_, action: policy.Action) {
      case action.name {
        "propose" -> Ok(manager())
        _ -> Ok(policy.Allow)
      }
    })
  let assert Ok(_) = fabric.cancel(handle)
  let snapshot = support.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  let assert run.Finished(run.Cancelled) = snapshot.status
  assert balance_succeeded(snapshot)
  assert received_reads(snapshot) == []
}

pub fn a_last_batch_handed_over_on_its_approval_was_not_received_test() {
  // The policy asks for an approval, and hands the call over when it is
  // asked again on the answer.
  let asked = support.source()
  let #(handle, reference, runs) =
    waiting(fn(_, action: policy.Action) {
      case action.name {
        "propose" ->
          case support.next(asked) {
            0 -> Ok(manager())
            _ -> Ok(policy.HandOver("payouts are decided by people"))
          }
        _ -> Ok(policy.Allow)
      }
    })
  let assert Ok(manager) = reviewer.new("mia")
  let assert Ok(proof) =
    approvers.check(testing.trusting_approvers(), manager, reference)
  let _ = fabric.approve(handle, reference, proof:, context: Nil)
  let _ = support.rest(handle)
  let snapshot = support.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  let assert run.Finished(run.HandedOver(..)) = snapshot.status
  assert balance_succeeded(snapshot)
  assert received_reads(snapshot) == []
}

pub fn a_batch_no_turn_was_left_for_was_not_received_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.configured(
        "teller",
        [Call([#("balance", acme)]), Finish],
        fn() { [support.read_of(support.balance(), source)] },
        policy.always_allow(),
        agent.with_max_turns(_, 1),
      ),
    )
  let assert run.Finished(run.BudgetExhausted(run.TurnLimit(1))) =
    snapshot.status
  // Fabric withdraws the calls of a reply that no turn is left to answer.
  let assert [read] = snapshot.actions
  assert read.state == run.NotStarted
  assert received_reads(snapshot) == []
}

pub fn a_last_batch_a_host_fault_ended_was_not_received_test() {
  // The payout's result cannot be recorded, after the balance was read.
  let source = support.source()
  let faulting =
    tool.define(
      "propose",
      "Proposes a payout.",
      support.one_field("account", codec.string()),
      codec.integer_between(0, 10),
    )
    |> tool.bind(
      fn(_, _, _) {
        process.sleep(200)
        Ok(99)
      },
      fn(_: Nil) { tool.Explain("failed") },
    )
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [Call([#("balance", acme), #("propose", acme)]), Finish],
        fn() { [support.read_of(support.balance(), source), faulting] },
      ),
    )
  let assert run.Finished(run.Failed(run.OutputEncodingFailed(..))) =
    snapshot.status
  assert balance_succeeded(snapshot)
  assert received_reads(snapshot) == []
}

pub fn a_batch_the_model_was_asked_after_was_received_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent("teller", [Call([#("balance", acme)]), Finish], fn() {
        [support.read_of(support.balance(), source)]
      }),
    )
  let assert [read] = received_reads(snapshot)
  assert read.kind == "balance"
}
