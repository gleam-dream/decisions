// Must not compile: an expectation without a deadline. 0.6.0 removed
// `expect_unbounded`; every expectation is built with
// `decisions.expectation`, which takes the instant it must be met by.
import decisions
import decisions_usage/first_point

pub fn admit(tx, trigger, subject) {
  decisions.expect_unbounded(
    first_point.desk(),
    tx,
    key: "fee-1",
    trigger:,
    about: subject,
  )
}
