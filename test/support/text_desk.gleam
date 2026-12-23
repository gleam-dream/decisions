//// An ordinary desk over a point of text in the in-memory store, for the
//// tests that vary the point and the policy. Its tool keeps every output
//// it is handed, which `effects` reads back.

import decisions.{type Desk, type Gated, type Ordinary, type Point, Gated}
import decisions/memory.{type Memory, type Tx}
import decisions/policy.{type Policy}
import decisions/vocabulary.{
  Manifest, Recommendation, Ref, RuleFired, Rules, Subject, Trigger,
}
import gleam/time/duration
import gleam/time/timestamp
import support/proposing
import support/world

/// The tool of every desk `over` builds. Its guard always passes.
pub fn tool() -> Gated(String, Tx) {
  Gated(name: "pay", guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
    world.push(tx, "paid", decisions.output(released))
    Ok(Nil)
  })
}

/// The outputs the tool was handed, as committed.
pub fn effects(db: Memory) -> List(String) {
  world.all(db, "paid")
}

/// A desk over `point` that answers by `policy`.
pub fn over(
  point: Point(String, Ordinary),
  policy: Policy,
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    point,
    drives: fn(_) { tool() },
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

/// A rule's proposal of `output`, about company x, from one reference.
pub fn proposal(output: String) -> proposing.Proposed(String) {
  proposing.proposal(
    trigger: Trigger("t", output),
    about: Subject("company", "x"),
    context: Manifest(refs: [Ref("m", "1", "1")], renderer: "r"),
    recommending: Recommendation(
      output:,
      by: Rules("r", "1"),
      explanation: RuleFired("r"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

/// Set the store's clock to `minutes` after `world.t0`.
pub fn at(db: Memory, minutes: Int) -> Nil {
  memory.set_clock(db, timestamp.add(world.t0(), duration.minutes(minutes)))
}
