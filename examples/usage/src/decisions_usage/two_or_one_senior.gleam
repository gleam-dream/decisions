//// An eligibility with alternatives: a large refund is accepted on two
//// approvals from finance, or on one from the head of finance. Each
//// alternative is judged on the approvals given so far.

// snips-start: either-several
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Either, Several}
import decisions/vocabulary.{
  type Validator, Agent, Approve, Manifest, Recommendation, RunAnswer, Trigger,
  Validator,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/result
import gleam/time/duration

pub const head_of_finance = Validator(subject: "lia", holds: ["head_of_finance"])

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point(),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(_) {
      Ok(
        clinic.well_formed(policy.new(
          version: 1,
          rules: [],
          otherwise: Either([
            Several(2, AnyoneHolding("finance")),
            AnyoneHolding("head_of_finance"),
          ]),
        )),
      )
    },
    over: memory.port(),
  )
}

pub fn approve(
  store: Memory,
  id: decisions.Key,
  by validator: Validator,
) -> String {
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
          by: validator,
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.with_verdict(card, Approve)
    },
  )
  |> result.map(fn(known) { occurrence.status_name(known.status) })
  |> result.unwrap("refused")
}

// snips-end: either-several

pub fn ask(store: Memory, fee: String) -> decisions.Key {
  let assert Ok(waiting) =
    memory.transaction(store, fn(tx) {
      use key <- result.try(decisions.new_key(desk(), tx))
      decisions.recommend_once(
        desk(),
        tx,
        key:,
        expectation: decisions.expectation(
          trigger: Trigger(kind: "request", id: fee),
          about: clinic.clinica_x,
          recommend_by: decisions.Within(duration.hours(24)),
          tries: clinic.tries(3),
        ),
        proposal: decisions.proposal(
          context: Manifest(refs: [], renderer: "refund-1"),
          recommending: Recommendation(
            output: Refund(fee:, cents: 1_200_000),
            by: Agent(kind: "billing", version: "3"),
            explanation: RunAnswer(run: "run-90"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        ),
      )
      |> result.try(decisions.once_occurrence)
    })
  waiting.id
}

/// One finance approval waits; a second releases. Elsewhere, the head of
/// finance alone releases.
pub fn run() -> List(String) {
  let store = memory.new()
  let first = ask(store, "fee-a")
  let second = ask(store, "fee-b")
  [
    approve(store, first, by: clinic.felipe),
    approve(store, first, by: clinic.bia),
    approve(store, second, by: head_of_finance),
  ]
}
