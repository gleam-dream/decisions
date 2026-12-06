//// How a record ends by expiry: why (`ExpiryCause`).
////
//// An expectation ends one of five ways: it is recommended, or it lapses
//// (`DeadlinePassed`), is superseded (`Superseded`), withdrawn
//// (`Withdrawn`) or given up (`GaveUp`). The last four are expiry causes.
//// A recommendation that came after a lapse, a withdrawal or a give-up is
//// kept on the record, and the occurrence it began is `Expired` with that
//// cause. An occurrence that began can still expire: its validity passes
//// (`DeadlinePassed`), a newer event supersedes it (`Superseded`), or its
//// bundle recalls it (`Recalled`).
////
//// The cause of an ending lives here, apart from `decisions/vocabulary`,
//// because a give-up keeps the failure it gave up on, and the failure is
//// `decisions/model`'s (ADR 0092).
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/model.{type Failure, Failure}
import decisions/wire
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}

/// Why an occurrence, or the expectation before it, can no longer be
/// decided.
pub type ExpiryCause {
  /// Its deadline passed by the store clock: the expectation's
  /// `recommend_by` before anything was recommended, or the occurrence's
  /// validity before a verdict.
  DeadlinePassed
  /// A newer event about its subject superseded it.
  Superseded(event: String)
  /// A delegate occurrence whose bundle settled first (`decisions.recall`):
  /// nobody needs its judgment any more, and it returns nothing.
  Recalled
  /// The application ended the expectation before anything was
  /// recommended, with its reason.
  Withdrawn(reason: String)
  /// The application's try failed and it will not try again. The failure
  /// is the one it gave up on, kept on the ending whether or not a failed
  /// attempt was written for it.
  GaveUp(failure: Failure)
}

/// Tagged `deadline`, `superseded`, `recalled`, `withdrawn` or `gave_up`.
/// A give-up keeps its failure as a failed attempt does: the cause under
/// `failure`, then `evidence` and `reads`.
pub fn cause_to_json(cause: ExpiryCause) -> Json {
  case cause {
    DeadlinePassed -> wire.tagged("deadline", [])
    Superseded(event:) ->
      wire.tagged("superseded", [#("event", json.string(event))])
    Recalled -> wire.tagged("recalled", [])
    Withdrawn(reason:) ->
      wire.tagged("withdrawn", [#("reason", json.string(reason))])
    GaveUp(failure:) ->
      wire.tagged("gave_up", [
        #("failure", model.cause_to_json(failure.cause)),
        #("evidence", json.array(failure.evidence, wire.ref)),
        #("reads", wire.reads(failure.reads)),
      ])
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
    "withdrawn" -> {
      use reason <- decode.field("reason", decode.string)
      decode.success(Withdrawn(reason:))
    }
    "gave_up" -> {
      use cause <- decode.field("failure", model.cause_decoder())
      use evidence <- decode.field("evidence", decode.list(wire.ref_decoder()))
      use reads <- decode.field("reads", wire.stored_reads_decoder())
      decode.success(GaveUp(failure: Failure(cause:, evidence:, reads:)))
    }
    _ -> decode.failure(DeadlinePassed, "ExpiryCause")
  }
}

/// The cause as one line of text, for a log or an operator.
pub fn describe(cause: ExpiryCause) -> String {
  case cause {
    DeadlinePassed -> "its deadline passed"
    Superseded(event:) -> "superseded by " <> event
    Recalled -> "recalled by its bundle"
    Withdrawn(reason:) -> "withdrawn: " <> reason
    GaveUp(failure:) -> "gave up: " <> model.describe(failure.cause)
  }
}
