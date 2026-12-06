// Must not compile: a failure recorded for a key nothing expects. A
// failed try is settled with the `Attempt` only `attempt` or `expect` give.
import decisions
import decisions/model
import decisions_usage/first_point

pub fn fail(tx, trigger, subject) {
  decisions.record_failure(
    first_point.desk(),
    tx,
    key: "fee-1",
    trigger:,
    about: subject,
    failure: model.failure(model.Raised("down")),
  )
}
