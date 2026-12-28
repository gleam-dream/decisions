//// What a scenario's run needs in a test.

import decisions_otp/store
import gleam/time/duration

/// Stop the reports of the processes a scenario kills.
@external(erlang, "decisions_otp_ffi", "quiet")
pub fn quiet() -> Nil

/// The store's defaults, with a retry backoff short enough for tests.
pub fn config() -> store.Config {
  store.Config(..store.defaults(), retry_backoff: duration.milliseconds(10))
}
