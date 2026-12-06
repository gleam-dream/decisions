//// How a record ends by expiry: why (`ExpiryCause`).
////
//// An occurrence that began can expire: its validity passes
//// (`DeadlinePassed`), a newer event supersedes it (`Superseded`), or its
//// bundle recalls it (`Recalled`). A record that has not begun ends the
//// same way when its own deadline passes or a newer event supersedes it.
////
//// The cause of an ending has a module of its own, apart from
//// `decisions/vocabulary`, so that a cause may carry what
//// `decisions/model` defines.
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/wire
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}

/// Why an occurrence, or the record before it, can no longer be decided.
pub type ExpiryCause {
  /// Its deadline passed by the store clock.
  DeadlinePassed
  /// A newer event about its subject superseded it.
  Superseded(event: String)
  /// A delegate occurrence whose bundle settled first (`decisions.recall`):
  /// nobody needs its judgment any more, and it returns nothing.
  Recalled
}

/// Tagged `deadline`, `superseded` or `recalled`.
pub fn cause_to_json(cause: ExpiryCause) -> Json {
  case cause {
    DeadlinePassed -> wire.tagged("deadline", [])
    Superseded(event:) ->
      wire.tagged("superseded", [#("event", json.string(event))])
    Recalled -> wire.tagged("recalled", [])
  }
}

/// Decodes an `ExpiryCause` written by `cause_to_json`.
pub fn cause_decoder() -> Decoder(ExpiryCause) {
  use tag <- decode.field("t", decode.string)
  case tag {
    "deadline" -> decode.success(DeadlinePassed)
    "recalled" -> decode.success(Recalled)
    "superseded" -> {
      use event <- decode.field("event", decode.string)
      decode.success(Superseded(event:))
    }
    _ -> decode.failure(DeadlinePassed, "ExpiryCause")
  }
}
