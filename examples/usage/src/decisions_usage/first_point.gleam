//// A first point, from declaration to release: Ana asks for a fee refund,
//// the policy asks finance, Bia approves, and the refund is released once
//// to the gated tool in her verdict's transaction.

// snips-start: first-point
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Agent, Approve, Manifest, Recommendation, Ref, RunAnswer, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/result
import gleam/time/duration

/// Version 1 of the policy: always ask a holder of `finance`.
pub fn always_ask() -> policy.Policy {
  clinic.well_formed(policy.new(
    version: 1,
    rules: [],
    otherwise: AnyoneHolding("finance"),
  ))
}

/// The desk binds the point to its gated tool, its policy and a store. It
/// is a plain value; build it wherever it is needed.
pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point(),
    drives: fn(_refund) { clinic.refund_fee() },
    under: fn(_tx) { Ok(always_ask()) },
    over: memory.port(),
  )
}

/// The billing agent recommends refunding Ana's late fee. The trigger's id
/// is the key, so a message delivered twice is one occurrence. The key's
/// expectation names what the record is about; it is written with the
/// recommendation.
pub fn recommend(
  store: Memory,
) -> Result(Occurrence(Refund), decisions.Refusal) {
  let expectation =
    decisions.expectation(
      trigger: Trigger(kind: "message", id: "m-ana-1"),
      about: clinic.ana,
      recommend_by: decisions.Within(duration.hours(1)),
      tries: clinic.tries(3),
    )
  let proposal =
    decisions.proposal(
      context: Manifest(
        refs: [Ref("message", "m-ana-1", "1")],
        renderer: "refund-1",
      ),
      recommending: Recommendation(
        output: Refund(fee: "late-fee-2026-10", cents: 8000),
        by: Agent(kind: "billing", version: "3"),
        explanation: RunAnswer(run: "run-41"),
        signals: [],
        reads: vocabulary.no_reads,
      ),
    )
  memory.transaction(store, decisions.recommend_once(
    desk(),
    _,
    key: clinic.key("m-ana-1"),
    expectation:,
    proposal:,
  ))
  |> result.try(decisions.once_occurrence)
}

/// Bia opens the card and approves, in one transaction. The refund runs
/// here; if the tool refused, `give` would undo it all and put the refusal
/// on the record.
pub fn approve(
  store: Memory,
  id: decisions.Key,
) -> Result(Occurrence(Refund), decisions.Refusal) {
  decisions.give(
    desk(),
    in: memory.transaction(store, _),
    lift: fn(refusal) { refusal },
    act: fn(tx) {
      use card <- result.map(
        decisions.open(
          desk(),
          tx,
          occurrence: id,
          by: clinic.bia,
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.with_verdict(card, Approve)
    },
  )
}

// snips-end: first-point

/// The whole topic: the refund waits for finance, then is released once.
pub fn run() -> #(String, String, Result(Int, Nil)) {
  let store = memory.new()
  let assert Ok(waiting) = recommend(store)
  let assert Ok(released) = approve(store, waiting.id)
  #(
    occurrence.status_name(waiting.status),
    occurrence.status_name(released.status),
    clinic.refunded(store, "late-fee-2026-10"),
  )
}
