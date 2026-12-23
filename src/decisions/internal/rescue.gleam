//// Turns a raise into a value, for the conformance check of a savepoint
//// whose body raises. Not for application use.

/// Run `body`; a raise becomes `Error(reason)`.
@external(erlang, "decisions_rescue_ffi", "rescue")
@external(javascript, "../../decisions_rescue_ffi.mjs", "rescue")
pub fn rescue(body: fn() -> a) -> Result(a, String)

/// Run `body`; when it raises, run `cleanup` and raise the same again.
@external(erlang, "decisions_rescue_ffi", "on_raise")
@external(javascript, "../../decisions_rescue_ffi.mjs", "on_raise")
pub fn on_raise(body: fn() -> a, cleanup: fn() -> b) -> a
