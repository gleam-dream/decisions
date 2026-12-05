//// The job that admits a finished Fabric run as a recommendation, as
//// compiled code. The root README quotes the region `fabric-admit`.

import decisions.{Gated}
import decisions/memory.{type Memory, type Tx}
import decisions/model.{type Evidence}
import decisions/occurrence.{type Attempt, type Occurrence}
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{Agent, Manifest, Subject, Trigger}
import decisions/wire
import fabric/run
import fabric/tool
import gleam/list
import gleam/result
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

pub fn desk() -> decisions.Desk(String, decisions.Ordinary, Tx) {
  let assert Ok(policy) =
    policy.new(version: 1, rules: [], otherwise: AnyoneHolding("tellers"))
  decisions.desk(
    decisions.point("teller.answer", wire.codec(codec.string())),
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
  FailedAttempt(List(Attempt))
}

/// Admit a run that finished: what its model received, kept as evidence,
/// and its answer recommended; or, for a run that did not answer, the
/// failed attempt with the reads it received, kept the same way. Safe to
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
  let key = key(snapshot)
  let trigger = Trigger("run", run.id_to_string(snapshot.run))
  let about = Subject("account", "acme")
  memory.transaction(store, fn(tx) {
    use admission <- result.try(decisions_fabric.recommendation(
      received,
      output: answer,
      by: teller,
      signals: [],
      keeping: evidence,
      in: tx,
    ))
    case admission {
      decisions_fabric.Recommend(recommendation) ->
        decisions.proposal(
          trigger:,
          about:,
          context:,
          recommending: recommendation,
        )
        |> decisions.recommend_once(desk(), tx, key:, proposal: _)
        |> result.map(Recommended)
        |> result.map_error(decisions.describe)
      // The run did not answer, or read one question twice with two
      // contents.
      decisions_fabric.RecordFailure(failure) ->
        fail_once(tx, key, trigger, about, failure)
    }
  })
}

/// The run's answer as the point's output, or the cause it has none.
fn answer(ended: run.Outcome(String)) -> Result(String, model.Cause) {
  case ended {
    run.Completed(answer:) -> Ok(answer)
    _ -> Error(model.ProviderFailed("teller", run.describe_outcome(ended)))
  }
}

/// `record_failure` records an attempt on every call, so a job delivered
/// again records it only when the run's attempt is not on the record yet.
fn fail_once(tx, key, trigger, about, failure) -> Result(Admitted, String) {
  let attempts = case decisions.read_record(desk(), tx, key:) {
    Ok(decisions.NotBegun(pending)) -> pending.attempts
    Ok(decisions.Begun(known)) -> known.attempts
    Error(_) -> []
  }
  case list.any(attempts, fn(attempt) { attempt.trigger == trigger }) {
    True -> Ok(attempts)
    False ->
      decisions.record_failure(desk(), tx, key:, trigger:, about:, failure:)
  }
  |> result.map(FailedAttempt)
  |> result.map_error(decisions.describe)
}
// snips-end: fabric-admit
