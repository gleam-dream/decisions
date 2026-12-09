//// An ordinary desk over the in-memory store, with its proposals and
//// expectations, for the tests that read and write records through it.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/memory.{type Tx}
import decisions/policy
import decisions/vocabulary.{
  ApproveRejectOrCorrect, Manifest, Recommendation, RuleFired, Rules, Subject,
  Trigger,
}
import decisions/wire
import gleam/time/timestamp.{type Timestamp}
import support/proposing

/// When the tests' records are first written.
pub fn t0() -> Timestamp {
  wire.from_milliseconds(1_800_000_000_000)
}

/// An ordinary text point that asks finance and is superseded by
/// `superseded`.
pub fn desk() -> Desk(String, Ordinary, Tx) {
  let point =
    decisions.point("replies", wire.text())
    |> decisions.allowing(ApproveRejectOrCorrect)
    |> decisions.superseded_by("superseded")
  let assert Ok(asking) =
    policy.new(
      version: 1,
      rules: [],
      otherwise: policy.AnyoneHolding("finance"),
    )
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(asking) },
    over: memory.port(),
  )
}

/// A proposal for `key`.
pub fn proposal(key: String) -> proposing.Proposed(String) {
  proposing.proposal(
    trigger: Trigger("replies", key),
    about: Subject("person", key),
    context: Manifest(refs: [], renderer: "replies-1"),
    recommending: Recommendation(
      output: "hello " <> key,
      by: Rules("replies", "1"),
      explanation: RuleFired("replies"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

/// An expectation for `key`.
pub fn expectation(
  key: String,
  by: decisions.Deadline,
) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("replies", key),
    about: Subject("person", key),
    recommend_by: by,
    tries: proposing.tries(20),
  )
}
