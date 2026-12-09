import decisions/model
import decisions/store
import gleam/option.{None, Some}

/// Failed attempts count at least one: a store cannot be handed a count
/// of none, or fewer, with a cause, so every adapter keeps the same heads.
pub fn failures_count_at_least_one_test() {
  let down = model.Raised("down")
  assert store.failures(count: 0, last: down) == Error(Nil)
  assert store.failures(count: -1, last: down) == Error(Nil)
  let assert Ok(one) = store.failures(count: 1, last: down)
  assert store.failure_count(one) == 1
  assert store.last_failure(one) == down
  assert store.failed_attempts(Some(one)) == 1
  assert store.failed_attempts(None) == 0
}
