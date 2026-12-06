// Must not compile: 0.5.0's `expect_until`. A deadline is given on the
// `Expectation` (`recommend_by`, and `decided_by` for the decision).
import decisions
import decisions_usage/first_point

pub fn admit(tx, trigger, subject, closes) {
  decisions.expect_until(
    first_point.desk(),
    tx,
    key: "fee-1",
    trigger:,
    about: subject,
    valid_until: closes,
  )
}
