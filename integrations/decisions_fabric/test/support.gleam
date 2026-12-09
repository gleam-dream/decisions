//// Real Fabric runs for the tests: an in-memory run store, a scripted
//// model and a source whose answer changes on every read, as a ledger's
//// does when a deposit lands.

import admit_example
import decisions
import decisions/ending
import decisions/memory
import decisions/model as decisions_model
import decisions/policy as decisions_policy
import decisions/vocabulary
import decisions/wire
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

/// What `decisions_fabric.outcome` came to, as the record keeps it once
/// settled: the recommendation of the occurrence it began, or the failed
/// attempt it wrote.
pub type Admitted {
  Recommended(vocabulary.Recommendation(String))
  Failing(decisions_model.Failure)
}

/// A point with no signals, whose output is the run's answer.
fn answering() -> decisions.Desk(String, decisions.Ordinary, memory.Tx) {
  let assert Ok(policy) =
    decisions_policy.new(
      version: 1,
      rules: [],
      otherwise: decisions_policy.AnyoneHolding("tellers"),
    )
  decisions.desk(
    decisions.point("support.answer", wire.codec(codec.string())),
    drives: fn(_) {
      decisions.Gated(
        name: "tell",
        guard: fn(_, _) { Ok([]) },
        execute: fn(_, _) { Ok(Nil) },
      )
    },
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

/// What `decisions_fabric.outcome` says for `received`, keeping its
/// evidence in a store of its own.
pub fn admitted(
  received: decisions_fabric.Received(answer),
  output: fn(run.Outcome(answer)) -> Result(String, decisions_model.Cause),
) -> Admitted {
  let assert Ok(admitted) =
    outcome_in(memory.new(), received, output, keeping: memory.evidence())
  admitted
}

/// `decisions_fabric.outcome` as the try of a fresh key in a transaction
/// of `store`, keeping the evidence with `evidence`: the outcome is
/// settled, and what it came to is read back from the record.
pub fn outcome_in(
  store: memory.Memory,
  received: decisions_fabric.Received(answer),
  output: fn(run.Outcome(answer)) -> Result(String, decisions_model.Cause),
  keeping evidence: decisions_model.Evidence(memory.Tx),
) -> Result(Admitted, decisions_fabric.EvidenceFailed) {
  let desk = answering()
  let assert Ok(tries) = decisions.tries(3)
  let expectation =
    decisions.expectation(
      trigger: vocabulary.Trigger("run", "support"),
      about: vocabulary.Subject("account", "acme"),
      recommend_by: decisions.Within(duration.hours(1)),
      tries:,
    )
  memory.transaction(store, fn(tx) {
    let assert Ok(key) = decisions.new_key(desk, tx)
    let assert Ok(decisions.Open(attempt)) =
      decisions.expect(desk, tx, key:, expectation:)
    use outcome <- result.map(decisions_fabric.outcome(
      received,
      output:,
      by: vocabulary.Agent(kind: "teller", version: "1"),
      signals: fn(_) { [] },
      proposing: fn(recommendation) {
        decisions.proposal(
          context: admit_example.context,
          recommending: recommendation,
        )
      },
      keeping: evidence,
      in: tx,
    ))
    let assert Ok(standing) =
      decisions.settle(desk, tx, attempt:, with: outcome)
    case standing {
      decisions.Recommended(occurrence) ->
        Recommended(occurrence.recommendation)
      decisions.Open(_) -> {
        let assert Ok(decisions.NotBegun(pending)) =
          decisions.read_record(desk, tx, key:)
        let assert Ok(last) = list.last(pending.attempts)
        Failing(last.failure)
      }
      decisions.Ended(ending.GaveUp(failure)) -> Failing(failure)
      decisions.Ended(ending.Abandoned(reason)) ->
        panic as { "the outcome abandoned the key: " <> reason }
      decisions.Ended(cause) ->
        panic as { "a fresh key ended " <> string.inspect(cause) }
    }
  })
}

/// The reads the finished run's model received, or the run's failure.
pub fn reads(
  snapshot: Snapshot(answer),
  tools: List(decisions_fabric.Read),
) -> Result(List(vocabulary.Ref), decisions_model.Failure) {
  let assert Ok(received) = decisions_fabric.received(snapshot, reads: tools)
  case admitted(received, fn(_) { Ok("") }) {
    Recommended(recommendation) -> Ok(vocabulary.received(recommendation.reads))
    Failing(failure) -> Error(failure)
  }
}
