//// The job that admits a finished Fabric run as a recommendation, as
//// compiled code. The root README quotes the region `fabric-admit`.

import decisions.{Gated}
import decisions/fact
import decisions/memory.{type Memory, type Tx}
import decisions/model.{type Evidence}
import decisions/occurrence.{type FailedAttempt, type Occurrence}
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  type Facts, type Ref, Agent, Manifest, Subject, Trigger,
}
import decisions/wire
import fabric/run
import fabric/tool
import gleam/list
import gleam/result
import gleam/time/duration
import json/blueprint/codec

/// The balance of an account: the agent's read tool, bound in its builder
/// with `tool.read`.
pub fn balance() -> tool.Definition(String, String) {
  tool.define(
    "balance",
    "The balance of an account.",
    {
      use account <- codec.field("account", codec.string(), get: fn(a) { a })
      codec.success(account)
    },
    codec.string(),
  )
}

/// The balance the agent read for the account the request is about: a
/// signal a policy may read.
pub fn acme_balance() -> fact.Key(String) {
  fact.text("acme_balance")
}

pub fn desk() -> decisions.Desk(String, decisions.Ordinary, Tx) {
  let assert Ok(policy) =
    policy.new(version: 1, rules: [], otherwise: AnyoneHolding("tellers"))
  decisions.desk(
    decisions.point("teller.answer", wire.codec(codec.string()))
      |> decisions.signal(acme_balance()),
    drives: fn(_) {
      Gated(name: "tell", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

pub const teller = Agent(kind: "teller", version: "1")

pub const context = Manifest(refs: [], renderer: "teller-1")

pub fn key(snapshot: run.Snapshot(answer)) -> String {
  "teller:" <> run.id_to_string(snapshot.run)
}

// snips-start: fabric-admit
import decisions_fabric

/// What became of a finished run.
pub type Admitted {
  Recommended(Occurrence(String))
  FailedAttempt(List(FailedAttempt))
}

/// Admit a run that finished: what its model received, kept as evidence,
/// and its answer recommended; or, for a run that did not answer, the
/// failed attempt with the reads it received, kept the same way. The run
/// is the key's one try, so its expectation allows one: a failed run ends
/// it, and a delivery again finds it ended and writes nothing. Safe to
/// deliver again.
pub fn admit(
  store: Memory,
  evidence: Evidence(Tx),
  snapshot: run.Snapshot(String),
) -> Result(Admitted, String) {
  let reads = [decisions_fabric.read(balance())]
  use received <- result.try(
    decisions_fabric.received(snapshot, reads:)
    |> result.replace_error("the run has not finished"),
  )
  use key <- result.try(
    decisions.key(key(snapshot))
    |> result.replace_error("the run's key is no key"),
  )
  use one <- result.try(
    decisions.tries(1) |> result.replace_error("one try is a try"),
  )
  let trigger = Trigger("run", run.id_to_string(snapshot.run))
  let about = Subject("account", "acme")
  memory.transaction(store, fn(tx) {
    let expectation =
      decisions.expectation(
        trigger:,
        about:,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: one,
      )
    use standing <- result.try(
      decisions.expect(desk(), tx, key:, expectation:)
      |> result.map_error(decisions.describe),
    )
    use standing <- result.try(case standing {
      decisions.Open(attempt) -> {
        use admission <- result.try(
          decisions_fabric.recommendation(
            received,
            output: answer,
            by: teller,
            signals:,
            keeping: evidence,
            in: tx,
          )
          |> result.map_error(fn(failed: decisions_fabric.EvidenceFailed) {
            failed.reason
          }),
        )
        let outcome = case admission {
          decisions_fabric.Recommend(recommendation) ->
            decisions.Recommend(decisions.proposal(
              context:,
              recommending: recommendation,
            ))
          // The run did not answer, or read one question twice with two
          // contents: the one try failed, so the expectation ends.
          decisions_fabric.RecordFailure(failure) -> decisions.Failed(failure)
        }
        decisions.settle(desk(), tx, attempt:, with: outcome)
        |> result.map_error(decisions.describe)
      }
      decisions.Recommended(_) | decisions.Ended(_) -> Ok(standing)
    })
    case standing {
      decisions.Recommended(known) -> Ok(Recommended(known))
      decisions.Open(_) | decisions.Ended(_) ->
        case decisions.read_record(desk(), tx, key:) {
          Ok(decisions.NotBegun(pending)) -> Ok(FailedAttempt(pending.attempts))
          _ -> Error("the run's key holds no failed attempt")
        }
    }
  })
}

/// The signals, from the reads the recommendation carries: the balance
/// the agent read for acme, named by the argument the record gives that
/// read, and decoded with the tool's output codec. An agent that did not
/// read it reports no signal.
fn signals(received: List(#(Ref, String))) -> Facts {
  {
    use acme <- result.try(decisions_fabric.argument(balance(), "acme"))
    use #(_, content) <- result.try(
      list.find(received, fn(read) {
        { read.0 }.kind == "balance" && { read.0 }.id == acme
      }),
    )
    codec.decode_json(tool.output_codec(balance()), content)
    |> result.replace_error(Nil)
  }
  |> result.map(fn(balance) { [fact.set(acme_balance(), balance)] })
  |> result.unwrap([])
}

/// The run's answer as the point's output, or the cause it has none.
fn answer(ended: run.Outcome(String)) -> Result(String, model.Cause) {
  case ended {
    run.Completed(answer:) -> Ok(answer)
    _ -> Error(model.ProviderFailed("teller", run.describe_outcome(ended)))
  }
}

// snips-end: fabric-admit

// snips-start: fabric-replay
import decisions/learning
import fabric
import fabric/agent.{type Agent}
import fabric/store.{type Store}
import gleam/option.{None}

/// A candidate Fabric agent as a `decisions` model, for `learning.replay`:
/// its read tools answer from the example it is given (`answered`), and a
/// read the record does not hold fails it with `NotRecorded`, so the
/// replay lists the example as unanswered instead of scoring a guess.
pub fn candidate(
  runs: Store,
  agent: fn(model.Sources) -> Agent(Nil, String),
) -> model.Model(String) {
  model.new(fn(_context, sources) {
    let within = duration.seconds(10)
    let assert Ok(handle) =
      fabric.start(
        runs,
        agent(sources),
        id: run.new_id(),
        context: Nil,
        prompt: "What is the balance?",
        correlation: None,
      )
    let _ = fabric.await(handle, within:)
    let assert Ok(snapshot) = fabric.snapshot(handle)
    use received <- result.try(
      decisions_fabric.received(snapshot, reads: [
        decisions_fabric.read(balance()),
      ])
      |> result.replace_error(model.failure(model.Deadline(within))),
    )
    use output <- result.map(decisions_fabric.replayed(
      received,
      by: sources,
      output: answer,
    ))
    vocabulary.Recommendation(
      output:,
      by: Agent(kind: "teller", version: "2"),
      explanation: vocabulary.RunAnswer(run.id_to_string(snapshot.run)),
      signals: [],
      reads: vocabulary.no_reads,
    )
  })
}

/// How a candidate scores against the recorded examples.
pub fn score(
  examples: List(learning.Example(String)),
  candidate: model.Model(String),
) -> learning.Replay {
  learning.replay(examples, candidate, same: fn(a, b) { a == b })
}
// snips-end: fabric-replay
