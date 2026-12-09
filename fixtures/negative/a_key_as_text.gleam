// Must not compile: a key given as text. A key is a `decisions.Key`, made
// with `decisions.key`, which refuses the text no store can hold.
import decisions
import decisions_usage/first_point

pub fn admit(tx, expectation) {
  decisions.expect(first_point.desk(), tx, key: "fee-1", expectation:)
}
