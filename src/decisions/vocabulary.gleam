//// The words every part of `decisions` shares: references to immutable
//// data, the context a model started from, who an occurrence is about,
//// what recommended, verdicts and assessments.
////
//// These are plain values. Nothing here reads a store or a clock, and every
//// value has a JSON form in `decisions/wire`.
////
//// ```gleam
//// import decisions/vocabulary.{Manifest, Ref, Subject}
////
//// let context =
////   Manifest(refs: [Ref("message", "m1", "1")], renderer: "reply-1")
//// let ana = Subject(kind: "person", id: "ana")
//// ```
////
//// Target-independent: builds for Erlang and JavaScript.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/timestamp.{type Timestamp}

/// A reference to immutable data. `id` names the thing and `revision`
/// names the exact value that was read. For a read a model made beyond its
/// context, `kind` is the read's name and `id` its argument.
pub type Ref {
  Ref(kind: String, id: String, revision: String)
}

/// The context a model started from: references only, and the version of
/// the renderer that turns them into a prompt, a card and a training
/// example. The content behind each reference never changes.
pub type Manifest {
  Manifest(refs: List(Ref), renderer: String)
}

/// Who a gated tool call is about: a person, a company, a service.
pub type Subject {
  Subject(kind: String, id: String)
}

/// What asked for the decision: a message, a run, a build. It is not the
/// model.
pub type Trigger {
  Trigger(kind: String, id: String)
}

/// What an occurrence hangs from, so that settling it can start what
/// follows: the run to follow on, the occurrence that consulted this one,
/// or the bundle that handed this one an item.
pub type Parent {
  ParentRun(run: String)
  ParentOccurrence(id: String)
  /// The bundle occurrence that handed one of its items to this delegate
  /// occurrence (ADR 0078). Only `decisions.take` records it: it is what
  /// makes an occurrence a delegate, whose release runs no tool and returns
  /// to the bundle. `decisions.recommend` and `recommend_once` refuse a
  /// proposal that hangs from one.
  ParentBundle(id: String)
}

/// The name of one command in a bundle (`decisions/bundle`), such as
/// `"build"`. `item` guarantees only that a name is not empty; a caller
/// that puts a name in a file path or a URL validates it for that use
/// (`".."` and `"a/b"`, for two, are valid names). Build it with `item`.
pub opaque type Item {
  Item(name: String)
}

/// Why `item` refuses a name.
pub type MalformedItem {
  /// The item's name is empty.
  NoItemName
}

/// The item named `name`; refused when the name is empty.
pub fn item(name name: String) -> Result(Item, MalformedItem) {
  case name {
    "" -> Error(NoItemName)
    _ -> Ok(Item(name:))
  }
}

/// The item's name.
pub fn item_name(item: Item) -> String {
  item.name
}

/// What an application says a person's act came through, such as `"desk"`
/// or `"mcp:claude-desktop"`: a short name the application spells and the
/// library keeps without reading it (`decisions.through`). A surface is
/// never empty and never longer than `max_surface_bytes`; build it with
/// `surface`.
pub opaque type Surface {
  Surface(name: String)
}

/// The most bytes a surface's name holds, the length the PostgreSQL store
/// keeps for a name.
pub const max_surface_bytes = 255

/// The surface named `name`. An empty name names no surface, so there is
/// none; a name longer than `max_surface_bytes` is cut to that length on a
/// character boundary, so an entry that carries it cannot grow without
/// limit. It never fails: a surface decides nothing, and a name the
/// application spelled badly must not cost a person their verdict.
pub fn surface(name name: String) -> Option(Surface) {
  case name, string.byte_size(name) <= max_surface_bytes {
    "", _ -> None
    _, True -> Some(Surface(name:))
    _, False ->
      Some(
        Surface(name: first_bytes(
          string.to_graphemes(name),
          max_surface_bytes,
          "",
        )),
      )
  }
}

/// The surface's name.
pub fn surface_name(surface: Surface) -> String {
  surface.name
}

/// The longest prefix of whole characters that fits in `budget` bytes.
fn first_bytes(graphemes: List(String), budget: Int, kept: String) -> String {
  case graphemes {
    [first, ..rest] ->
      case string.byte_size(first) <= budget {
        True ->
          first_bytes(rest, budget - string.byte_size(first), kept <> first)
        False -> kept
      }
    [] -> kept
  }
}

/// What recommended. Agreement and accuracy are counted per value of this
/// type, so a new version is a new value.
pub type Recommender {
  Rules(name: String, version: String)
  Classifier(name: String, version: String)
  ModelCall(configuration: String, version: String)
  Agent(kind: String, version: String)
  /// A person, for their own act only. A policy can let a person's own act
  /// proceed with the `OwnAct` condition.
  Person(subject: String)
}

/// Why the recommender recommended this output. Every kind of recommender
/// produces the same record and differs only here.
pub type Explanation {
  RuleFired(rule: String)
  /// Captured evidence holds the explanation, such as a provider's answer.
  Receipt(evidence: Ref)
  RunAnswer(run: String)
  RunAction(run: String, action: String)
  OwnAct
  /// A cascade's answer (`decisions/model.cascade`) after earlier stages
  /// abstained: the first stage that abstained, the stages that abstained
  /// after it in order, then the explanation of the stage that answered.
  /// At least one stage abstained: a cascade whose first stage answers
  /// keeps that stage's explanation as it is.
  Cascaded(first: Abstention, rest: List(Abstention), answer: Explanation)
}

/// A cascade stage that abstained: the reads it received, in order, and
/// the reason it gave when it declined.
pub type Abstention {
  Abstention(reads: Reads, reason: String)
}

/// The reads a model received beyond its context: each read once, in the
/// order first received, with one content for each read, a read being a
/// name (`Ref.kind`) and an argument (`Ref.id`). A recommendation, a
/// cascade's abstention and a failure carry them, and so does everything
/// built from those: the stored form, the card and the export. `run`
/// builds them; build them by hand with `reads`, or take `no_reads`, and
/// read them with `received`.
///
/// A record written before 0.5 can hold a read with two contents, as its
/// run received it. The library reads such a record back as it was stored,
/// so it folds and shows; `decisions.recommend`, `recommend_once` and
/// `record_failure` refuse to write one, and the export refuses it
/// (`learning.TwoContents`).
pub opaque type Reads {
  Reads(received: List(Ref))
}

/// One read, by its name and argument, given two contents: `first` and
/// then `second`, in the order given.
pub type TwoContents {
  TwoContents(name: String, argument: String, first: Ref, second: Ref)
}

/// No reads.
pub const no_reads = Reads(received: [])

/// `received` as reads, each once, in the order first received: a
/// reference given again is the same read and is kept once. Refused when
/// two references name one read (a name and an argument) with two
/// contents, which no run receives: within one run a read answers with the
/// content it gave first.
pub fn reads(received: List(Ref)) -> Result(Reads, TwoContents) {
  one_each(received, [], [])
}

fn one_each(
  received: List(Ref),
  seen: List(#(#(String, String), Ref)),
  kept: List(Ref),
) -> Result(Reads, TwoContents) {
  case received {
    [] -> Ok(Reads(received: list.reverse(kept)))
    [read, ..rest] ->
      case list.key_find(seen, #(read.kind, read.id)) {
        Ok(first) if first == read -> one_each(rest, seen, kept)
        Ok(first) ->
          Error(TwoContents(
            name: read.kind,
            argument: read.id,
            first:,
            second: read,
          ))
        Error(Nil) ->
          one_each(rest, [#(#(read.kind, read.id), read), ..seen], [
            read,
            ..kept
          ])
      }
  }
}

/// The reads, each once, in the order first received.
pub fn received(reads: Reads) -> List(Ref) {
  reads.received
}

/// The reads as a record stored them, for the library's own reading of its
/// stored entries and of the cards it renders of them only: a reference repeated is kept once, and a read with
/// two contents, which only a record written before 0.5 holds, is kept as
/// it was received. Not for application use: build reads with `reads`.
@internal
pub fn stored_reads(stored: List(Ref)) -> Reads {
  Reads(received: list.unique(stored))
}

/// The cascade stages that abstained before the recommender answered, in
/// the order they ran, through a cascade inside a cascade; empty for an
/// explanation that is not `Cascaded`.
pub fn abstained(explanation: Explanation) -> List(Abstention) {
  case explanation {
    Cascaded(first:, rest:, answer:) ->
      list.append([first, ..rest], abstained(answer))
    RuleFired(_) | Receipt(_) | RunAnswer(_) | RunAction(..) | OwnAct -> []
  }
}

/// The explanation of the recommender that answered: the explanation
/// itself, or the one inside a `Cascaded` one.
pub fn answering(explanation: Explanation) -> Explanation {
  case explanation {
    Cascaded(answer:, ..) -> answering(answer)
    RuleFired(_) | Receipt(_) | RunAnswer(_) | RunAction(..) | OwnAct ->
      explanation
  }
}

/// A value a policy may read. A policy reads nothing but named facts and
/// the recommender.
pub type Fact {
  Number(Float)
  Text(String)
  Flag(Bool)
}

/// Named facts. Build them with the typed keys of `decisions/fact`.
pub type Facts =
  List(#(String, Fact))

/// What a recommender proposes, with everything a policy and a person need
/// to judge it.
pub type Recommendation(output) {
  Recommendation(
    output: output,
    by: Recommender,
    explanation: Explanation,
    /// Facts the recommender reports beside its output, such as a score.
    signals: Facts,
    /// What the model received beyond its context, each as a reference to
    /// captured evidence, each once. `decisions/model.run` fills it; see
    /// `decisions/model` for observed and reported reads.
    reads: Reads,
  )
}

/// What became of a released output outside the database.
pub type Effect {
  /// The outside system did it; `receipt` is its evidence.
  Performed(receipt: Ref)
  NotPerformed(reason: String)
  /// Nobody knows yet. Only evidence, such as a lookup by the release's
  /// key, settles it; nothing should retry blindly.
  Uncertain(reason: String)
}

/// Why a validator rejected or corrected. `category` is required and
/// machine-readable; `note` is free text.
pub type Reason {
  Reason(category: String, note: Option(String))
}

/// A validator's verdict on the output that stands. A correction carries an
/// output of the point's own type, so a verdict for another point does not
/// type-check.
pub type Verdict(output) {
  Approve
  Reject(reason: Reason)
  Correct(output: output, reason: Reason)
}

/// The verdicts a point's declaration allows.
pub type Verdicts {
  ApproveOrReject
  ApproveRejectOrCorrect
}

/// What proved true later. It is appended and never overwrites a verdict
/// or the output.
pub type Assessment(output) {
  Assessment(
    finding: Finding(output),
    evidence: Ref,
    source: String,
    known_at: Timestamp,
  )
}

/// Whether the final output proved right. `Wrong` may carry the output that
/// would have been right.
pub type Finding(output) {
  Right
  Wrong(truth: Option(output))
}

/// Why an occurrence can no longer be decided.
pub type ExpiryCause {
  DeadlinePassed
  Superseded(event: String)
  /// A delegate occurrence whose bundle settled first (`decisions.recall`):
  /// nobody needs its judgment any more, and it returns nothing.
  Recalled
}

/// A person, or another system, giving verdicts, with the decision sets
/// they hold. Who holds a set is a fact of the session, not of the record.
pub type Validator {
  Validator(subject: String, holds: List(String))
}

/// Why a guard, a release check or an executor did not let a release
/// happen.
pub type Stop {
  /// It refuses this release, for good. With a validator present the
  /// verdict rolls back (`ToolRefused`); with nobody waiting the occurrence
  /// ends `Refused`.
  Refuse(reason: String)
  /// It could not tell: its database connection dropped, a provider timed
  /// out. Its savepoint rolls back, nothing is recorded as refused, and
  /// the verb fails with `ToolUnsure`, so the caller or the runtime tries
  /// again later (counted toward setting the job aside).
  Unsure(reason: String)
  /// It wrote nothing and may be sent again at once: a lock of its own
  /// waited too long or deadlocked, or a verb it ran was contended
  /// (`decisions.stop_for` says so of a verb's refusal). Its savepoint
  /// rolls back, nothing is recorded, and the verb fails with
  /// `StoreFailed(store.Contended(detail))`: delivered again soon, not
  /// counted.
  Contended(detail: String)
}
