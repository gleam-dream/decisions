//// Work in flight is superseded too. A statement line arrives, and the
//// classifier takes a while to recommend a refund for it; meanwhile a
//// corrected statement arrives for the same company. The line's record is
//// expected in the transaction that received it, so the correction
//// supersedes it before it begins, and the classifier's late
//// recommendation is refused: nothing is shown or released. A classifier
//// that keeps failing spends the expectation's tries, and the failure of
//// the last ends the key given up: the job never counts its deliveries.
//// A line with nothing left to refund is abandoned, which is no failure.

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

/// What the classifier says about a statement line.
pub type Classified {
  /// It recommends refunding this much.
  Refunds(cents: Int)
  /// It could not classify the line.
  Down(model.Failure)
  /// The fee was paid back another way meanwhile: nothing is owed.
  AlreadyRefunded
}

/// The classifier's job: `work` takes the key's try in one transaction,
/// runs the classifier outside any transaction, and settles the try with
/// what it answered in another. It answers `Made(attempt:, occurrence:)`
/// when this delivery's refund recommendation was written,
/// `Tried(attempt:, outcome:, standing:)` for any other classification it
/// ran, and `Untried(standing:)` when the key was no longer open: a key
/// whose expectation ended answers `Untried(Ended(cause))`, and the
/// classifier never runs. A failure with
/// tries left leaves the key `Open` for the next delivery; the failure of
/// the last ends it `GaveUp(failure)`. A line with nothing left to refund
/// is abandoned: the key ends `Abandoned(reason)` and no failure is
/// written.
pub fn classify(
  store: Memory,
  fee: String,
  classifier: fn(String) -> Classified,
) -> Result(decisions.Worked(Refund), decisions.Refusal) {
  decisions.work(
    desk(),
    in: memory.transaction(store, _),
    key: clinic.key("refund:" <> fee),
    try: fn(_) {
      case classifier(fee) {
        Refunds(cents:) ->
          decisions.Recommend(decisions.proposal(
            context: Manifest(refs: [], renderer: "refund-1"),
            recommending: Recommendation(
              output: Refund(fee:, cents:),
              by: Classifier(name: "refund-classifier", version: "v5"),
              explanation: Receipt(Ref("classifier", fee, "1")),
              signals: [],
              reads: vocabulary.no_reads,
            ),
          ))
        Down(failure) -> decisions.Failed(failure)
        AlreadyRefunded -> decisions.Abandon("the fee was already refunded")
      }
    },
  )
}

// snips-end: expect-then-recommend

/// The whole topic: the line expected, the correction superseding it, and
/// the classifier's job finding the key ended before it runs.
pub fn run() -> #(
  Result(List(decisions.Key), decisions.Refusal),
  Result(decisions.Worked(Refund), decisions.Refusal),
) {
  let store = memory.new()
  let assert Ok(Nil) = receive(store, "fee-7")
  let superseded = correct(store)
  #(superseded, classify(store, "fee-7", fn(_) { Refunds(cents: 4000) }))
}

/// A classifier down for good: the line is expected with three tries, and
/// the third failure gives the key up. Each delivery's answer, in order.
pub fn run_down() -> List(Result(decisions.Worked(Refund), decisions.Refusal)) {
  let store = memory.new()
  let assert Ok(Nil) = receive(store, "fee-8")
  let down = fn(_) {
    Down(model.failure(model.ProviderFailed("classifier", "down")))
  }
  [
    classify(store, "fee-8", down),
    classify(store, "fee-8", down),
    classify(store, "fee-8", down),
    classify(store, "fee-8", down),
  ]
}

/// A line refunded another way before the classifier ran: the job
/// abandons the key, and a delivery again finds it ended.
pub fn run_refunded() -> List(
  Result(decisions.Worked(Refund), decisions.Refusal),
) {
  let store = memory.new()
  let assert Ok(Nil) = receive(store, "fee-9")
  let refunded = fn(_) { AlreadyRefunded }
  [classify(store, "fee-9", refunded), classify(store, "fee-9", refunded)]
}
