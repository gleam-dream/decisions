//// How a record ends by expiry: why (`ExpiryCause`), and when, before or
//// after its recommendation (`Ending`).
////
//// An expectation ends one of five ways: it is recommended, or it lapses
//// (`DeadlinePassed`), is superseded (`Superseded`), abandoned
//// (`Abandoned`) or given up (`GaveUp`). The last four are expiry causes.
//// A recommendation that came after a lapse, an abandon or a give-up is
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
  /// A try settled `Abandon(reason)`: the application stopped trying for
  /// a reason that is no failure, before anything was recommended.
  Abandoned(reason: String)
  /// A try failed and no other follows: the last of the expectation's
  /// tries failed, or the application gave up early. The failure is the
  /// one it ended on, kept on the ending whether or not a failed attempt
  /// was written for it.
  GaveUp(failure: Failure)
}

/// How a record ended by expiry, as its head keeps it.
///
/// Each stage admits only some causes, and `admits` says which:
/// `Abandoned` and `GaveUp` end only an expectation, `Recalled` ends only
/// an occurrence, and `DeadlinePassed` and `Superseded` end either. The
/// fold writes no other pair, `decoder` refuses one, and an adapter's head
/// holds an ending exactly when its status is `Expired` (a PostgreSQL head
/// written before its migration 5, or since by a node of the previous
/// release, holds none until a node of this release writes it again or it
/// is backfilled). One cause type serves both stages (ADR 0092 says why).
pub type Ending {
  /// The expectation ended before anything was recommended: it lapsed, was
  /// abandoned, given up or superseded. A recommendation that came after a
  /// lapse, an abandon or a give-up is kept, and the occurrence it began
  /// is `Expired` with this cause. A supersession admits none: a record
  /// with a recommendation after its supersession does not fold.
  BeforeRecommendation(cause: ExpiryCause)
  /// The occurrence expired after its recommendation: its validity passed
  /// before a verdict, a newer event superseded it while it waited, or its
  /// bundle recalled it.
  AfterRecommendation(cause: ExpiryCause)
}

/// Whether the ending's stage admits its cause.
pub fn admits(ending: Ending) -> Bool {
  case ending {
    BeforeRecommendation(cause: DeadlinePassed)
    | BeforeRecommendation(cause: Superseded(_))
    | BeforeRecommendation(cause: Abandoned(_))
    | BeforeRecommendation(cause: GaveUp(_))
    | AfterRecommendation(cause: DeadlinePassed)
    | AfterRecommendation(cause: Superseded(_))
    | AfterRecommendation(cause: Recalled) -> True
    BeforeRecommendation(cause: Recalled)
    | AfterRecommendation(cause: Abandoned(_))
    | AfterRecommendation(cause: GaveUp(_)) -> False
  }
}

/// Tagged `deadline`, `superseded`, `recalled`, `abandoned` or `gave_up`.
/// A give-up keeps its failure as a failed attempt does: the cause under
/// `failure`, then `evidence` and `reads`.
pub fn cause_to_json(cause: ExpiryCause) -> Json {
  case cause {
    DeadlinePassed -> wire.tagged("deadline", [])
    Superseded(event:) ->
      wire.tagged("superseded", [#("event", json.string(event))])
    Recalled -> wire.tagged("recalled", [])
    Abandoned(reason:) ->
      wire.tagged("abandoned", [#("reason", json.string(reason))])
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
    "abandoned" -> {
      use reason <- decode.field("reason", decode.string)
      decode.success(Abandoned(reason:))
    }
    "gave_up" -> {
      use cause <- decode.field("failure", model.cause_decoder())
      use evidence <- decode.field("evidence", decode.list(wire.ref_decoder()))
      use reads <- decode.field("reads", wire.reads_decoder())
      decode.success(GaveUp(failure: Failure(cause:, evidence:, reads:)))
    }
    _ -> decode.failure(DeadlinePassed, "ExpiryCause")
  }
}

/// An ending as a store keeps it:
/// `{"stage": "expectation" | "occurrence", "cause": <cause_to_json>}`.
/// The cause's own `t` is the name a query filters by.
pub fn to_json(ending: Ending) -> Json {
  let #(stage, cause) = case ending {
    BeforeRecommendation(cause:) -> #("expectation", cause)
    AfterRecommendation(cause:) -> #("occurrence", cause)
  }
  json.object([
    #("stage", json.string(stage)),
    #("cause", cause_to_json(cause)),
  ])
}

/// Decodes an ending written by `to_json`.
pub fn decoder() -> Decoder(Ending) {
  use stage <- decode.field("stage", decode.string)
  use cause <- decode.field("cause", cause_decoder())
  let ending = case stage {
    "expectation" -> Ok(BeforeRecommendation(cause:))
    "occurrence" -> Ok(AfterRecommendation(cause:))
    _ -> Error(Nil)
  }
  case ending {
    Ok(ending) ->
      case admits(ending) {
        True -> decode.success(ending)
        False -> decode.failure(ending, "a cause the ending's stage admits")
      }
    Error(Nil) ->
      decode.failure(BeforeRecommendation(cause:), "an ending stage")
  }
}

/// The cause as one line of text, for a log or an operator.
pub fn describe(cause: ExpiryCause) -> String {
  case cause {
    DeadlinePassed -> "its deadline passed"
    Superseded(event:) -> "superseded by " <> event
    Recalled -> "recalled by its bundle"
    Abandoned(reason:) -> "abandoned: " <> reason
    GaveUp(failure:) -> "gave up: " <> model.describe(failure.cause)
  }
}
