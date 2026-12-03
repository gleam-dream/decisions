//// A model is a function of a context and the sources it may read. It has
//// no other way to the world that `decisions` hands out, so the same
//// function runs in production, where sources capture what they read, and
//// under replay, where the record answers.
////
//// `run` is the only way to call a model. It puts the reads the model
//// received on its recommendation, so the record says what the model had:
////
//// - A model built with `new`, `over` or `cascade` is **observed**: every
////   read that `Sources.read` answered while the model ran is recorded.
////   This is right for a model that uses every answer it asks for, such as
////   one provider call or a rule.
//// - A model built with `reporting` **reports** what it received in its
////   recommendation's `reads`, and that report is believed. An agent loop
////   whose tool can read and then fail uses this, so that a read the model
////   never received is never on the record.
////
//// Reads are kept as received: in order, and a read made twice twice. A
//// model that fails keeps the reads it received before it failed on its
//// failure (`WithReads`), so a failed attempt's record says what it had.
////
//// `run` also contains a model that raises: the caller gets
//// `Error(Raised(..))`, nothing the run set up is left behind, and a read
//// made after the model returned answers without being recorded.
////
//// ```gleam
//// import decisions/model
////
//// let accountant =
////   model.over(read_brief, fn(brief) { Ok(recommend_code(brief)) })
//// let assert Ok(recommendation) = model.run(accountant, context, sources)
//// ```
////
//// `capture` stores what an outside system returned as evidence before the
//// model sees it, which is what makes a decision replayable without that
//// system.
////
//// Target-independent: builds for Erlang and JavaScript, with a small
//// foreign function on each for `run`.

import decisions/vocabulary.{
  type Abstention, type Explanation, type Manifest, type Recommendation,
  type Ref, Abstention, Cascaded, Recommendation, Ref,
}
import decisions/wire
import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}

/// Why a model has no recommendation. A caller decides on a retry from the
/// variant, never from text; `retryable` says which ones a retry can help.
pub type Failure {
  /// The record holds no answer for this read or reference. Under replay
  /// the example is unanswerable; a retry cannot help.
  NotRecorded(read: String, argument: String)
  /// A source failed to answer a read or resolve a reference. A retry may
  /// help.
  ReadFailed(read: String, argument: String, reason: String)
  /// The model did not answer within its deadline. A retry may help.
  Deadline(after: Duration)
  /// The model raised. A retry may help.
  Raised(reason: String)
  /// The model's provider could not be reached or answered with an error:
  /// a transport failure, a timeout at the provider, a 5xx. A retry may
  /// help.
  ProviderFailed(provider: String, reason: String)
  /// The model answered with something that does not decode as the
  /// output. A retry may help.
  Undecodable(reason: String)
  /// The model declined to recommend, or no stage of a cascade answered. A
  /// retry with the same context cannot help.
  Declined(reason: String)
  /// `failure`, pointing at evidence the model stored about it, such as
  /// the provider exchange that did not decode. Build it with
  /// `with_evidence`; `decisions.record_failure` records the evidence on
  /// the failed attempt.
  WithEvidence(failure: Failure, evidence: List(Ref))
  /// `failure`, with the reads the model received before it failed, in
  /// the order received. `run` adds the reads it observed; a reporting
  /// model reports its own with `with_reads`. `decisions.record_failure`
  /// records them on the failed attempt.
  WithReads(failure: Failure, reads: List(Ref))
}

/// Whether trying the same model on the same context again can give a
/// different answer.
pub fn retryable(failure: Failure) -> Bool {
  case failure {
    ReadFailed(..)
    | ProviderFailed(..)
    | Deadline(_)
    | Raised(_)
    | Undecodable(_) -> True
    NotRecorded(..) | Declined(_) -> False
    WithEvidence(failure:, ..) | WithReads(failure:, ..) -> retryable(failure)
  }
}

/// The failure as one line of text, for a log or an operator.
pub fn describe(failure: Failure) -> String {
  case failure {
    NotRecorded(read:, argument:) ->
      "not recorded: " <> read <> "(" <> argument <> ")"
    ReadFailed(read:, argument:, reason:) ->
      "read " <> read <> "(" <> argument <> ") failed: " <> reason
    Deadline(after:) ->
      "no answer within "
      <> int.to_string(duration.to_milliseconds(after))
      <> " ms"
    Raised(reason:) -> "the model raised: " <> reason
    ProviderFailed(provider:, reason:) ->
      "the provider " <> provider <> " failed: " <> reason
    Undecodable(reason:) -> "the answer does not decode: " <> reason
    Declined(reason:) -> "the model declined: " <> reason
    WithEvidence(failure:, ..) | WithReads(failure:, ..) -> describe(failure)
  }
}

/// How a reference is resolved to the content it names, as it was read:
/// from the store's evidence or the application's immutable data. The card
/// (`decisions/view`) and the export (`decisions/learning.Archive`) take
/// the same type. A reference the source does not hold is `NotRecorded`.
pub type Resolver =
  fn(Ref) -> Result(String, Failure)

/// `failure`, pointing at evidence the model stored about it. Evidence on
/// a failure that already carries some is added to it.
pub fn with_evidence(failure: Failure, evidence: List(Ref)) -> Failure {
  case failure {
    WithEvidence(failure: inner, evidence: earlier) ->
      WithEvidence(failure: inner, evidence: list.append(earlier, evidence))
    _ -> WithEvidence(failure:, evidence:)
  }
}

/// The evidence a failure points at; empty for a failure without any.
pub fn evidence_of(failure: Failure) -> List(Ref) {
  case failure {
    WithEvidence(failure:, evidence:) ->
      list.append(evidence_of(failure), evidence)
    WithReads(failure:, ..) -> evidence_of(failure)
    _ -> []
  }
}

/// `failure`, with reads the model received before it failed, after any
/// it already carries. A reporting model (`reporting`, `over_reporting`)
/// that fails reports what it received this way; `run` does it for an
/// observed model. With no reads, the failure is returned unchanged.
pub fn with_reads(failure: Failure, reads: List(Ref)) -> Failure {
  case failure, reads {
    _, [] -> failure
    WithReads(failure: inner, reads: earlier), _ ->
      WithReads(failure: inner, reads: list.append(earlier, reads))
    WithEvidence(failure: inner, evidence:), _ ->
      WithEvidence(failure: with_reads(inner, reads), evidence:)
    _, _ -> WithReads(failure:, reads:)
  }
}

/// The reads a failed model received before it failed, in the order
/// received; empty for a failure without any.
pub fn reads_of(failure: Failure) -> List(Ref) {
  case failure {
    WithReads(failure:, reads:) -> list.append(reads_of(failure), reads)
    WithEvidence(failure:, ..) -> reads_of(failure)
    _ -> []
  }
}

/// The failure itself, without the evidence it points at or the reads it
/// carries: the cause to decide on.
pub fn without_evidence(failure: Failure) -> Failure {
  case failure {
    WithEvidence(failure:, ..) | WithReads(failure:, ..) ->
      without_evidence(failure)
    _ -> failure
  }
}

/// `failure` without the reads it carries, keeping its evidence.
fn without_reads(failure: Failure) -> Failure {
  case failure {
    WithReads(failure:, ..) -> without_reads(failure)
    WithEvidence(failure:, evidence:) ->
      WithEvidence(failure: without_reads(failure), evidence:)
    _ -> failure
  }
}

/// `failure` with `reads` received before the reads it already carries.
fn after_reads(reads: List(Ref), failure: Failure) -> Failure {
  with_reads(without_reads(failure), merged(reads, reads_of(failure)))
}

/// What a read returned, and the reference to the evidence that holds it.
pub type Captured {
  Captured(ref: Ref, body: String)
}

/// Everything a model may read.
pub type Sources {
  Sources(
    /// The content of a reference in the context.
    resolve: fn(Ref) -> Result(String, Failure),
    /// A named read beyond the context, with one argument. It returns the
    /// content with the reference to the evidence that holds it.
    read: fn(String, String) -> Result(Captured, Failure),
  )
}

type Counting {
  Observed
  Reported
}

/// A rule, a classifier, one provider call, an agent, or a cascade of them.
/// Call one with `run`.
pub opaque type Model(output) {
  Model(
    counting: Counting,
    call: fn(Manifest, Sources) -> Result(Recommendation(output), Failure),
  )
}

/// An observed model. The reads it receives through `Sources.read` are
/// recorded by `run`; any reads the recommendation already names are kept
/// beside them.
pub fn new(
  call: fn(Manifest, Sources) -> Result(Recommendation(output), Failure),
) -> Model(output) {
  Model(counting: Observed, call:)
}

/// A model that reports the reads it received in its recommendation's
/// `reads`. `run` believes the report and records nothing it observed.
pub fn reporting(
  call: fn(Manifest, Sources) -> Result(Recommendation(output), Failure),
) -> Model(output) {
  Model(counting: Reported, call:)
}

/// One step of a cascade: it recommends, or abstains with `None` or by
/// declining (`Declined`). A stage whose recommendation or failure names
/// its reads is believed, as `run` is for the model `stage` wraps; the
/// reads of one that names none are observed.
pub type Stage(output) =
  fn(Manifest, Sources) -> Result(Option(Recommendation(output)), Failure)

/// A model whose first answering stage recommends. That stage's own
/// recommender is kept, so the record shows which stage answered, and only
/// the reads that stage received are on the recommendation. When stages
/// abstained before it, the explanation is `vocabulary.Cascaded`: each
/// abstaining stage in order, with the reads it received and the reason
/// it declined, around the answering stage's own explanation. A cascade
/// whose first stage answers has that stage's explanation unchanged. When
/// no stage answers the failure is `Declined`, carrying every read the
/// stages received. Any other failure of a stage stops the cascade,
/// carrying the reads received so far, and so does a decline backed by
/// evidence (`with_evidence`), so that the evidence stays on the record.
pub fn cascade(stages: List(Stage(output))) -> Model(output) {
  reporting(fn(context, sources) { first(stages, context, sources, [], []) })
}

fn first(
  stages: List(Stage(output)),
  context: Manifest,
  sources: Sources,
  abstained: List(Abstention),
  received: List(Ref),
) -> Result(Recommendation(output), Failure) {
  let abstain = fn(rest, reads, reason) {
    first(
      rest,
      context,
      sources,
      [Abstention(reads:, reason:), ..abstained],
      list.append(received, reads),
    )
  }
  case stages {
    [] ->
      Error(with_reads(Declined("no stage of the cascade answered"), received))
    [stage, ..rest] ->
      case observing(sources, fn(observed) { stage(context, observed) }) {
        Error(failure) -> Error(after_reads(received, failure))
        Ok(#(Error(failure), observed)) -> {
          // A stage whose failure names its reads is believed, as `run` is
          // for the model `stage` wraps; one that names none is observed.
          let reads = case reads_of(failure) {
            [] -> observed
            named -> named
          }
          case without_evidence(failure), evidence_of(failure) {
            // A decline the model backed with evidence stops the cascade,
            // so the evidence stays on the record.
            Declined(reason:), [] -> abstain(rest, reads, Some(reason))
            _, _ ->
              Error(with_reads(
                without_reads(failure),
                list.append(received, reads),
              ))
          }
        }
        Ok(#(Ok(None), reads)) -> abstain(rest, reads, None)
        Ok(#(Ok(Some(recommendation)), observed)) -> {
          // A stage that names its reads is believed, as `run` is for the
          // model `stage` wraps; one that names none is observed.
          let recommendation = case recommendation.reads {
            [] -> with_reads_on(recommendation, observed)
            _ -> recommendation
          }
          Ok(case abstained {
            [] -> recommendation
            _ ->
              Recommendation(
                ..recommendation,
                explanation: Cascaded(
                  abstained: list.reverse(abstained),
                  answer: recommendation.explanation,
                ),
              )
          })
        }
      }
  }
}

/// How a point reads its context into a value of its own type. The same
/// function serves the model (through `over`), the card
/// (`decisions/view.context`), the export and a replay, so all of them
/// receive the same value.
pub type Reader(context) =
  fn(Manifest, Sources) -> Result(context, Failure)

/// An observed model that decides from a typed context read by `reader`.
pub fn over(
  reader: Reader(context),
  decide: fn(context) -> Result(Recommendation(output), Failure),
) -> Model(output) {
  new(fn(manifest, sources) { result.try(reader(manifest, sources), decide) })
}

/// A reporting model that decides from a typed context: the reads
/// `reader` makes are observed (a reader uses every answer it asks for),
/// and `decide` reports the reads its own loop received in its
/// recommendation's `reads`. Both are recorded, and nothing else. This is
/// the shape of an agent whose tools can read and then fail.
pub fn over_reporting(
  reader: Reader(context),
  decide: fn(context) -> Result(Recommendation(output), Failure),
) -> Model(output) {
  reporting(fn(manifest, sources) {
    case observing(sources, fn(observed) { reader(manifest, observed) }) {
      Error(failure) -> Error(failure)
      Ok(#(Error(failure), read)) -> Error(after_reads(read, failure))
      Ok(#(Ok(context), read)) ->
        // `decide` is observed only to keep the reader's reads when it
        // raises; what it observed is not counted (it reports).
        case observing(sources, fn(_) { decide(context) }) {
          Ok(#(Ok(recommendation), _)) ->
            Ok(
              Recommendation(
                ..recommendation,
                reads: merged(read, recommendation.reads),
              ),
            )
          Ok(#(Error(failure), _)) -> Error(after_reads(read, failure))
          Error(raised) -> Error(after_reads(read, without_reads(raised)))
        }
    }
  })
}

/// Run a model on a context and put the reads it received on its
/// recommendation, as received: in order, and a read made twice twice. A
/// model that fails keeps them too: an observed model's failure carries
/// the reads it received before it failed (`WithReads`, read with
/// `reads_of`), and a reporting model's failure carries what it reported
/// with `with_reads`. A model that raises gives `Error(Raised(reason))`,
/// with the reads an observed model received before it raised. Match a
/// failure's cause through `without_evidence`.
pub fn run(
  model: Model(output),
  context: Manifest,
  sources: Sources,
) -> Result(Recommendation(output), Failure) {
  case observing(sources, fn(observed) { model.call(context, observed) }) {
    Error(failure) ->
      Error(case model.counting {
        // A reporting model that raised reported nothing, and what it
        // observed may hold reads it never received (ADR 0009).
        Reported -> without_reads(failure)
        Observed -> failure
      })
    Ok(#(Error(failure), observed)) ->
      Error(case model.counting {
        Reported -> failure
        Observed ->
          with_reads(
            without_reads(failure),
            in_order(named: reads_of(failure), observed:),
          )
      })
    Ok(#(Ok(recommendation), observed)) ->
      Ok(case model.counting {
        Reported -> recommendation
        Observed -> with_reads_on(recommendation, observed)
      })
  }
}

/// The recommendation with the reads it names and the reads observed. A
/// read it names and was also observed is one read, so a model that runs
/// another model inside it, whose recommendation names its own reads, does
/// not count them twice; and a read of a cascade stage that abstained,
/// which its explanation holds, is not put on the recommendation.
fn with_reads_on(
  recommendation: Recommendation(output),
  observed: List(Ref),
) -> Recommendation(output) {
  let observed =
    without_each(observed, abstained_reads(recommendation.explanation))
  Recommendation(
    ..recommendation,
    reads: in_order(named: recommendation.reads, observed:),
  )
}

/// The reads named and not observed first, then every observed read in
/// the order observed: a read named and observed counts once, in its
/// observed place.
fn in_order(named named: List(Ref), observed observed: List(Ref)) -> List(Ref) {
  list.append(without_each(named, observed), observed)
}

/// The reads of the cascade stages that abstained, in the order received.
fn abstained_reads(explanation: Explanation) -> List(Ref) {
  case explanation {
    Cascaded(abstained:, answer:) ->
      list.flat_map(abstained, fn(stage) { stage.reads })
      |> list.append(abstained_reads(answer))
    _ -> []
  }
}

/// `named`, then each of `observed` that `named` does not already account
/// for, counting repeats: a read named once and observed twice is kept
/// twice.
fn merged(named: List(Ref), observed: List(Ref)) -> List(Ref) {
  list.append(named, without_each(observed, named))
}

/// `from` without one occurrence of each of `taken`.
fn without_each(from: List(Ref), taken: List(Ref)) -> List(Ref) {
  list.fold(taken, from, fn(left, ref) { without_one(left, ref, []) })
}

fn without_one(left: List(Ref), ref: Ref, before: List(Ref)) -> List(Ref) {
  case left {
    [] -> list.reverse(before)
    [first, ..rest] if first == ref -> list.append(list.reverse(before), rest)
    [first, ..rest] -> without_one(rest, ref, [first, ..before])
  }
}

/// Run `body` with sources that note every read they answer, and return
/// what it returned with those reads. A raise becomes `Raised`, carrying
/// the reads noted before it, with its reason cut to `max_reason_bytes`:
/// the reason is kept on the record, and a model may raise with a whole
/// response body or state.
fn observing(
  sources: Sources,
  body: fn(Sources) -> a,
) -> Result(#(a, List(Ref)), Failure) {
  with_cell(fn(cell) {
    body(
      Sources(resolve: sources.resolve, read: fn(name, argument) {
        use captured <- result.map(sources.read(name, argument))
        push(cell, captured.ref)
        captured
      }),
    )
  })
  |> result.map_error(fn(raised) {
    let #(reason, reads) = raised
    with_reads(Raised(bounded(reason)), reads)
  })
}

/// The most bytes of a raise's reason the record keeps.
pub const max_reason_bytes = 1024

/// `reason` cut to at most `max_reason_bytes`, on a character boundary,
/// with an ellipsis when it was cut.
fn bounded(reason: String) -> String {
  case string.byte_size(reason) <= max_reason_bytes {
    True -> reason
    False -> take(string.to_graphemes(reason), max_reason_bytes - 3, "") <> "…"
  }
}

fn take(graphemes: List(String), budget: Int, kept: String) -> String {
  case graphemes {
    [first, ..rest] ->
      case string.byte_size(first) <= budget {
        True -> take(rest, budget - string.byte_size(first), kept <> first)
        False -> kept
      }
    [] -> kept
  }
}

/// Sources that answer from a record and from nothing else. A reference or
/// a read the record does not hold is `NotRecorded`. When the record holds
/// several reads of one name and argument, the last one answers every
/// time: it is the latest the model received. So a model that read the
/// same thing twice and saw it change replays with the later content both
/// times.
pub fn recorded(
  context context: List(#(Ref, String)),
  reads reads: List(#(Ref, String)),
) -> Sources {
  Sources(
    resolve: fn(ref) {
      list.key_find(context, ref)
      |> result.replace_error(NotRecorded(read: ref.kind, argument: ref.id))
    },
    read: fn(name, argument) {
      list.reverse(reads)
      |> list.find(fn(pair) {
        { pair.0 }.kind == name && { pair.0 }.id == argument
      })
      |> result.map(fn(pair) { Captured(ref: pair.0, body: pair.1) })
      |> result.replace_error(NotRecorded(read: name, argument:))
    },
  )
}

// -- Evidence ---------------------------------------------------------------------

/// Where captured responses are kept, in the caller's transaction. Evidence
/// is never changed: a reference names one content.
pub type Evidence(tx) {
  Evidence(
    put: fn(tx, Ref, String) -> Result(Nil, String),
    get: fn(tx, Ref) -> Result(String, String),
  )
}

/// Read `request` from `source` through `fetch`, store the response as
/// evidence under a reference that names its content, and only then
/// return it. A failed fetch stores nothing.
pub fn capture(
  evidence: Evidence(tx),
  tx: tx,
  source source: String,
  request request: String,
  fetch fetch: fn() -> Result(String, String),
) -> Result(Captured, String) {
  use body <- result.try(fetch())
  let ref = Ref(kind: source, id: request, revision: digest(body))
  use Nil <- result.try(evidence.put(tx, ref, body))
  Ok(Captured(ref:, body:))
}

/// The revision `capture` gives a content: the SHA-256 of its text, in
/// lowercase hexadecimal. Equal bodies give equal revisions and different
/// bodies, in practice, different ones. A `latest` function for drift reads
/// the content as it is now and returns `digest` of it, so it follows the
/// same rule as the capture.
pub fn digest(body: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(body))
  |> bit_array.base16_encode
  |> string.lowercase
}

/// A model as one stage of a cascade: it answers with its recommendation,
/// a model that declines (`Declined`) abstains with its reason on the
/// record, and any other failure stops the cascade. Its reads are counted
/// as the model's own are: observed or reported. The stage returns the
/// model's failure as `run` gave it, so outside a cascade a decline is
/// `Error`, not `Ok(None)`.
pub fn stage(model: Model(output)) -> Stage(output) {
  fn(context, sources) { run(model, context, sources) |> result.map(Some) }
}

type Cell

@external(erlang, "decisions_model_ffi", "with_cell")
@external(javascript, "../decisions_model_ffi.mjs", "with_cell")
fn with_cell(
  body: fn(Cell) -> a,
) -> Result(#(a, List(Ref)), #(String, List(Ref)))

@external(erlang, "decisions_model_ffi", "push")
@external(javascript, "../decisions_model_ffi.mjs", "push")
fn push(cell: Cell, ref: Ref) -> Nil

// -- As data ----------------------------------------------------------------------

/// A failure as JSON, as a failed attempt's entry keeps it.
pub fn failure_to_json(failure: Failure) -> Json {
  case failure {
    WithEvidence(failure:, evidence:) ->
      wire.tagged("with_evidence", [
        #("failure", failure_to_json(failure)),
        #("evidence", json.array(evidence, wire.ref)),
      ])
    WithReads(failure:, reads:) ->
      wire.tagged("with_reads", [
        #("failure", failure_to_json(failure)),
        #("reads", json.array(reads, wire.ref)),
      ])
    NotRecorded(read:, argument:) ->
      wire.tagged("not_recorded", [
        #("read", json.string(read)),
        #("argument", json.string(argument)),
      ])
    ReadFailed(read:, argument:, reason:) ->
      wire.tagged("read_failed", [
        #("read", json.string(read)),
        #("argument", json.string(argument)),
        #("reason", json.string(reason)),
      ])
    Deadline(after:) ->
      wire.tagged("deadline", [
        #("after_ms", json.int(duration.to_milliseconds(after))),
      ])
    Raised(reason:) -> wire.tagged("raised", [#("reason", json.string(reason))])
    ProviderFailed(provider:, reason:) ->
      wire.tagged("provider_failed", [
        #("provider", json.string(provider)),
        #("reason", json.string(reason)),
      ])
    Undecodable(reason:) ->
      wire.tagged("undecodable", [#("reason", json.string(reason))])
    Declined(reason:) ->
      wire.tagged("declined", [#("reason", json.string(reason))])
  }
}

/// Decodes a failure written by `failure_to_json`.
pub fn failure_decoder() -> Decoder(Failure) {
  use tag <- decode.field("t", decode.string)
  case tag {
    "with_evidence" -> {
      use failure <- decode.field("failure", failure_decoder())
      use evidence <- decode.field("evidence", decode.list(wire.ref_decoder()))
      decode.success(WithEvidence(failure:, evidence:))
    }
    "with_reads" -> {
      use failure <- decode.field("failure", failure_decoder())
      use reads <- decode.field("reads", decode.list(wire.ref_decoder()))
      decode.success(WithReads(failure:, reads:))
    }
    "not_recorded" -> {
      use read <- decode.field("read", decode.string)
      use argument <- decode.field("argument", decode.string)
      decode.success(NotRecorded(read:, argument:))
    }
    "read_failed" -> {
      use read <- decode.field("read", decode.string)
      use argument <- decode.field("argument", decode.string)
      use reason <- decode.field("reason", decode.string)
      decode.success(ReadFailed(read:, argument:, reason:))
    }
    "deadline" -> {
      use after <- decode.field("after_ms", decode.int)
      decode.success(Deadline(duration.milliseconds(after)))
    }
    "provider_failed" -> {
      use provider <- decode.field("provider", decode.string)
      use reason <- decode.field("reason", decode.string)
      decode.success(ProviderFailed(provider:, reason:))
    }
    "raised" -> {
      use reason <- decode.field("reason", decode.string)
      decode.success(Raised(reason:))
    }
    "undecodable" -> {
      use reason <- decode.field("reason", decode.string)
      decode.success(Undecodable(reason:))
    }
    "declined" -> {
      use reason <- decode.field("reason", decode.string)
      decode.success(Declined(reason:))
    }
    _ -> decode.failure(Declined(""), "Failure")
  }
}
