//// Carries the runs under way around the caller to another process, for
//// `decisions_otp`'s isolated child. Not for application use: what it
//// carries is the open runs' state in the calling process, so it holds only
//// while those runs last, and only in the process it is built in.

/// `body` as a function that runs inside the runs under way around the
/// caller now, from whichever process calls it: what it reads through the
/// sources those runs handed out is counted by them as if it ran here, and
/// a reporting model it runs stops them counting what it does not report,
/// for as long as the process that runs it lives. Build it in the process
/// that runs the model, while the model runs, and call it once, in a
/// process of its own: the reads an observed model received there are then
/// counted in the caller as they arrive, so they stay on the record when
/// that process is killed before it answers.
pub fn carried(body: fn() -> a) -> fn() -> a {
  let around = open_now()
  fn() { inside(around, body) }
}

/// The cells open around the caller now.
type Around

@external(erlang, "decisions_model_ffi", "open_now")
@external(javascript, "../../decisions_model_ffi.mjs", "open_now")
fn open_now() -> Around

/// Run `body` with `around` as the cells open around it, in this process.
@external(erlang, "decisions_model_ffi", "inside")
@external(javascript, "../../decisions_model_ffi.mjs", "inside")
fn inside(around: Around, body: fn() -> a) -> a
