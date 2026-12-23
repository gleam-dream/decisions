//// The functions of `decisions_test_ffi` that several tests call.

/// A counter every process can bump.
pub type Counter

@external(erlang, "decisions_test_ffi", "new_counter")
pub fn new_counter() -> Counter

/// Add one, and answer the new count.
@external(erlang, "decisions_test_ffi", "next")
pub fn next(counter: Counter) -> Int

/// Keep one value in this process, for `unstash`.
@external(erlang, "decisions_test_ffi", "stash")
pub fn stash(value: a) -> Nil

/// The value `stash` kept last. Its type is the caller's claim: annotate it.
@external(erlang, "decisions_test_ffi", "unstash")
pub fn unstash() -> a
