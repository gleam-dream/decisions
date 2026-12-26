//// A read holds text only, so a run whose model received media from a listed
//// tool is refused, and only such a run.

import decisions_fabric
import fabric
import fabric/agent
import fabric/media.{type Media}
import fabric/policy
import fabric/run
import fabric/store
import fabric/testing
import fabric/tool
import support.{Call, Finish}

const acme = "{\"account\":\"acme\"}"

/// The balance tool, bound to return `media` beside its content.
fn pictured(media: List(Media)) -> tool.Tool(Nil) {
  tool.bind_with_media(
    support.balance(),
    fn(_, _, account) { Ok(#(account, media)) },
    fn(_: Nil) { tool.Explain("failed") },
  )
}

fn screenshot() -> Media {
  media.png(<<1, 2, 3>>)
}

fn asked(tool: tool.Tool(Nil)) -> run.Snapshot(String) {
  support.finished(
    support.agent("teller", [Call([#("balance", acme)]), Finish], fn() {
      [tool]
    }),
  )
}

pub fn a_listed_read_with_media_is_refused_by_its_name_test() {
  let snapshot = asked(pictured([screenshot()]))
  let assert [action] = snapshot.actions
  assert action.state == run.Succeeded("\"acme\"", [screenshot()])
  assert decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.holder()),
      decisions_fabric.read(support.balance()),
    ])
    == Error(decisions_fabric.ReadWithMedia("balance"))
}

pub fn a_listed_result_without_media_is_a_read_test() {
  let snapshot = asked(pictured([]))
  let assert Ok([_]) =
    support.reads(snapshot, [decisions_fabric.read(support.balance())])
}

pub fn a_tool_that_is_not_listed_may_return_media_test() {
  let snapshot = asked(pictured([screenshot()]))
  assert support.reads(snapshot, [decisions_fabric.read(support.holder())])
    == Ok([])
}

pub fn media_that_no_model_received_refuse_nothing_test() {
  // The run is cancelled while the payout of the same batch waits for its
  // approval, so the batch never reached the model.
  let runs = support.runs()
  let #(handle, _) =
    support.start(
      runs,
      support.configured(
        "teller",
        [Call([#("balance", acme), #("propose", acme)]), Finish],
        fn() { [pictured([screenshot()]), support.unused(support.propose())] },
        fn(_, action: policy.Action) {
          case action.name {
            "propose" ->
              Ok(policy.RequireApproval(run.Requirement("manager", 1)))
            _ -> Ok(policy.Allow)
          }
        },
        agent.with_approvers(_, testing.trusting_approvers()),
      ),
    )
  let assert Ok(_) = fabric.cancel(handle)
  let snapshot = support.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  let assert run.Finished(run.Cancelled) = snapshot.status
  let assert [run.ActionRecord(state: run.Succeeded(media: [_], ..), ..), _] =
    snapshot.actions
  assert support.reads(snapshot, [decisions_fabric.read(support.balance())])
    == Ok([])
}
