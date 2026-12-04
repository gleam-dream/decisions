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
  type Abstention, type Manifest, type Recommendation, type Ref, Abstention,
  Cascaded, Recommendation, Ref,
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
/// decides on a retry from the variant, never from text; `retryable` says
/// which ones a retry can help.
pub type Cause {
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
    /// exchange that did not decode. `decisions.record_failure` records it
    /// on the failed attempt.
    evidence: List(Ref),
    /// The reads the model received before it failed, in the order
    /// received. `run` sets them for an observed model; a reporting model
    /// names its own. `decisions.record_failure` records them on the
    /// failed attempt, apart from the evidence.
    reads: List(Ref),
  )
}

/// A failure with this cause, no evidence and no reads.
pub fn failure(cause: Cause) -> Failure {
  Failure(cause:, evidence: [], reads: [])
}

/// Whether trying the same model on the same context again can give a
/// different answer.
pub fn retryable(cause: Cause) -> Bool {
  case cause {
    ReadFailed(..)
    | ProviderFailed(..)
    | Deadline(_)
    | Raised(_)
    | Undecodable(_) -> True
    NotRecorded(..) | Declined(_) -> False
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
  }
}

/// How a reference is resolved to the content it names, as it was read:
/// from the store's evidence or the application's immutable data. The card
/// (`decisions/view`) and the export (`decisions/learning.Archive`) take
/// the same type. A reference the source does not hold is `NotRecorded`.
pub type Resolver =
  fn(Ref) -> Result(String, Failure)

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
      Error(Failure(
        cause: Declined("no stage of the cascade answered"),
        evidence: [],
        reads: received,
      ))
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
            list.append(received, reads),
          )
        Error(failure) ->
          Error(Failure(..failure, reads: list.append(received, failure.reads)))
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
          Ok(#(Ok(recommendation), _)) ->
            Ok(
              Recommendation(
                ..recommendation,
                reads: list.append(read, recommendation.reads),
              ),
            )
          Ok(#(Error(failure), _)) -> Error(after(read, failure))
          // What `decide` observed before it raised is not what it
          // received (it reports), so only the reader's reads are kept.
          Error(raised) -> Error(Failure(..raised, reads: read))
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
/// that holds the `Sources` the model was handed. A read that failed is
/// not remembered. A read made after the run ended is answered by
/// `sources` and is neither remembered nor recorded.
pub fn run(
  model: Model(output),
  context: Manifest,
  sources: Sources,
) -> Result(Recommendation(output), Failure) {
  // The outermost run takes a snapshot of the sources it is handed, under
  // every model that observes them, so an observer still sees a read the
  // snapshot answers. A run inside it in the same process is handed
  // sources that read through that snapshot, and takes none of its own. A
  // run in another process, such as an isolated child, takes its own over
  // sources that read through the outer snapshot, so it answers with what
  // the outer one answered.
  case inside_run() {
    True -> counted(model, context, sources)
    False -> {
      use snapshot <- with_snapshot
      counted(model, context, snapshot_of(sources, snapshot))
    }
  }
  |> once
}

/// The run's reads, each kept once in the order first received: a read
/// made twice answered the same both times (the snapshot), so the second
/// says nothing the first did not.
fn once(
  ran: Result(Recommendation(output), Failure),
) -> Result(Recommendation(output), Failure) {
  case ran {
    Ok(recommendation) ->
      Ok(
        Recommendation(
          ..recommendation,
          reads: list.unique(recommendation.reads),
        ),
      )
    Error(failure) ->
      Error(Failure(..failure, reads: list.unique(failure.reads)))
  }
}

/// `sources` whose `read` answers a name and argument that already answered
/// with the content it gave first. Two reads that miss at once, in two
/// processes, both reach `sources`; the first to be remembered answers
/// both.
fn snapshot_of(sources: Sources, snapshot: Snapshot) -> Sources {
  Sources(..sources, read: fn(name, argument) {
    case remembered(snapshot, name, argument) {
      Ok(captured) -> Ok(captured)
      Error(Nil) -> {
        use captured <- result.map(sources.read(name, argument))
        remember(snapshot, name, argument, captured)
      }
    }
  })
}

fn counted(
  model: Model(output),
  context: Manifest,
  sources: Sources,
) -> Result(Recommendation(output), Failure) {
  let call = fn(observed) { model.call(context, observed) }
  case model.counting {
    Observed ->
      case observing(sources, call) {
        Error(failure) -> Error(failure)
        Ok(#(Error(failure), observed)) ->
          Error(
            Failure(..failure, reads: in_order(named: failure.reads, observed:)),
          )
        Ok(#(Ok(recommendation), observed)) ->
          Ok(
            Recommendation(
              ..recommendation,
              reads: in_order(named: recommendation.reads, observed:),
            ),
          )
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
        Error(failure) -> Error(Failure(..failure, reads: []))
        Ok(#(ran, _)) -> ran
      }
      resume(around, case ran {
        Ok(recommendation) -> recommendation.reads
        Error(failure) -> failure.reads
      })
      ran
    }
  }
}

/// `body` as a function that runs inside the runs under way around the
/// caller now, from whichever process calls it: what it reads through the
/// sources those runs handed out is counted by them as if it ran here, a
/// reporting model it runs stops them counting what it does not report,
/// and a `run` it makes reads through their snapshot. Build it in the
/// process that runs the model, and call it in a process of its own, such
/// as `decisions_otp`'s isolated child: the reads an observed model
/// received there are then counted in the caller as they arrive, so they
/// stay on the record when that process is killed before it answers.
pub fn carried(body: fn() -> a) -> fn() -> a {
  let around = open_now()
  fn() { inside(around, body) }
}

/// The reads named and not observed first, then the observed reads in the
/// order observed: a read named and observed is kept in its observed
/// place. So a model that runs another model inside it and passes its
/// recommendation on, which names that model's reads, keeps them where
/// they were read. `run` keeps each read once.
fn in_order(named named: List(Ref), observed observed: List(Ref)) -> List(Ref) {
  list.append(
    list.filter(named, fn(read) { !list.contains(observed, read) }),
    observed,
  )
}

/// `failure` with `reads` received before the reads it names.
fn after(reads: List(Ref), failure: Failure) -> Failure {
  Failure(..failure, reads: list.append(reads, failure.reads))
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
        use captured <- result.map(sources.read(name, argument))
        push(cell, captured.ref)
        captured
      }),
    )
  })
  |> result.map_error(fn(raised) {
    let #(reason, reads) = raised
    Failure(cause: Raised(bounded(reason)), evidence: [], reads:)
  })
}

/// The most bytes the record keeps of a reason the library takes from a
/// model on its own: the reason of a raise, and the reason a cascade
/// stage declined with.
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
      |> result.map(fn(pair) { Captured(ref: pair.0, body: pair.1) })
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

/// The cells open around the caller now, to be carried to another process.
@external(erlang, "decisions_model_ffi", "open_now")
@external(javascript, "../decisions_model_ffi.mjs", "open_now")
fn open_now() -> Around

/// Run `body` with `around` as the cells open around it, in this process.
@external(erlang, "decisions_model_ffi", "inside")
@external(javascript, "../decisions_model_ffi.mjs", "inside")
fn inside(around: Around, body: fn() -> a) -> a

/// Whether a run is under way in this process: a model's cell is open.
@external(erlang, "decisions_model_ffi", "inside_run")
@external(javascript, "../decisions_model_ffi.mjs", "inside_run")
fn inside_run() -> Bool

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
) -> Result(Captured, Nil)

/// Remember `captured` for this read unless the snapshot already holds one,
/// and return the one it holds; after the run ended, `captured`.
@external(erlang, "decisions_model_ffi", "remember")
@external(javascript, "../decisions_model_ffi.mjs", "remember")
fn remember(
  snapshot: Snapshot,
  name: String,
  argument: String,
  captured: Captured,
) -> Captured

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
    _ -> decode.failure(Declined(""), "Cause")
  }
}
