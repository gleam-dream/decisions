// Must not compile: `model.retryable` is renamed `model.repeat_may_differ`,
// whose name states its scope: whether repeating the same call may answer
// differently. It says nothing about a fresh attempt or the expectation.
import decisions/model

pub fn again(cause: model.Cause) -> Bool {
  model.retryable(cause)
}
