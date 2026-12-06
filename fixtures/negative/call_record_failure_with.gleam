// Must not compile: 0.5.0's `record_failure_with`. Evidence goes on the
// `Failure` itself, which `settle` records with the try.
import decisions
import decisions/model
import decisions_usage/first_point

pub fn fail(tx, trigger, subject, exchange) {
  decisions.record_failure_with(
    first_point.desk(),
    tx,
    key: "fee-1",
    trigger:,
    about: subject,
    failure: model.failure(model.Raised("down")),
    evidence: [exchange],
  )
}
