//// Which reads a finished run's model received, derived from its record.

import decisions/model.{Contradicted, Failure, Raised}
import decisions/vocabulary.{RunAction, RunAnswer}
import decisions_fabric
import fabric
import fabric/agent as fabric_agent
import fabric/model as fabric_model
import fabric/policy
import fabric/run
import fabric/store
import fabric/tool
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import support.{Call, Finish}

const acme = "{\"account\":\"acme\"}"

const beta = "{\"account\":\"beta\"}"

fn reference(name: String, argument: String, content: String) {
  model.reference(name:, argument:, content:)
}

/// A string as its tool output codec encodes it: the text the model received.
fn text(value: String) -> String {
  "\"" <> value <> "\""
}

fn reads(
  snapshot: run.Snapshot(String),
  tools: List(decisions_fabric.Read),
) -> Result(List(vocabulary.Ref), model.Failure) {
  support.reads(snapshot, tools)
}

pub fn reads_are_kept_in_the_order_first_received_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [
          Call([#("balance", acme), #("holder", beta)]),
          Call([#("balance", beta)]),
          Finish,
        ],
        fn() {
          [
            support.read_of(support.balance(), source),
            support.read_of(support.holder(), source),
          ]
        },
      ),
    )
  let contents =
    list.filter_map(snapshot.actions, fn(action) {
      case action.state {
        run.Succeeded(content) -> Ok(#(action.call.name, content))
        _ -> Error(Nil)
      }
    })
  let assert [
    #("balance", acme_balance),
    #("holder", beta_holder),
    #("balance", beta_balance),
  ] = contents
  let assert Ok(received) =
    reads(snapshot, [
      decisions_fabric.read(support.balance()),
      decisions_fabric.read(support.holder()),
    ])
  assert received
    == [
      reference("balance", acme, acme_balance),
      reference("holder", beta, beta_holder),
      reference("balance", beta, beta_balance),
    ]
  // The revision is the digest of what the model received.
  let assert [first, ..] = received
  assert first.revision == model.digest(acme_balance)
}

pub fn a_tool_not_listed_is_not_a_read_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [Call([#("balance", acme), #("holder", acme)]), Finish],
        fn() {
          [
            support.read_of(support.balance(), source),
            support.read_of(support.holder(), source),
          ]
        },
      ),
    )
  let assert Ok([only]) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  assert only.kind == "balance"
}

pub fn two_spellings_of_one_question_are_one_read_test() {
  let snapshot =
    support.finished(support.agent(
      "teller",
      [
        Call([#("balance", acme)]),
        Call([#("balance", "{ \"account\" :  \"acme\" }")]),
        Finish,
      ],
      // An ordinary tool: Fabric runs it twice, and it answers alike.
      fn() { [support.constant(support.balance(), "100")] },
    ))
  let assert [first, second] = snapshot.actions
  assert first.recalled_from == None && second.recalled_from == None
  let assert Ok(received) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  assert received == [reference("balance", acme, text("100"))]
}

pub fn a_recalled_read_is_its_origin_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [
          Call([#("balance", acme)]),
          Call([#("balance", "{\"account\": \"acme\"}")]),
          Finish,
        ],
        fn() { [support.read_of(support.balance(), source)] },
      ),
    )
  let assert [first, second] = snapshot.actions
  assert second.recalled_from == Some(first.id)
  let assert Ok(received) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  assert received == [reference("balance", acme, text("acme@0"))]
}

pub fn a_bound_tool_that_answered_twice_contradicts_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [Call([#("balance", acme)]), Call([#("balance", acme)]), Finish],
        fn() { [support.bound_to(support.balance(), source)] },
      ),
    )
  let assert Error(Failure(cause:, evidence: [], reads:)) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  assert cause == Contradicted(read: "balance", argument: acme)
  assert reads == vocabulary.no_reads
}

pub fn a_failed_call_is_not_a_read_test() {
  let source = support.source()
  let failing =
    tool.read(support.holder(), fn(_, _, _) { Error("no such account") })
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [Call([#("holder", acme), #("balance", acme)]), Finish],
        fn() { [failing, support.read_of(support.balance(), source)] },
      ),
    )
  let assert Ok(received) =
    reads(snapshot, [
      decisions_fabric.read(support.holder()),
      decisions_fabric.read(support.balance()),
    ])
  assert received == [reference("balance", acme, text("acme@0"))]
}

/// A read whose body crashed on every start is an uncertain effect, and a
/// person reconciles it; the run then goes on with `rest`.
fn reconciled(
  rest: List(support.Step),
) -> #(run.Snapshot(String), String, store.Store) {
  let assert Ok(content) =
    tool.reconciliation(support.balance(), Ok("acme@reconciled"))
  reconciled_as(content, rest)
}

fn reconciled_as(
  content: String,
  rest: List(support.Step),
) -> #(run.Snapshot(String), String, store.Store) {
  let source = support.source()
  let runs = support.runs()
  let #(handle, status) =
    support.start(
      runs,
      support.agent("teller", [Call([#("balance", acme)]), ..rest], fn() {
        [support.crashing(support.balance(), source, tool.read_attempts)]
      }),
    )
  let assert run.Suspended(approvals: [], uncertain: [uncertain]) = status
  let assert Ok(_) = fabric.reconcile(handle, uncertain.reference, content)
  let _ = support.rest(handle)
  #(support.snapshot(handle), content, runs)
}

pub fn a_reconciled_read_was_received_test() {
  let #(snapshot, content, runs) = reconciled([Finish])
  let assert Ok(Nil) = store.stop(runs)
  let assert [action] = snapshot.actions
  assert action.state == run.Reconciled(content)
  let assert Ok(received) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  assert received == [reference("balance", acme, content)]
}

pub fn a_reconciliation_recorded_before_a_codec_change_is_still_a_read_test() {
  let #(snapshot, content, runs) = reconciled([Finish])
  let assert Ok(Nil) = store.stop(runs)
  assert reads(snapshot, [decisions_fabric.read(support.balance_in_cents())])
    == Ok([reference("balance", acme, content)])
}

pub fn a_reconciled_failure_is_not_a_read_test() {
  let assert Ok(content) =
    tool.reconciliation(support.balance(), Error("the ledger is down"))
  let #(snapshot, _, runs) = reconciled_as(content, [Finish])
  let assert Ok(Nil) = store.stop(runs)
  let assert [action] = snapshot.actions
  assert action.state == run.Reconciled(content)
  assert reads(snapshot, [decisions_fabric.read(support.balance())]) == Ok([])
}

pub fn an_unconfirmed_reconciliation_is_not_a_read_test() {
  let content = tool.unconfirmed_reconciliation("finance is checking")
  let #(snapshot, _, runs) = reconciled_as(content, [Finish])
  let assert Ok(Nil) = store.stop(runs)
  assert reads(snapshot, [decisions_fabric.read(support.balance())]) == Ok([])
}

pub fn a_reconciled_success_replays_to_the_same_content_test() {
  let #(snapshot, content, runs) = reconciled([Finish])
  let assert Ok(Nil) = store.stop(runs)
  let assert Ok([read]) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  let sources = model.recorded(context: [], reads: [#(read, content)])
  let replayed =
    support.finished(
      support.agent("candidate", [Call([#("balance", acme)]), Finish], fn() {
        [decisions_fabric.answered(support.balance(), by: sources)]
      }),
    )
  let assert [action] = replayed.actions
  assert action.state == run.Succeeded(content)
}

pub fn a_reconciliation_then_a_fresh_result_contradicts_test() {
  // Fabric never recalls a reconciliation: the second call runs the body,
  // which answers now.
  let #(snapshot, _, runs) = reconciled([Call([#("balance", acme)]), Finish])
  let assert Ok(Nil) = store.stop(runs)
  let assert [_, fresh] = snapshot.actions
  let assert run.Succeeded(_) = fresh.state
  let assert Error(Failure(cause:, ..)) =
    reads(snapshot, [decisions_fabric.read(support.balance())])
  assert cause == Contradicted(read: "balance", argument: acme)
}

pub fn a_sub_agents_reads_are_its_own_test() {
  let source = support.source()
  let auditor =
    support.agent("auditor", [Call([#("balance", acme)]), Finish], fn() {
      [support.read_of(support.balance(), source)]
    })
  let assert Ok(teller) =
    agent_with_auditor(
      [
        Call([#("ask", "{\"question\":\"acme?\"}"), #("balance", beta)]),
        Finish,
      ],
      auditor,
      source,
    )
  let snapshot = support.finished(teller)
  let assert [delegation, own] = snapshot.actions
  let assert Some(_) = delegation.child
  let assert run.Succeeded(_) = delegation.state
  let assert run.Succeeded(own_content) = own.state
  // Listing the delegation's tool does not make it a read.
  let assert Ok(received) =
    reads(snapshot, [
      decisions_fabric.read(support.balance()),
      decisions_fabric.read(support.ask()),
    ])
  assert received == [reference("balance", beta, own_content)]
}

fn agent_with_auditor(steps, auditor, source) {
  fabric_agent.build(fn() {
    fabric_agent.new(
      "teller",
      support.script(steps),
      [support.read_of(support.balance(), source)],
      policy.always_allow(),
    )
    |> fabric_agent.with_sub_agent(support.ask(), to: auditor, prompt: fn(q) {
      q
    })
  })
}

pub fn a_run_that_answered_is_its_explanation_test() {
  let snapshot =
    support.finished(support.agent("teller", [Finish], fn() { [] }))
  let assert Ok(received) = decisions_fabric.received(snapshot, reads: [])
  let assert support.Recommended(recommendation) =
    support.admitted(received, fn(_) { Ok("done") })
  assert recommendation.explanation
    == RunAnswer(run: run.id_to_string(snapshot.run))
  assert recommendation.reads == vocabulary.no_reads
}

pub fn a_handed_over_call_is_its_explanation_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent_with(
        "teller",
        [Call([#("balance", acme)]), Call([#("propose", acme)]), Finish],
        fn() {
          [
            support.read_of(support.balance(), source),
            support.unused(support.propose()),
          ]
        },
        fn(_, action: policy.Action) {
          case action.name {
            "propose" -> Ok(policy.HandOver("payouts are decided by people"))
            _ -> Ok(policy.Allow)
          }
        },
      ),
    )
  let assert run.Finished(run.HandedOver(action:, ..)) = snapshot.status
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
      decisions_fabric.read(support.propose()),
    ])
  let assert support.Recommended(recommendation) =
    support.admitted(received, fn(_) { Ok("acme") })
  assert recommendation.explanation
    == RunAction(
      run: run.id_to_string(action.run),
      action: run.action_id_to_string(action.id),
    )
  assert vocabulary.received(recommendation.reads)
    == [reference("balance", acme, text("acme@0"))]
}

pub fn a_run_that_has_not_finished_is_refused_test() {
  let source = support.source()
  let runs = support.runs()
  let #(handle, status) =
    support.start(
      runs,
      support.agent_with(
        "teller",
        [Call([#("balance", acme)]), Call([#("propose", acme)]), Finish],
        fn() {
          [
            support.read_of(support.balance(), source),
            support.unused(support.propose()),
          ]
        },
        fn(_, action: policy.Action) {
          case action.name {
            "propose" -> Ok(policy.RequireApproval(run.Requirement("boss", 1)))
            _ -> Ok(policy.Allow)
          }
        },
      ),
    )
  let assert run.Suspended(..) = status
  let snapshot = support.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  assert decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
    ])
    == Error(decisions_fabric.NotFinished)
}

pub fn a_sub_agents_handover_names_the_run_whose_reads_these_are_test() {
  let source = support.source()
  let auditor =
    support.agent_with(
      "auditor",
      [Call([#("propose", acme)]), Finish],
      fn() { [support.unused(support.propose())] },
      fn(_, action: policy.Action) {
        case action.name {
          "propose" -> Ok(policy.HandOver("payouts are decided by people"))
          _ -> Ok(policy.Allow)
        }
      },
    )
  let assert Ok(teller) =
    agent_with_auditor(
      [
        Call([#("balance", beta)]),
        Call([#("ask", "{\"question\":\"pay acme?\"}")]),
        Finish,
      ],
      auditor,
      source,
    )
  let snapshot = support.finished(teller)
  let assert run.Finished(run.HandedOver(action: handed, ..)) = snapshot.status
  // The call that was handed over is the sub-agent's.
  assert handed.run != snapshot.run
  let assert [own, delegation] = snapshot.actions
  let assert Some(_) = delegation.child
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
    ])
  let assert support.Recommended(recommendation) =
    support.admitted(received, fn(_) { Ok("acme") })
  // The explanation names this run and its delegation, whose reads these
  // are; the sub-agent's call stays in the outcome.
  assert recommendation.explanation
    == RunAction(
      run: run.id_to_string(snapshot.run),
      action: run.action_id_to_string(delegation.id),
    )
  let assert run.Succeeded(own_content) = own.state
  assert vocabulary.received(recommendation.reads)
    == [reference("balance", beta, own_content)]
}

pub fn a_tool_listed_twice_is_refused_test() {
  let snapshot =
    support.finished(support.agent("teller", [Finish], fn() { [] }))
  assert decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
      decisions_fabric.read(support.balance()),
    ])
    == Error(decisions_fabric.ListedTwice(name: "balance"))
}

/// An auditor that proposes a payout when its prompt asks to pay, and
/// otherwise answers at once.
fn auditor() {
  let assert Ok(auditor) =
    fabric_agent.build(fn() {
      fabric_agent.new(
        "auditor",
        fabric_model.new(fn(request: fabric_model.Request) {
          let paying =
            list.any(request.messages, fn(message) {
              case message {
                fabric_model.UserMessage(text) -> string.contains(text, "pay")
                _ -> False
              }
            })
          case paying {
            True ->
              Ok(fabric_model.ToolRequest(
                fabric_model.AssistantTurn(
                  "",
                  [
                    fabric_model.tool_call(
                      id: "p",
                      name: "propose",
                      arguments_json: acme,
                    ),
                  ],
                  None,
                ),
                None,
              ))
            False -> Ok(fabric_model.FinalAnswer("nothing to pay", None))
          }
        }),
        [support.unused(support.propose())],
        fn(_, action: policy.Action) {
          case action.name {
            "propose" -> Ok(policy.HandOver("payouts are decided by people"))
            _ -> Ok(policy.Allow)
          }
        },
      )
    })
  auditor
}

pub fn of_two_delegations_the_one_whose_sub_agent_handed_over_is_named_test() {
  let source = support.source()
  let assert Ok(teller) =
    agent_with_auditor(
      [
        Call([
          #("ask", "{\"question\":\"check acme\"}"),
          #("ask", "{\"question\":\"pay acme\"}"),
        ]),
        Finish,
      ],
      auditor(),
      source,
    )
  let snapshot = support.finished(teller)
  let assert run.Finished(run.HandedOver(action: handed, ..)) = snapshot.status
  let assert [_, paying] = snapshot.actions
  assert paying.child == Some(handed.run)
  let assert Ok(received) = decisions_fabric.received(snapshot, reads: [])
  let assert support.Recommended(recommendation) =
    support.admitted(received, fn(_) { Ok("acme") })
  assert recommendation.explanation
    == RunAction(
      run: run.id_to_string(snapshot.run),
      action: run.action_id_to_string(paying.id),
    )
}

/// The budget decides what a failure settles: `Failed` before the last
/// attempt, `GaveUp` on it.
pub fn a_failure_gives_up_on_the_last_attempt_only_test() {
  let snapshot =
    support.finished(support.agent("teller", [Finish], fn() { [] }))
  let assert Ok(received) = decisions_fabric.received(snapshot, reads: [])
  let unanswered = fn(_) { Error(Raised("no answer")) }
  let assert support.Failing(Failure(cause: Raised("no answer"), ..)) =
    support.admitted_at(received, unanswered, try: 1, attempts: 3)
  let assert support.Failing(_) =
    support.admitted_at(received, unanswered, try: 2, attempts: 3)
  let assert support.GivingUp(Failure(cause: Raised("no answer"), ..)) =
    support.admitted_at(received, unanswered, try: 3, attempts: 3)
  // An answer is recommended whatever the attempt.
  let assert support.Recommended(_) =
    support.admitted_at(received, fn(_) { Ok("done") }, try: 3, attempts: 3)
}

/// A contradicted run is a failure like any other: it follows the budget.
pub fn a_contradicted_run_follows_the_budget_test() {
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [Call([#("balance", acme)]), Call([#("balance", acme)]), Finish],
        fn() { [support.bound_to(support.balance(), source)] },
      ),
    )
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
    ])
  let assert support.Failing(Failure(cause:, ..)) =
    support.admitted_at(received, fn(_) { Ok("done") }, try: 1, attempts: 2)
  assert cause == Contradicted(read: "balance", argument: acme)
  let assert support.GivingUp(_) =
    support.admitted_at(received, fn(_) { Ok("done") }, try: 2, attempts: 2)
}
