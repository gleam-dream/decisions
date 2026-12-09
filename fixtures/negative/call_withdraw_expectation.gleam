// Must not compile: `withdraw_expectation` is removed. Settle the key's
// try with `decisions.Abandon(reason)`.
import decisions

pub fn stop(desk, tx, key) {
  decisions.withdraw_expectation(desk, tx, key:, reason: "moot")
}
