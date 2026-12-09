//// A model is a function of a context and the sources it may read. It has
//// no other way to the world that `decisions` hands out, so the same
//// function runs in production, where sources capture what they read, and
//// under replay, where the record answers.
////
//// `run` is the only way to call a model. It puts the reads the model
//// received on its recommendation, so the record says what the model had:
////
//// - A model built with `new` or `over` is **observed**: every read that
////   `Sources.read` answered while the model ran is recorded. This is
////   right for a model that uses every answer it asks for, such as one
////   provider call or a rule.
//// - A model built with `reporting` **reports** what it received in its
////   recommendation's `reads`, and that report is believed, also when it
////   is empty. An agent loop whose tool can read and then fail uses this,
////   so that a read the model never received is never on the record.
//// - A `cascade` runs models in order, and each is counted as its own
////   constructor says.
////
//// Each read is kept once, in the order first received. A model that
//// fails keeps the reads it received before it failed on its failure
//// (`Failure.reads`), so a failed attempt's record says what it had.
////
//// A run reads a snapshot. Within one `run`, a read of a name and argument
//// that already answered answers again with the content it gave first,
//// wherever it is made: in a later stage of a cascade, in a model run
//// inside the model, in a tool's process or in an isolated child that
//// calls the same `Sources`. A read that failed is not remembered, so a
//// retry receives what the source answers then. A model that must see a
//// value change within one run reads it under another argument, such as
//// `read("job", id <> "#3")`. So one run never receives two contents for
//// one read, and a replay that answers a read by its name and argument
//// gives every reader what it received.
////
//// `run` also contains a model that raises: the caller gets a failure
//// whose cause is `Raised`, nothing the run set up is left behind, and a read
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
  type Abstention, type Manifest, type Reads, type Recommendation, type Ref,
  Abstention, Cascaded, Recommendation, Ref,
}
import decisions/wire
import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}

/// Why a model has no recommendation, or a source no answer. A caller
/// decides from the variant, never from text; `repeat_may_differ` says
/// which ones a repeated call can answer differently.
pub type Cause {
  /// The record holds no answer for this read or reference. Under replay
  /// the example is unanswerable; repeating the call cannot help.
  NotRecorded(read: String, argument: String)
  /// A source failed to answer a read or resolve a reference. Repeating the call
  /// may answer differently.
  ReadFailed(read: String, argument: String, reason: String)
  /// The model did not answer within its deadline. Repeating the call may answer differently.
  Deadline(after: Duration)
  /// The model raised. Repeating the call may answer differently.
  Raised(reason: String)
  /// The model's provider could not be reached or answered with an error:
  /// a transport failure, a timeout at the provider, a 5xx. Repeating the call
  /// may answer differently.
  ProviderFailed(provider: String, reason: String)
  /// The model answered with something that does not decode as the
  /// output. Repeating the call may answer differently.
  Undecodable(reason: String)
  /// The model declined to recommend, or no stage of a cascade answered. Repeating
  /// the call cannot help.
  Declined(reason: String)
  /// The reads of one run give the read `read(argument)` two contents: a
  /// model reported, or named without observing it, a read the run answered
  /// at a revision other than the library's reference for that answer;
  /// received it from two worlds, such as through sources of its own in a
  /// run inside the run; or named a read the run never answered at two
  /// revisions. No replay could give each reader what it received, so
  /// the run fails and keeps no reads. `repeat_may_differ` says no: a retry of a
  /// non-deterministic agent may well come back clean, but the cause is in
  /// how the model reads or reports, which a retry leaves as it is, and
  /// retrying would hide it.
  Contradicted(read: String, argument: String)
}

/// A model, or a source it reads, that failed: why, and what the model had
/// when it did. A source and a model share the type, so a model passes a
/// source's failure on with `result.try`. `failure(cause)` builds one with
/// nothing else to say.
pub type Failure {
  Failure(
    /// Why. Decide on it, and on nothing else.
    cause: Cause,
    /// Evidence the model stored about the failure, such as the provider
    /// exchange that did not decode. `decisions.settle` records it on the
    /// failed attempt.
    evidence: List(Ref),
    /// The reads the model received before it failed, each once, in the
    /// order received. `run` sets them for an observed model; a reporting
    /// model names its own. `decisions.settle` records them on the failed
    /// attempt, apart from the evidence.
    reads: Reads,
  )
}

/// A failure with this cause, no evidence and no reads.
pub fn failure(cause: Cause) -> Failure {
  Failure(cause:, evidence: [], reads: vocabulary.no_reads)
}

/// Whether repeating the same call, the same model on the same context and
/// sources, may give a different answer. Its scope is that one call. It
/// says nothing about a fresh attempt, which may read another context or
/// run another model, nor about the expectation: whether and when to try
/// again are the application's, and an expectation ends only when its last
/// try fails, the application settles a try `GaveUp` or withdraws it, or
/// its `recommend_by` passes (ADR 0095, ADR 0100).
pub fn repeat_may_differ(cause: Cause) -> Bool {
  case cause {
    ReadFailed(..)
    | ProviderFailed(..)
    | Deadline(_)
    | Raised(_)
    | Undecodable(_) -> True
    NotRecorded(..) | Declined(_) | Contradicted(..) -> False
  }
}

/// The cause as one line of text, for a log or an operator.
pub fn describe(cause: Cause) -> String {
  case cause {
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
    Contradicted(read:, argument:) ->
      "the run received two contents for " <> read <> "(" <> argument <> ")"
  }
}

/// How a reference is resolved to the content it names, as it was read:
/// from the store's evidence or the application's immutable data. The card
/// (`decisions/view`) and the export (`decisions/learning.Archive`) take
/// the same type. A reference the source does not hold is `NotRecorded`.
pub type Resolver =
  fn(Ref) -> Result(String, Failure)

/// Everything a model may read.
pub type Sources {
  Sources(
    /// The content of a reference in the context.
    resolve: fn(Ref) -> Result(String, Failure),
    /// A named read beyond the context, with one argument: the content it
    /// returned. The library names the read itself, by the name and
    /// argument it was called with and the digest of the content
    /// (`reference`), so a read cannot be recorded under another read's
    /// name. Keep the content as evidence under that reference before
    /// returning it, so the record can be resolved later: `capture` does.
    read: fn(String, String) -> Result(String, Failure),
  )
}

/// The reference the library gives a read of `name` with `argument` that
/// returned `content`: the read's name as its kind, its argument as its id,
/// and `digest(content)` as its revision. `capture` stores evidence under
/// it, and the record names the read by it.
pub fn reference(
  name name: String,
  argument argument: String,
  content content: String,
) -> Ref {
  Ref(kind: name, id: argument, revision: digest(content))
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

/// A model whose stages are models, tried in order: the first that
/// recommends answers. A stage abstains by declining: it fails with the
/// cause `Declined` and names no evidence, and the next stage runs. Any
/// other failure of a stage stops the cascade, and so does a decline that
/// names evidence, so that the evidence stays on the record.
///
/// Each stage is run as `run` runs it, so its reads are counted as its own
/// constructor says: observed for `new` and `over`, reported and believed
/// for `reporting` and `over_reporting`, also when it reports none. The
/// answering stage's own recommender is kept, so the record shows which
/// stage answered, and only the reads that stage received are on the
/// recommendation. When stages abstained before it, the explanation is
/// `vocabulary.Cascaded`: each abstaining stage in order, with the reads it
/// received and the reason it declined, around the answering stage's own
/// explanation. The reason is a model's text and is kept on every record
/// the cascade answers, so it is cut to `max_reason_bytes`, as a raise's
/// is. A cascade whose first stage answers has that stage's explanation
/// unchanged.
///
/// A cascade that fails has every read its stages received on its
/// failure: when no stage answers the cause is `Declined`, and when a
/// stage stops it the cause and the evidence are that stage's.
pub fn cascade(stages: List(Model(output))) -> Model(output) {
  reporting(fn(context, sources) { first(stages, context, sources, [], []) })
}

fn first(
  stages: List(Model(output)),
  context: Manifest,
  sources: Sources,
  abstained: List(Abstention),
  received: List(Ref),
) -> Result(Recommendation(output), Failure) {
  case stages {
    [] ->
      case held(received) {
        Ok(reads) ->
          Error(Failure(
            cause: Declined("no stage of the cascade answered"),
            evidence: [],
            reads:,
          ))
        Error(contradicted) -> Error(contradicted)
      }
    [stage, ..rest] ->
      case run(stage, context, sources) {
        Ok(recommendation) ->
          Ok(case list.reverse(abstained) {
            [] -> recommendation
            [first, ..rest] ->
              Recommendation(
                ..recommendation,
                explanation: Cascaded(
                  first:,
                  rest:,
                  answer: recommendation.explanation,
                ),
              )
          })
        Error(Failure(cause: Declined(reason:), evidence: [], reads:)) ->
          first(
            rest,
            context,
            sources,
            [Abstention(reads:, reason: bounded(reason)), ..abstained],
            list.append(received, vocabulary.received(reads)),
          )
        Error(failure) -> Error(after(received, failure))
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
      Error(raised) -> Error(raised)
      Ok(#(Error(failure), read)) -> Error(after(read, failure))
      Ok(#(Ok(context), read)) ->
        // `decide` is observed only to keep the reader's reads when it
        // raises; what it observed is not counted (it reports).
        case observing(sources, fn(_) { decide(context) }) {
          Ok(#(Ok(recommendation), _)) -> {
            // A read `decide` names that the reader made keeps the
            // reader's place and name, as in `run`.
            // What `decide` reports is checked against the run when the
            // reporting model's `run` returns.
            use reads <- result.map(in_order(
              named: vocabulary.received(recommendation.reads),
              observed: read,
              agreed: Ok,
              observed_first: True,
            ))
            Recommendation(..recommendation, reads:)
          }
          Ok(#(Error(failure), _)) -> Error(after(read, failure))
          // What `decide` observed before it raised is not what it
          // received (it reports), so only the reader's reads are kept.
          Error(raised) ->
            case held(read) {
              Ok(reads) -> Error(Failure(..raised, reads:))
              Error(contradicted) -> Error(contradicted)
            }
        }
    }
  })
}

/// Run a model on a context and put the reads it received on its
/// recommendation, each once, in the order first received. A model that
/// fails keeps them too: an observed model's failure has the
/// reads it received before it failed in `reads`, and a reporting model's
/// failure has the reads it named there. A model that raises gives a
/// failure whose cause is `Raised(reason)`, with the reads an observed
/// model received before it raised. Decide on `failure.cause`.
///
/// The model reads a snapshot of `sources`: a read that answered once
/// answers with the same content for the rest of the run, from any process
/// that holds the `Sources` the model was handed. Every run takes one, a
/// run inside another run too: over the sources the outer run handed out
/// it answers as the outer one does. A read that failed is not remembered.
/// A read made after the run ended is answered by `sources` and is neither
/// remembered nor recorded.
///
/// One rule holds for a read the run answered (ADR 0089). An observed
/// model's observation decides: a read it names that it also observed gives
/// way to the observed one. Any other read a model names or reports, alone
/// or nested, must be the reference the library gave the run's answer
/// (`reference`); another revision contradicts what the run received, and
/// the run fails with `Contradicted`. So does a run whose reads, with those
/// of the cascade stages that abstained, give one read two contents
/// (ADR 0090).
pub fn run(
  model: Model(output),
  context: Manifest,
  sources: Sources,
) -> Result(Recommendation(output), Failure) {
  // Every run takes a snapshot of the sources it is handed, under the model
  // that observes them, so an observer still sees a read the snapshot
  // answers. A run inside a run, in this process or another, over the
  // sources the outer run handed out reads through the outer snapshot, so
  // it answers with what the outer one answered; over sources of its own,
  // it is consistent with itself.
  use snapshot <- with_snapshot
  // The library names every read this run answered (ADR 0089), also one
  // a model names itself at a revision of its own.
  // One rule for a read a model names or reports: when this run answered
  // its name and argument, it must be the reference the library gave that
  // answer; any other revision contradicts what the run received.
  let agreed = fn(reads: List(Ref)) {
    list.try_map(reads, fn(read: Ref) {
      case remembered(snapshot, read.kind, read.id) {
        Error(Nil) -> Ok(read)
        Ok(content) ->
          case read == reference(name: read.kind, argument: read.id, content:) {
            True -> Ok(read)
            False ->
              Error(Failure(
                cause: Contradicted(read: read.kind, argument: read.id),
                evidence: [],
                reads: vocabulary.no_reads,
              ))
          }
      }
    })
  }
  use recommendation <- result.try(counted(
    model,
    context,
    snapshot_of(sources, snapshot),
    agreed,
  ))
  // The stages that abstained and the answer are one run's reads: they
  // hold one content per read, as every record does.
  vocabulary.abstained(recommendation.explanation)
  |> list.flat_map(fn(stage) { vocabulary.received(stage.reads) })
  |> list.append(vocabulary.received(recommendation.reads))
  |> held
  |> result.replace(recommendation)
}

/// `received` as one run's reads, or the failure of a run whose reads give
/// one read two contents (`Contradicted`), which keeps no reads.
fn held(received: List(Ref)) -> Result(Reads, Failure) {
  vocabulary.reads(received)
  |> result.map_error(fn(two: vocabulary.TwoContents) {
    Failure(
      cause: Contradicted(read: two.name, argument: two.argument),
      evidence: [],
      reads: vocabulary.no_reads,
    )
  })
}

/// `sources` whose `read` answers a name and argument that already answered
/// with the content it gave first. Two reads that miss at once, in two
/// processes, both reach `sources`; the first to be remembered answers
/// both. The process that lost the race may have stored evidence of what
/// its call returned, which no record names.
fn snapshot_of(sources: Sources, snapshot: Snapshot) -> Sources {
  Sources(..sources, read: fn(name, argument) {
    case remembered(snapshot, name, argument) {
      Ok(content) -> Ok(content)
      Error(Nil) -> {
        use content <- result.map(sources.read(name, argument))
        remember(snapshot, name, argument, content)
      }
    }
  })
}

fn counted(
  model: Model(output),
  context: Manifest,
  sources: Sources,
  agreed: fn(List(Ref)) -> Result(List(Ref), Failure),
) -> Result(Recommendation(output), Failure) {
  let call = fn(observed) { model.call(context, observed) }
  case model.counting {
    Observed ->
      case observing(sources, call) {
        Error(failure) -> Error(failure)
        Ok(#(Error(failure), observed)) ->
          case
            in_order(
              named: vocabulary.received(failure.reads),
              agreed:,
              observed:,
              observed_first: False,
            )
          {
            Ok(reads) -> Error(Failure(..failure, reads:))
            Error(contradicted) -> Error(contradicted)
          }
        Ok(#(Ok(recommendation), observed)) -> {
          use reads <- result.map(in_order(
            named: vocabulary.received(recommendation.reads),
            agreed:,
            observed:,
            observed_first: False,
          ))
          Recommendation(..recommendation, reads:)
        }
      }
    // A reporting model owns the count of what it reads, also when a model
    // that is observed runs it: the models around it stop observing while
    // it runs, and receive what it reports, in the place it ran. A read it
    // asked for and did not report is then on no record, as when it runs
    // alone (ADR 0009), and a cascade inside another model gives that
    // model the answering stage's reads only.
    Reported -> {
      let around = suspend()
      let ran = case observing(sources, call) {
        // A reporting model that raised reported nothing, and what it
        // observed may hold reads it never received.
        Error(failure) -> Error(Failure(..failure, reads: vocabulary.no_reads))
        // What it reports is believed, named as the library names a read
        // this run answered.
        Ok(#(Ok(recommendation), _)) -> {
          use reads <- result.try(
            agreed(vocabulary.received(recommendation.reads)),
          )
          use reads <- result.map(held(reads))
          Recommendation(..recommendation, reads:)
        }
        Ok(#(Error(failure), _)) ->
          case agreed(vocabulary.received(failure.reads)) |> result.try(held) {
            Ok(reads) -> Error(Failure(..failure, reads:))
            Error(contradicted) -> Error(contradicted)
          }
      }
      resume(
        around,
        vocabulary.received(case ran {
          Ok(recommendation) -> recommendation.reads
          Error(failure) -> failure.reads
        }),
      )
      ran
    }
  }
}

/// The reads named and not observed first, then the observed reads in the
/// order observed: a read named and observed, by its name and argument, is
/// kept in its observed place, as the library named it. So a model that
/// runs another model inside it and passes its recommendation on, which
/// names that model's reads, keeps them where they were read, and a model
/// that names a read it made at a revision of its own cannot displace what
/// it received (ADR 0089). Each read is kept once (`vocabulary.reads`).
///
/// With `observed_first`, the observed reads come first: a reader's, before
/// what the model it feeds reports.
fn in_order(
  named named: List(Ref),
  observed observed: List(Ref),
  agreed agreed: fn(List(Ref)) -> Result(List(Ref), Failure),
  observed_first observed_first: Bool,
) -> Result(Reads, Failure) {
  let made = list.map(observed, fn(read) { #(read.kind, read.id) })
  use rest <- result.try(
    named
    |> list.filter(fn(read) { !list.contains(made, #(read.kind, read.id)) })
    |> agreed,
  )
  case observed_first {
    True -> list.append(observed, rest)
    False -> list.append(rest, observed)
  }
  |> held
}

/// `failure` with `reads` received before the reads it names.
fn after(reads: List(Ref), failure: Failure) -> Failure {
  case held(list.append(reads, vocabulary.received(failure.reads))) {
    Ok(reads) -> Failure(..failure, reads:)
    Error(contradicted) -> contradicted
  }
}

/// Run `body` with sources that note every read they answer, and return
/// what it returned with those reads. A raise becomes `Raised`, carrying
/// the reads noted before it, with its reason cut to `max_reason_bytes`:
/// the reason is kept on the record, and a model may raise with a whole
/// response body or state.
///
/// The reads are not bounded by a count: each one a source answers is
/// noted, and `run` keeps each distinct one, so the record holds at most
/// one per name and argument the model read. The record is the data a
/// system learns from, so the library does not drop a read; a model that
/// reads in a loop under new arguments is bounded by its own loop.
fn observing(
  sources: Sources,
  body: fn(Sources) -> a,
) -> Result(#(a, List(Ref)), Failure) {
  with_cell(fn(cell) {
    body(
      Sources(resolve: sources.resolve, read: fn(name, argument) {
        use content <- result.map(sources.read(name, argument))
        push(cell, reference(name:, argument:, content:))
        content
      }),
    )
  })
  |> result.map_error(fn(raised) {
    let #(reason, reads) = raised
    case held(reads) {
      Ok(reads) -> Failure(cause: Raised(bounded(reason)), evidence: [], reads:)
      Error(contradicted) -> contradicted
    }
  })
}

/// The most bytes the record keeps of a reason the library takes from a
/// model on its own: the reason of a raise, and the reason a cascade
/// stage declined with.
pub const max_reason_bytes = 1024

/// `reason` cut to at most `max_reason_bytes`, on a character boundary,
/// with an ellipsis when it was cut.
fn bounded(reason: String) -> String {
  case bit_array.byte_size(bit_array.from_string(reason)) <= max_reason_bytes {
    True -> reason
    False -> take(string.to_graphemes(reason), max_reason_bytes - 3, "") <> "…"
  }
}

fn take(graphemes: List(String), budget: Int, kept: String) -> String {
  case graphemes {
    [first, ..rest] ->
      case bit_array.byte_size(bit_array.from_string(first)) <= budget {
        True ->
          take(
            rest,
            budget - bit_array.byte_size(bit_array.from_string(first)),
            kept <> first,
          )
        False -> kept
      }
    [] -> kept
  }
}

/// Sources that answer from a record and from nothing else. A reference or
/// a read the record does not hold is `NotRecorded`. A read answers with
/// the content the record holds for its name and argument. A run reads a
/// snapshot, so a record it wrote holds one content for each, and
/// `decisions/learning.example` refuses a record that holds two. Given
/// several anyway, the last one answers every time.
pub fn recorded(
  context context: List(#(Ref, String)),
  reads reads: List(#(Ref, String)),
) -> Sources {
  Sources(
    resolve: fn(ref) {
      list.key_find(context, ref)
      |> result.replace_error(
        failure(NotRecorded(read: ref.kind, argument: ref.id)),
      )
    },
    read: fn(name, argument) {
      list.reverse(reads)
      |> list.find(fn(pair) {
        { pair.0 }.kind == name && { pair.0 }.id == argument
      })
      |> result.map(fn(pair) { pair.1 })
      |> result.replace_error(failure(NotRecorded(read: name, argument:)))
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

/// Read `argument` from the outside system `name` through `fetch`, store
/// the response as evidence under the reference the library gives that
/// read (`reference`), and only then return it. A failed fetch stores
/// nothing. Call it from `Sources.read` with the name and argument the read
/// was called with.
pub fn capture(
  evidence: Evidence(tx),
  tx: tx,
  name name: String,
  argument argument: String,
  fetch fetch: fn() -> Result(String, String),
) -> Result(String, String) {
  use content <- result.try(fetch())
  use Nil <- result.try(evidence.put(
    tx,
    reference(name:, argument:, content:),
    content,
  ))
  Ok(content)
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

type Cell

@external(erlang, "decisions_model_ffi", "with_cell")
@external(javascript, "../decisions_model_ffi.mjs", "with_cell")
fn with_cell(
  body: fn(Cell) -> a,
) -> Result(#(a, List(Ref)), #(String, List(Ref)))

@external(erlang, "decisions_model_ffi", "push")
@external(javascript, "../decisions_model_ffi.mjs", "push")
fn push(cell: Cell, ref: Ref) -> Nil

/// What one run has read: the first content each name and argument
/// answered with, shared by every process that holds the run's `Sources`,
/// until the run ends.
type Snapshot

/// Run `body` with a new snapshot, and forget the snapshot however `body`
/// ends.
@external(erlang, "decisions_model_ffi", "with_snapshot")
@external(javascript, "../decisions_model_ffi.mjs", "with_snapshot")
fn with_snapshot(body: fn(Snapshot) -> a) -> a

/// The content the snapshot holds for this read; `Error(Nil)` when it holds
/// none or the run has ended.
@external(erlang, "decisions_model_ffi", "remembered")
@external(javascript, "../decisions_model_ffi.mjs", "remembered")
fn remembered(
  snapshot: Snapshot,
  name: String,
  argument: String,
) -> Result(String, Nil)

/// Remember `content` for this read unless the snapshot already holds one,
/// and return the one it holds; after the run ended, `content`.
@external(erlang, "decisions_model_ffi", "remember")
@external(javascript, "../decisions_model_ffi.mjs", "remember")
fn remember(
  snapshot: Snapshot,
  name: String,
  argument: String,
  content: String,
) -> String

/// The cells open around the caller, which stop counting until `resume`.
type Around

@external(erlang, "decisions_model_ffi", "suspend")
@external(javascript, "../decisions_model_ffi.mjs", "suspend")
fn suspend() -> Around

/// Let the cells count again, after giving each of them `reads`.
@external(erlang, "decisions_model_ffi", "resume")
@external(javascript, "../decisions_model_ffi.mjs", "resume")
fn resume(around: Around, reads: List(Ref)) -> Nil

// -- As data ----------------------------------------------------------------------

/// A cause as JSON, as a failed attempt's entry keeps it.
pub fn cause_to_json(cause: Cause) -> Json {
  case cause {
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
    Contradicted(read:, argument:) ->
      wire.tagged("contradicted", [
        #("read", json.string(read)),
        #("argument", json.string(argument)),
      ])
  }
}

/// Decodes a cause written by `cause_to_json`.
pub fn cause_decoder() -> Decoder(Cause) {
  use tag <- decode.field("t", decode.string)
  case tag {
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
    "contradicted" -> {
      use read <- decode.field("read", decode.string)
      use argument <- decode.field("argument", decode.string)
      decode.success(Contradicted(read:, argument:))
    }
    _ -> decode.failure(Declined(""), "Cause")
  }
}
