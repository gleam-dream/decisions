//// Work in flight is superseded too. A statement line arrives, and the
//// classifier takes a while to recommend a refund for it; meanwhile a
//// corrected statement arrives for the same company. The line's record is
//// expected in the transaction that received it, so the correction
//// supersedes it before it begins, and the classifier's late
//// recommendation is refused: nothing is shown or released. A classifier
//// that keeps failing spends the expectation's tries, and the failure of
//// the last ends the key given up: the job never counts its deliveries.

// snips-start: expect-then-recommend
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/model
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Classifier, Manifest, Receipt, Recommendation, Ref, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/result
import gleam/time/duration

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point() |> decisions.superseded_by("statement_corrected"),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("finance"))))
    },
    over: memory.port(),
  )
}

/// The transaction that receives a statement line: it expects the
/// recommendation, due within a day, before the classifier's job is
/// queued.
pub fn receive(store: Memory, fee: String) -> Result(Nil, decisions.Refusal) {
  memory.transaction(store, decisions.expect(
    desk(),
    _,
    key: clinic.key("refund:" <> fee),
    expectation: decisions.expectation(
      trigger: Trigger(kind: "statement_line", id: fee),
      about: clinic.clinica_x,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: clinic.tries(3),
    ),
  ))
  |> result.replace(Nil)
}

/// The transaction that receives a corrected statement.
pub fn correct(
  store: Memory,
) -> Result(List(decisions.Key), decisions.Refusal) {
  memory.transaction(store, decisions.happened(
    desk(),
    _,
    "statement_corrected",
    about: clinic.clinica_x,
  ))
  |> result.map(fn(superseded) { superseded.not_begun })
}

/// The classifier's job: take the key's try, run the classifier outside
/// any transaction, and settle the try with what it answered. A key whose
/// expectation ended answers `Ended(cause)`, and the classifier never runs.
pub fn recommend(
  store: Memory,
  fee: String,
) -> Result(decisions.Standing(Refund), decisions.Refusal) {
  let key = "refund:" <> fee
  use standing <- result.try(
    memory.transaction(store, decisions.attempt(desk(), _, key: clinic.key(key))),
  )
  case standing {
    decisions.Open(try) ->
      memory.transaction(store, decisions.settle(
        desk(),
        _,
        attempt: try,
        with: decisions.Recommend(decisions.proposal(
          context: Manifest(refs: [], renderer: "refund-1"),
          recommending: Recommendation(
            output: Refund(fee:, cents: 4000),
            by: Classifier(name: "refund-classifier", version: "v5"),
            explanation: Receipt(Ref("classifier", fee, "1")),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        )),
      ))
    decisions.Recommended(_) | decisions.Ended(_) -> Ok(standing)
  }
}

/// The classifier's job when the classifier fails: the try is settled
/// `Failed`. With tries left the key answers `Open` for the next delivery;
/// the failure of the last answers `Ended(GaveUp(failure))`.
pub fn classifier_failed(
  store: Memory,
  fee: String,
  failure: model.Failure,
) -> Result(decisions.Standing(Refund), decisions.Refusal) {
  let key = "refund:" <> fee
  use standing <- result.try(
    memory.transaction(store, decisions.attempt(desk(), _, key: clinic.key(key))),
  )
  case standing {
    decisions.Open(try) ->
      memory.transaction(store, decisions.settle(
        desk(),
        _,
        attempt: try,
        with: decisions.Failed(failure),
      ))
    decisions.Recommended(_) | decisions.Ended(_) -> Ok(standing)
  }
}

// snips-end: expect-then-recommend

/// The whole topic: the line expected, the correction superseding it, and
/// the classifier's job finding the key ended before it runs.
pub fn run() -> #(
  Result(List(decisions.Key), decisions.Refusal),
  Result(decisions.Standing(Refund), decisions.Refusal),
) {
  let store = memory.new()
  let assert Ok(Nil) = receive(store, "fee-7")
  let superseded = correct(store)
  #(superseded, recommend(store, "fee-7"))
}

/// A classifier down for good: the line is expected with three tries, and
/// the third failure gives the key up. Each delivery's answer, in order.
pub fn run_down() -> List(Result(decisions.Standing(Refund), decisions.Refusal)) {
  let store = memory.new()
  let assert Ok(Nil) = receive(store, "fee-8")
  let down = model.failure(model.ProviderFailed("classifier", "down"))
  [
    classifier_failed(store, "fee-8", down),
    classifier_failed(store, "fee-8", down),
    classifier_failed(store, "fee-8", down),
    classifier_failed(store, "fee-8", down),
  ]
}
