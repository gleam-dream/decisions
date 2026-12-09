//// Real Fabric runs for the tests: an in-memory run store, a scripted
//// model and a source whose answer changes on every read, as a ledger's
//// does when a deposit lands.

import admit_example
import decisions
import decisions/memory
import decisions/model as decisions_model
import decisions/vocabulary
import decisions_fabric
import fabric
import fabric/agent.{type Agent}
import fabric/model.{
  type Message, AssistantMessage, AssistantTurn, FinalAnswer, ToolRequest,
  ToolResultMessage,
}
import fabric/policy.{type Policy}
import fabric/run.{type Snapshot}
import fabric/store.{type Store}
import fabric/tool
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec.{type Codec}

// -- The source -------------------------------------------------------------

/// A source that counts the reads it served.
pub type Source =
  Subject(Request)

pub type Request {
  Next(reply: Subject(Int))
}

/// A new source. It lives as long as the test process.
pub fn source() -> Source {
  let ready = process.new_subject()
  process.spawn(fn() {
    let source = process.new_subject()
    process.send(ready, source)
    serve(source, 0)
  })
  let assert Ok(source) = process.receive(ready, 5000)
  source
}

fn serve(source: Source, served: Int) -> Nil {
  case process.receive_forever(source) {
    Next(reply) -> {
      process.send(reply, served)
      serve(source, served + 1)
    }
  }
}

/// How many reads the source served before this one.
pub fn next(source: Source) -> Int {
  process.call(source, 5000, Next)
}

// -- Tools ------------------------------------------------------------------

/// An object with the one required property `name`, decoded as its value.
pub fn one_field(name: String, inner: Codec(a)) -> Codec(a) {
  use value <- codec.field(name, inner, get: fn(value) { value })
  codec.success(value)
}

/// The balance of an account.
pub fn balance() -> tool.Definition(String, String) {
  admit_example.balance()
}

/// The balance tool after a deploy changed its output to a number of
/// cents: what earlier runs recorded no longer decodes with it.
pub fn balance_in_cents() -> tool.Definition(String, Int) {
  tool.define(
    "balance",
    "The balance of an account, in cents.",
    one_field("account", codec.string()),
    codec.int(),
  )
}

/// The holder of an account.
pub fn holder() -> tool.Definition(String, String) {
  tool.define(
    "holder",
    "The holder of an account.",
    one_field("account", codec.string()),
    codec.string(),
  )
}

/// A question for the sub-agent.
pub fn ask() -> tool.Definition(String, String) {
  tool.define(
    "ask",
    "Asks the auditor.",
    one_field("question", codec.string()),
    codec.string(),
  )
}

/// A payout proposal, which the policy may hand over.
pub fn propose() -> tool.Definition(String, String) {
  tool.define(
    "propose",
    "Proposes a payout.",
    one_field("account", codec.string()),
    codec.string(),
  )
}

/// What `definition` reads from `source` now: the argument and how many
/// reads the source served before, so every read finds a new content.
fn changing(source: Source) -> fn(Nil, tool.Call, String) -> Result(String, a) {
  fn(_context, _call, argument: String) {
    Ok(argument <> "@" <> int.to_string(next(source)))
  }
}

/// `definition` bound as a read of `source`.
pub fn read_of(
  definition: tool.Definition(String, String),
  source: Source,
) -> tool.Tool(Nil) {
  tool.read(definition, changing(source))
}

/// `definition` bound as an ordinary tool over `source`: Fabric runs it on
/// every call.
pub fn bound_to(
  definition: tool.Definition(String, String),
  source: Source,
) -> tool.Tool(Nil) {
  tool.bind(definition, changing(source), fn(_) { tool.Explain("failed") })
}

/// `definition` bound as an ordinary tool that always answers `content`.
pub fn constant(
  definition: tool.Definition(String, String),
  content: String,
) -> tool.Tool(Nil) {
  tool.bind(definition, fn(_, _, _) { Ok(content) }, fn(_: Nil) {
    tool.Explain("failed")
  })
}

/// `definition` bound as a read whose body crashes on its first `crashes`
/// starts, so Fabric gives up on it as an uncertain effect when `crashes`
/// is at least `tool.read_attempts`.
pub fn crashing(
  definition: tool.Definition(String, String),
  source: Source,
  crashes: Int,
) -> tool.Tool(Nil) {
  tool.read(definition, fn(_context, _call, argument: String) {
    case next(source) {
      served if served < crashes -> panic as "the source is down"
      served -> Ok(argument <> "@" <> int.to_string(served))
    }
  })
}

/// A tool that is never called.
pub fn unused(definition: tool.Definition(String, String)) -> tool.Tool(Nil) {
  constant(definition, "")
}

// -- The scripted model -----------------------------------------------------

/// One reply of the scripted model, chosen by how many it gave before.
pub type Step {
  /// Calls each `#(tool, arguments_json)` in one reply.
  Call(List(#(String, String)))
  /// Answers with every tool result it received, oldest first, joined
  /// with `|`.
  Finish
  /// Fails in a way Fabric does not retry.
  Fail
}

pub fn script(steps: List(Step)) -> model.Model {
  model.new(fn(request: model.Request) {
    let replied =
      list.count(request.messages, fn(message) {
        case message {
          AssistantMessage(_) -> True
          _ -> False
        }
      })
    case list.drop(steps, replied) {
      [Call(calls), ..] ->
        Ok(ToolRequest(
          AssistantTurn(
            "",
            list.index_map(calls, fn(call, index) {
              model.tool_call(
                id: "c" <> int.to_string(index),
                name: call.0,
                arguments_json: call.1,
              )
            }),
            None,
          ),
          None,
        ))
      [Fail, ..] -> Error(model.error(model.Rejected, "the provider said no"))
      [Finish, ..] | [] -> Ok(FinalAnswer(answer(request.messages), None))
    }
  })
}

/// Every tool result in `messages`, oldest first, joined with `|`.
pub fn answer(messages: List(Message)) -> String {
  list.filter_map(messages, fn(message) {
    case message {
      ToolResultMessage(_, content) -> Ok(content)
      _ -> Error(Nil)
    }
  })
  |> string.join("|")
}

// -- Runs -------------------------------------------------------------------

pub fn agent(
  name: String,
  steps: List(Step),
  tools: fn() -> List(tool.Tool(Nil)),
) -> Agent(Nil, String) {
  agent_with(name, steps, tools, policy.always_allow())
}

pub fn agent_with(
  name: String,
  steps: List(Step),
  tools: fn() -> List(tool.Tool(Nil)),
  policy: Policy(Nil),
) -> Agent(Nil, String) {
  configured(name, steps, tools, policy, fn(spec) { spec })
}

/// An agent whose spec `configure` changes: its limits, its approvers.
pub fn configured(
  name: String,
  steps: List(Step),
  tools: fn() -> List(tool.Tool(Nil)),
  policy: Policy(Nil),
  configure: fn(agent.Spec(Nil, String)) -> agent.Spec(Nil, String),
) -> Agent(Nil, String) {
  let assert Ok(built) =
    agent.build(fn() {
      agent.new(name, script(steps), tools(), policy) |> configure
    })
  built
}

/// A started in-memory run store.
pub fn runs() -> Store {
  let runs = store.in_memory(process.new_name("decisions-fabric-test"))
  let assert Ok(Nil) = store.start(runs)
  runs
}

/// Starts a run of `agent` in `runs`, waits until it rests, and returns
/// its handle and status.
pub fn start(
  runs: Store,
  agent: Agent(Nil, String),
) -> #(fabric.Run(Nil, String), run.Status(String)) {
  let assert Ok(handle) =
    fabric.start(
      runs,
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "What is the balance?",
      correlation: None,
    )
  #(handle, rest(handle))
}

/// Waits until the run rests.
pub fn rest(handle: fabric.Run(Nil, String)) -> run.Status(String) {
  let assert Ok(status) = fabric.await(handle, within: duration.seconds(10))
  status
}

pub fn snapshot(handle: fabric.Run(Nil, String)) -> Snapshot(String) {
  let assert Ok(snapshot) = fabric.snapshot(handle)
  snapshot
}

/// Runs `agent` to its end in a store of its own, and returns the run as
/// stored.
pub fn finished(agent: Agent(Nil, String)) -> Snapshot(String) {
  let runs = runs()
  let #(handle, _) = start(runs, agent)
  let snapshot = snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  snapshot
}

// -- Reading a run ------------------------------------------------------------

/// What `decisions_fabric.outcome` came to, as a test reads it: the
/// recommendation `proposing` was handed, or the failure and whether it
/// gives up.
pub type Admitted(o) {
  Recommended(vocabulary.Recommendation(o))
  Failing(decisions_model.Failure)
  GivingUp(decisions_model.Failure)
}

/// What `decisions_fabric.outcome` says for `received` on the key's only
/// try, keeping its evidence in a store of its own.
pub fn admitted(
  received: decisions_fabric.Received(answer),
  output: fn(run.Outcome(answer)) -> Result(o, decisions_model.Cause),
) -> Admitted(o) {
  admitted_at(received, output, try: 1, attempts: 1)
}

/// What `decisions_fabric.outcome` says for `received` on try number
/// `try` of a budget of `attempts`.
pub fn admitted_at(
  received: decisions_fabric.Received(answer),
  output: fn(run.Outcome(answer)) -> Result(o, decisions_model.Cause),
  try try: Int,
  attempts attempts: Int,
) -> Admitted(o) {
  let assert Ok(admitted) =
    outcome_in(
      memory.new(),
      received,
      output,
      try:,
      attempts:,
      keeping: memory.evidence(),
    )
  admitted
}

/// `decisions_fabric.outcome` in a transaction of `store`, on try number
/// `try` of the tests' key, keeping the evidence with `evidence`.
pub fn outcome_in(
  store: memory.Memory,
  received: decisions_fabric.Received(answer),
  output: fn(run.Outcome(answer)) -> Result(o, decisions_model.Cause),
  try try: Int,
  attempts attempts: Int,
  keeping evidence: decisions_model.Evidence(memory.Tx),
) -> Result(Admitted(o), decisions_fabric.EvidenceFailed) {
  let handed = process.new_subject()
  use outcome <- result.map(
    memory.transaction(store, fn(tx) {
      decisions_fabric.outcome(
        received,
        output:,
        by: vocabulary.Agent(kind: "teller", version: "1"),
        signals: fn(_) { [] },
        proposing: fn(recommendation) {
          process.send(handed, recommendation)
          proposal(recommendation)
        },
        attempt: attempt_numbered(tx, try),
        attempts:,
        keeping: evidence,
        in: tx,
      )
    }),
  )
  case outcome {
    decisions.Recommend(_) -> {
      let assert Ok(recommendation) = process.receive(handed, 0)
      Recommended(recommendation)
    }
    decisions.Failed(failure) -> Failing(failure)
    decisions.GaveUp(failure) -> GivingUp(failure)
  }
}

/// The proposal of the tests' key.
pub fn proposal(
  recommendation: vocabulary.Recommendation(o),
) -> decisions.Proposal(o) {
  decisions.proposal(
    trigger: vocabulary.Trigger("test", "k"),
    about: vocabulary.Subject("account", "acme"),
    context: admit_example.context,
    recommending: recommendation,
  )
}

/// The tests' key's try number `number`, the ones before it failed.
pub fn attempt_numbered(tx: memory.Tx, number: Int) -> decisions.Attempt {
  let desk = admit_example.desk()
  let assert Ok(decisions.Open(first)) =
    decisions.expect(
      desk,
      tx,
      key: "k",
      expectation: decisions.expectation(
        trigger: vocabulary.Trigger("test", "k"),
        about: vocabulary.Subject("account", "acme"),
        recommend_by: decisions.Within(duration.hours(1)),
      ),
    )
  next_attempt(desk, tx, first, number)
}

fn next_attempt(
  desk: decisions.Desk(String, decisions.Ordinary, memory.Tx),
  tx: memory.Tx,
  attempt: decisions.Attempt,
  number: Int,
) -> decisions.Attempt {
  case decisions.attempt_number(attempt) >= number {
    True -> attempt
    False -> {
      let failure = decisions_model.failure(decisions_model.Raised("down"))
      let assert Ok(_) =
        decisions.settle(desk, tx, attempt:, with: decisions.Failed(failure))
      let assert Ok(decisions.Open(next)) =
        decisions.attempt(desk, tx, key: "k")
      next_attempt(desk, tx, next, number)
    }
  }
}

/// The reads the finished run's model received, or the run's failure.
pub fn reads(
  snapshot: Snapshot(answer),
  tools: List(decisions_fabric.Read),
) -> Result(List(vocabulary.Ref), decisions_model.Failure) {
  let assert Ok(received) = decisions_fabric.received(snapshot, reads: tools)
  case admitted(received, fn(_) { Ok(Nil) }) {
    Recommended(recommendation) -> Ok(vocabulary.received(recommendation.reads))
    Failing(failure) | GivingUp(failure) -> Error(failure)
  }
}
