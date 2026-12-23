//// A decision point: a place in a system where a recommender proposes an
//// output, a policy either proceeds or asks a person, the person approves,
//// rejects or corrects, and the final output is released exactly once to a
//// gated tool. Everything that happened is kept as an append-only record
//// of entries, which is the data the system learns from.
////
//// This module holds the declaration (`Point`), the gated tool (`Gated`
//// and `Released`), and the desk with its verbs. A `Desk` binds a point to
//// its gated tool, its current policy and a storage port. It is a plain
//// value: build one where you need it, and call its verbs inside your own
//// transaction. Nothing here keeps global state, starts a process or
//// performs I/O; the port does that, in the transaction you pass.
////
//// ```gleam
//// import decisions
//// import decisions/memory
//// import decisions/policy.{AnyoneHolding}
//// import decisions/vocabulary.{Approve}
//// import gleam/result
////
//// let point = decisions.point("billing.fee_refund", refund_codec())
//// let desk =
////   decisions.desk(
////     point,
////     drives: fn(_) { refund_fee() },
////     under: fn(_) {
////       policy.new(version: 1, rules: [], otherwise: AnyoneHolding("finance"))
////       |> result.replace_error("malformed")
////     },
////     over: memory.port(),
////   )
//// let store = memory.new()
////
//// // A request: its expectation and recommendation are recorded under
//// // one fresh key, and wait for finance.
//// let assert Ok(decisions.OnceRecommended(waiting)) =
////   memory.transaction(store, fn(tx) {
////     use key <- result.try(decisions.new_key(desk, tx))
////     decisions.recommend_once(desk, tx, key:, expectation:, proposal:)
////   })
////
//// // Another request: Bia opens the card and approves. The refund is
//// // released to the gated tool in her verdict's transaction.
//// let assert Ok(released) =
////   memory.transaction(store, fn(tx) {
////     use card <- result.try(decisions.open(desk, tx, waiting.id, by: bia, latest: unchanged))
////     decisions.decide(desk, tx, card, Approve)
////   })
//// ```
////
//// The verbs, grouped by who calls them:
////
//// - Whoever admits a trigger: `happened` for what the trigger reports,
////   then `expect` (with the instant a recommendation must exist by), in
////   the transaction that receives it, before the recommender runs. `happened` locks the point and subject first, so
////   two admissions about one subject run one after the other.
//// - A recommender: `recommend_once`, the one door to a key, which writes
////   the key's expectation with its recommendation on a key that holds
////   nothing; or, on an expected key, `work` (one delivery: `attempt`, the
////   try outside any transaction, `settle`), and `Abandon` to end it.
//// - A validator: `open`, `resume` (with a `Ticket`), `expand`, `note`,
////   `give` (a verdict, `with_verdict`), `review`, `withdraw`. On a bundle
////   point (`bundle_point`), the answers are `with_judgment` and
////   `with_rejection`, and `review_bundle` and `reject_reviewed_bundle`
////   take the place of `review`; the point's kind (`Ordinary` or
////   `Bundled`) decides which compile.
//// - The world and the system: `happened`, `inform`, `wake` (or `waker`),
////   `report`, `assess`, `read`, `read_record`.
//// - A runtime that owns its storage, its clock and its effects: `turn`,
////   the same rules for one record as a pure function, with the effects
////   it owes returned as data (`Owed`). The desk is one host of them.
////
//// A record's life, by the status of its head: `pending` (expected, with
//// perhaps failed attempts so far), then `recommended`, `awaiting` a person,
//// `accepted`, possibly `held` for an undo window, and finally one of
//// `released`, `rejected`, `expired` or `withdrawn`. `happened` ends every
//// record of its subject that has not been released yet: a pending record
//// is reported in `not_begun` and settling its try answers
//// `Ended(Superseded)`, writing nothing (unless its own deadline had
//// already passed: it then expires as deadline passed, and a later
//// recommendation is recorded expired); an undecided or held one expires
//// and nothing is released. Only a key never expected can still be
//// recommended after the event that should have superseded it.
////
//// Every verb loads the occurrence first, which locks it, then reads the
//// store's clock, so entries are stored in time order. A verb that returns
//// `Error` has written nothing the caller must keep: roll the transaction
//// back. A try's failure is kept by `settle`, which runs in whatever
//// transaction the caller gives it, apart from the one the try ran in; a
//// refused verdict is kept by `give`, which undoes the verdict and records
//// its refusal in one transaction.
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/entry.{type Entry, type Event}
import decisions/fact.{type Kind}
import decisions/item_policy.{type ItemPolicy}
import decisions/key as keys
import decisions/model.{type Failure}
import decisions/occurrence.{type Decider, type Occurrence}
import decisions/policy.{type Eligible, type Fault, type Policy, type Sample}
import decisions/store.{type Port, type StoreError}
import decisions/tries as budget
import decisions/vocabulary.{
  type Assessment, type Effect, type Fact, type Facts, type HangsFrom, type Item,
  type Manifest, type Parent, type Reason, type Recommendation, type Ref,
  type Stop, type Subject, type Surface, type Trigger, type Validator,
  type Verdict, type Verdicts, Approve, ApproveOrReject, ApproveRejectOrCorrect,
  Correct, Person, Ref, Refuse, Reject, Unsure,
}
import decisions/wire.{type Codec}
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

// -- The declaration ----------------------------------------------------------

/// A decision point's declaration: its name, its output type, its kind,
/// the verdicts it allows, the facts a policy may read, and its timing. It
/// holds no condition for proceeding without a person; that is the
/// policy's.
///
/// `kind` says which verdict verbs apply, at compile time: `Ordinary` for a
/// point declared with `point` (`with_verdict`, `review`), `Bundled` for one
/// declared with `bundle_point` (`with_judgment`, `with_rejection`,
/// `review_bundle`, `reject_reviewed_bundle`). Only those two functions
/// build a point, and nothing changes a point's kind, so a bundle verb
/// cannot be given a point that does not ask the policy again, and
/// `with_verdict` cannot correct a bundle without its item reasons. Every other
/// verb takes a point of either kind.
pub opaque type Point(output, kind) {
  Point(
    name: String,
    output: Codec(output),
    verdicts: Verdicts,
    facts: List(#(String, Source(output))),
    hold: Option(Duration),
    validity: Option(Duration),
    superseded_by: List(String),
    reviewers: Option(String),
    withdrawers: Option(String),
    /// The kind as a value, for the verbs that take a point of either
    /// kind. `point` and `bundle_point` each build the record with their
    /// own, and nothing else sets it.
    after_correction: AfterCorrection(output),
  )
}

/// A bundle point's view of its own output: the names of its items, the
/// list without some of them, and the facts declared per item
/// (`item_fact`), each computed from the command the named item holds.
type BundleOps(output) {
  BundleOps(
    names: fn(output) -> List(String),
    without: fn(output, List(String)) -> Result(output, Nil),
    item_facts: List(#(String, Kind, fn(output, String) -> Result(Fact, Nil))),
    /// The points an item of this bundle may be handed to (`hands_to`).
    delegates: List(String),
  )
}

/// What the policy judges at a point once a verdict corrected its output:
/// the value beside the kind in the point's type.
type AfterCorrection(output) {
  /// An ordinary point (`point`): the policy is not asked again, and what
  /// it reads later is the recommendation as it came.
  KeepsTheAnswer
  /// A bundle point (`bundle_point`): the policy is asked again in the
  /// correcting verb, and reads the standing list from then on. It holds
  /// what only a bundle point has: its items' names and facts.
  AsksAgain(items: BundleOps(output))
}

/// The kind of a point declared with `point`: its occurrences are decided
/// with `with_verdict` and reviewed with `review`. It has no value; it only
/// appears in types.
pub type Ordinary

/// The kind of a point declared with `bundle_point`: its occurrences are
/// judged with the bundle verbs, which record a reason per changed item
/// and ask the policy again on a changed list. It has no value; it only
/// appears in types.
pub type Bundled

/// A point with this name and output codec. It allows approve and reject,
/// declares no facts, has no hold and no validity, and nothing supersedes
/// it. The name is stored on every occurrence: keep it stable.
pub fn point(name: String, output: Codec(output)) -> Point(output, Ordinary) {
  Point(
    name:,
    output:,
    verdicts: ApproveOrReject,
    facts: [],
    hold: None,
    validity: None,
    superseded_by: [],
    reviewers: None,
    withdrawers: None,
    after_correction: KeepsTheAnswer,
  )
}

/// The verdicts a validator may give.
pub fn allowing(point: Point(o, k), verdicts: Verdicts) -> Point(o, k) {
  Point(..point, verdicts:)
}

/// A point whose output is a bundle (`decisions/bundle`): an ordered list
/// of named commands of the application's type, written with `codec`. It
/// allows approve, reject and correct, so one operator judges the whole
/// list in one atomic verdict (`with_judgment`); the facts, hold, validity and
/// policy of any point apply.
///
/// Its kind is `Bundled`, and two things differ from an ordinary point.
/// Its verdicts are given with the bundle's own answers and verbs only
/// (`with_judgment`, `with_rejection`, `review_bundle`,
/// `reject_reviewed_bundle`), which keep a reason per changed item;
/// `with_verdict` and `review` do not fit its desk.
/// And a verdict that changes the standing list (`with_judgment` giving a
/// correction) asks the policy again on the facts of the new list, in the
/// same verb, and records the answer as a `policy_applied` entry. Only the
/// output facts, computed from the new list, are read: the recommender's
/// signals and the answers consulted points gave describe the list that
/// was replaced, so they are dropped, and a rule that needs one finds it
/// unknown and asks the policy's default. The corrected list is
/// released only when that answer proceeds or its eligibility is met by
/// the approvals of the corrected list (the correction counts as its
/// author's); otherwise it waits for whoever the new eligibility admits.
/// A proceeding answer's hold takes the place of the point's hold, as for
/// a first answer. An immediate answer that would consult another point
/// asks the policy's default instead; a later step that consults sends the
/// standing list without the signals, and the policy read on its answer
/// reads the output facts of the standing list and that answer alone.
pub fn bundle_point(
  name: String,
  of codec: Codec(o),
) -> Point(Bundle(o), Bundled) {
  let names = fn(list: Bundle(o)) { bundle.names(bundle.items(list)) }
  let without = fn(list: Bundle(o), left_out: List(String)) {
    bundle.items(list)
    |> list.filter(fn(one) {
      !list.contains(left_out, vocabulary.item_name(one.0))
    })
    |> bundle.new
    |> result.replace_error(Nil)
  }
  Point(
    name:,
    output: bundle.codec(codec),
    verdicts: ApproveRejectOrCorrect,
    facts: [],
    hold: None,
    validity: None,
    superseded_by: [],
    reviewers: None,
    withdrawers: None,
    after_correction: AsksAgain(
      BundleOps(names:, without:, item_facts: [], delegates: []),
    ),
  )
}

/// Declare a fact of one command of a bundle, such as its kind or its
/// amount, that the item policy may read (`item_policy`, ADR 0078). `from`
/// computes it from the command. Declaring a name again replaces its
/// earlier declaration. It applies to a point built with `bundle_point`.
pub fn item_fact(
  point: Point(Bundle(o), Bundled),
  key: fact.Key(a),
  from: fn(o) -> a,
) -> Point(Bundle(o), Bundled) {
  let name = fact.name(key)
  let compute = fn(list: Bundle(o), item: String) {
    bundle.named(bundle.items(list), item)
    |> result.map(fn(command) { fact.wrap(key, from(command)) })
  }
  case point.after_correction {
    KeepsTheAnswer -> point
    AsksAgain(items: ops) ->
      Point(
        ..point,
        after_correction: AsksAgain(
          BundleOps(..ops, item_facts: [
            #(name, fact.kind(key), compute),
            ..list.filter(ops.item_facts, fn(declared) { declared.0 != name })
          ]),
        ),
      )
  }
}

/// Declare a delegate point of this bundle point (ADR 0078): a point an
/// item may be handed to, by an operator's `bundle.hand_over` or by an item
/// policy's `HandTo`. A hand-over to any other point is refused: an item
/// policy that names one is not publishable (`item_publishable`), and a
/// judgment that names one is a `BadJudgment`. So a point that nobody
/// wired to judge an item is found when the policy is published, not at
/// every admission. Wire each declared point with `handing_over`.
pub fn hands_to(
  point: Point(Bundle(o), Bundled),
  name: String,
) -> Point(Bundle(o), Bundled) {
  case point.after_correction {
    KeepsTheAnswer -> point
    AsksAgain(items: ops) ->
      Point(
        ..point,
        after_correction: AsksAgain(
          BundleOps(
            ..ops,
            delegates: list.unique(list.append(ops.delegates, [name])),
          ),
        ),
      )
  }
}

/// The delegate points this point declares (`hands_to`), in the order
/// declared: the points a screen may offer for handing an item over.
pub fn delegates(point: Point(o, k)) -> List(String) {
  case point.after_correction {
    AsksAgain(items: ops) -> ops.delegates
    KeepsTheAnswer -> []
  }
}

/// Every fact an item policy for this point may read, with its type.
pub fn item_declared(point: Point(o, k)) -> List(#(String, Kind)) {
  case point.after_correction {
    AsksAgain(items: ops) ->
      list.reverse(ops.item_facts)
      |> list.map(fn(declared) { #(declared.0, declared.1) })
    KeepsTheAnswer -> []
  }
}

/// The facts of the item named `item` in `output`, as an item policy reads
/// them: each declared item fact, computed from that item's command.
pub fn item_facts(point: Point(o, k), output: o, item: String) -> Facts {
  case point.after_correction {
    AsksAgain(items: ops) ->
      list.reverse(ops.item_facts)
      |> list.filter_map(fn(declared) {
        declared.2(output, item)
        |> result.map(fn(value) { #(declared.0, value) })
      })
    KeepsTheAnswer -> []
  }
}

/// Whether an item policy may be published for this point: it reads only
/// item facts the point declares, each as its declared type, and hands
/// commands only to the delegate points the point declares (`hands_to`).
/// The desk checks it again each time it reads one.
pub fn item_publishable(
  point: Point(o, k),
  policy: ItemPolicy,
) -> Result(Nil, List(Fault)) {
  item_policy.check(
    policy,
    declared: item_declared(point),
    delegates: delegates(point),
  )
}

/// Where a declared fact comes from. Each name a point declares has one
/// source.
type Source(output) {
  /// Computed from the recommended output.
  FromOutput(kind: Kind, compute: fn(output) -> Fact)
  /// Carried by the recommendation, beside its output.
  FromSignal(kind: Kind)
  /// Returned by the consulted point named `point`, through `inform`.
  FromAnswer(kind: Kind, point: String)
}

/// Declare a fact of the output, such as an amount, that a policy may read.
/// `from` computes it from the recommended output. Declaring a name again,
/// with this or with `signal` or `answer`, replaces its earlier
/// declaration, so each fact has one source.
pub fn fact(
  point: Point(o, k),
  key: fact.Key(a),
  from: fn(o) -> a,
) -> Point(o, k) {
  declare(
    point,
    key,
    FromOutput(kind: fact.kind(key), compute: fn(output) {
      fact.wrap(key, from(output))
    }),
  )
}

/// Declare a fact the recommendation carries beside its output in its
/// signals, such as a model's score, that a policy may read.
/// `recommend_once` and `settle` refuse a recommendation whose signals hold a fact not declared with
/// `signal`, or of another type, with `InvalidFacts`. Declaring a name
/// again replaces its earlier declaration.
pub fn signal(point: Point(o, k), key: fact.Key(a)) -> Point(o, k) {
  declare(point, key, FromSignal(kind: fact.kind(key)))
}

/// Declare a fact that the consulted point named `from` returns through
/// `inform`, such as a compliance check's verdict, that a policy may read.
/// `inform` accepts it only from that point, and no recommendation can
/// carry it as a signal. Declaring a name again replaces its earlier
/// declaration.
pub fn answer(
  point: Point(o, k),
  key: fact.Key(a),
  from consulted: String,
) -> Point(o, k) {
  declare(point, key, FromAnswer(kind: fact.kind(key), point: consulted))
}

fn declare(
  point: Point(o, k),
  key: fact.Key(a),
  source: Source(o),
) -> Point(o, k) {
  let name = fact.name(key)
  Point(..point, facts: [
    #(name, source),
    ..list.filter(point.facts, fn(declared) { declared.0 != name })
  ])
}

/// A wait between every acceptance and its release, during which the
/// decider, or a holder of the `withdrawn_by` set, may withdraw. A
/// `Proceed` that declares its own hold takes the place of this one for
/// the acceptances it makes; to hold only what the policy lets proceed,
/// put the hold in the policy's `Proceed` and not here. The guard and the tool run when it ends, at the
/// wake-up: a refusal then ends the occurrence `Refused`, and never
/// reaches the validator who approved, who has already been answered.
pub fn with_hold(point: Point(o, k), hold: Duration) -> Point(o, k) {
  Point(..point, hold: Some(hold))
}

/// How long an occurrence may wait to be decided. After it, no verdict is
/// accepted and the occurrence expires.
pub fn valid_for(point: Point(o, k), validity: Duration) -> Point(o, k) {
  Point(..point, validity: Some(validity))
}

/// Who may withdraw a held occurrence besides its decider: holders of
/// `set`, through `withdraw_as`. Without it only the decider may, which
/// for an output the policy accepted from a model is nobody. Pair it with
/// a `Proceed` that holds (an undo window the policy declares) or with
/// `with_hold`.
pub fn withdrawn_by(point: Point(o, k), set: String) -> Point(o, k) {
  Point(..point, withdrawers: Some(set))
}

/// Who may review a sampled occurrence after its release: holders of
/// `set`. Without it anyone may, except the people `review` always
/// excludes (whoever decided it, asked for it, or recommended it as their
/// own act).
pub fn reviewed_by(point: Point(o, k), set: String) -> Point(o, k) {
  Point(..point, reviewers: Some(set))
}

/// A world event that expires an occurrence about the same subject that
/// has not been released, reported with `happened`: one still undecided,
/// and one accepted and held, since nothing is released while it is held.
pub fn superseded_by(point: Point(o, k), event: String) -> Point(o, k) {
  Point(..point, superseded_by: [event, ..point.superseded_by])
}

/// The point's name.
pub fn name(point: Point(o, k)) -> String {
  point.name
}

/// The point's output codec.
pub fn codec(point: Point(o, k)) -> Codec(o) {
  point.output
}

/// The verdicts the point allows.
pub fn verdicts(point: Point(o, k)) -> Verdicts {
  point.verdicts
}

/// Every fact a policy for this point may read, with its type.
pub fn declared(point: Point(o, k)) -> List(#(String, Kind)) {
  let own =
    list.reverse(point.facts)
    |> list.map(fn(declared) { #(declared.0, kind_of_source(declared.1)) })
  case point.after_correction {
    AsksAgain(_) ->
      list.append(
        own,
        list.map(fact.judgment_counts(), fn(name) { #(name, fact.NumberFact) }),
      )
    KeepsTheAnswer -> own
  }
}

fn kind_of_source(source: Source(o)) -> Kind {
  case source {
    FromOutput(kind:, ..) | FromSignal(kind:) | FromAnswer(kind:, ..) -> kind
  }
}

/// The facts a policy reads about a recommendation: the facts the point
/// computes from its output, the declared signals it carries, and the
/// declared answers consulted points returned (`informed`). Each fact is
/// taken only from the source its point declares, so a signal never
/// stands for an output fact or a consulted point's answer.
pub fn policy_facts(
  point: Point(o, k),
  recommendation: Recommendation(o),
  informed informed: Facts,
) -> Facts {
  let from = fn(facts: Facts, keep: fn(Source(o)) -> Bool) {
    list.filter(facts, fn(named) {
      case list.key_find(point.facts, named.0) {
        Ok(source) -> keep(source)
        Error(Nil) -> False
      }
    })
  }
  list.flatten([
    list.filter_map(list.reverse(point.facts), fn(declared) {
      case declared.1 {
        FromOutput(compute:, ..) ->
          Ok(#(declared.0, compute(recommendation.output)))
        FromSignal(..) | FromAnswer(..) -> Error(Nil)
      }
    }),
    from(recommendation.signals, fn(source) {
      case source {
        FromSignal(..) -> True
        FromOutput(..) | FromAnswer(..) -> False
      }
    }),
    from(informed, fn(source) {
      case source {
        FromAnswer(..) -> True
        FromOutput(..) | FromSignal(..) -> False
      }
    }),
  ])
}

/// The faults of facts that arrive from one source: each must be declared
/// with that source and its declared type.
fn fact_faults(
  point: Point(o, k),
  facts: Facts,
  from source: fn(Source(o)) -> Bool,
) -> List(Fault) {
  list.filter_map(facts, fn(named) {
    let #(name, value) = named
    case list.key_find(point.facts, name) {
      Ok(declared) ->
        case source(declared), kind_of_source(declared) == fact.kind_of(value) {
          False, _ -> Ok(policy.UndeclaredFact(name))
          True, True -> Error(Nil)
          True, False ->
            Ok(policy.WrongKind(
              fact: name,
              declared: kind_of_source(declared),
              used: fact.kind_of(value),
            ))
        }
      Error(Nil) -> Ok(policy.UndeclaredFact(name))
    }
  })
}

/// Whether a policy may be published for this point: it reads only facts
/// the point declares, each as its declared type. Call it before storing a
/// policy version. The desk checks it again each time it reads a policy.
pub fn publishable(
  point: Point(o, k),
  policy: Policy,
) -> Result(Nil, List(Fault)) {
  let reserved = case point.after_correction {
    AsksAgain(_) ->
      list.filter_map(point.facts, fn(declared) {
        case list.contains(fact.judgment_counts(), declared.0) {
          True -> Ok(policy.ReservedFact(declared.0))
          False -> Error(Nil)
        }
      })
    KeepsTheAnswer -> []
  }
  case reserved, policy.check(policy, declared: declared(point)) {
    [], checked -> checked
    reserved, Ok(Nil) -> Error(reserved)
    reserved, Error(faults) -> Error(list.append(reserved, faults))
  }
}

// -- Tools --------------------------------------------------------------------

/// A guard states facts about the world for a subject, such as "the
/// service window is open". Its parameters are the transaction and the
/// subject. A check that needs the output, such as an amount against a
/// balance, belongs in the release check (`checking`), where its evidence
/// is recorded; a threshold on the output belongs in the policy. A guard
/// built inside `drives` can close over the output, and nothing stops it;
/// do not. It returns the evidence it relied on, which the release
/// records, or a `Stop`.
pub type Guard(tx) =
  fn(tx, Subject) -> Result(List(Ref), Stop)

/// What the release check sees: the output about to be released, who it
/// is about, the context it was recommended from, and the release's
/// idempotency key. It is a plain value; no executor accepts it.
pub type ToRelease(output) {
  ToRelease(
    output: output,
    subject: Subject,
    context: Manifest,
    /// A stable key for the outside effect: the idempotency key a
    /// provider is sent and the cause a command log cites. An uncertain
    /// outcome is settled by looking the effect up by this key. (A
    /// record's key is `Key`.)
    release_key: String,
  )
}

/// A final output being released. Only the desk constructs one, for one
/// release attempt, inside the savepoint, after the guard and the release
/// check allowed it, and hands it to the gated tool's executor alone. If
/// the executor refuses, the attempt rolls back and no release happened:
/// an executor must not keep the value or pass it on, because it names a
/// release only within the call it was handed to. A gated tool's executor
/// accepts nothing else.
pub opaque type Released(output) {
  Released(
    occurrence: Key,
    key: String,
    subject: Subject,
    parent: Option(Parent),
    by: Decider,
    output: output,
    context: Manifest,
  )
}

/// The released output.
pub fn output(released: Released(o)) -> o {
  released.output
}

/// A stable key for the outside effect: the idempotency key a provider is
/// sent and the cause a command log cites. An uncertain outcome is settled
/// by looking the effect up by this key. (A record's key is `Key`.)
pub fn release_key(released: Released(o)) -> String {
  released.key
}

/// Who the release is about.
pub fn subject(released: Released(o)) -> Subject {
  released.subject
}

/// The key of the occurrence that was released.
pub fn occurrence_of(released: Released(o)) -> Key {
  released.occurrence
}

/// What the occurrence hangs from: the run to follow on, or the occurrence
/// that consulted this one.
pub fn parent(released: Released(o)) -> Option(Parent) {
  released.parent
}

/// The context the occurrence was recommended from: its references, never
/// the output. A release check (`checking`) or an executor that must know
/// which revision of the subject the occurrence is about reads it here.
pub fn context_of(released: Released(o)) -> Manifest {
  released.context
}

/// Who accepted the output: a policy version or a validator. An executor
/// that attributes its writes uses this.
pub fn decider(released: Released(o)) -> Decider {
  released.by
}

/// A gated tool: a guard, and an executor that accepts nothing but a
/// released output. Its `name` is recorded on the release. The guard, the
/// desk's release check and the executor run in that order inside one
/// savepoint (`store.atomically`), so an executor that writes and
/// then returns `Error` leaves nothing behind, and the release records the
/// evidence of both the guard and the check. `drives` picks the tool from
/// the output; see `Guard` for what a guard should and should not read.
pub type Gated(output, tx) {
  Gated(
    name: String,
    guard: Guard(tx),
    execute: fn(tx, Released(output)) -> Result(Nil, Stop),
  )
}

// -- The desk -------------------------------------------------------------------

/// A decision point bound to its gated tool, its current policy and a
/// storage port. Build one per point wherever it is needed; it holds no
/// state. It has its point's kind (`Ordinary` or `Bundled`), which picks
/// the verdict verbs that accept it.
pub opaque type Desk(output, kind, tx) {
  Desk(
    point: Point(output, kind),
    tool: fn(output) -> Gated(output, tx),
    policy: fn(tx) -> Result(Policy, String),
    port: Port(tx),
    consult: fn(tx, Consultation(output)) -> Result(Nil, String),
    check: fn(tx, ToRelease(output)) -> Result(List(Ref), Stop),
    items: Option(fn(tx) -> Result(ItemPolicy, String)),
    /// Hands the named item of a bundle occurrence to the named delegate
    /// point (`handing_over`).
    hand: fn(tx, Occurrence(output), String, String) ->
      Result(Nil, HandlerFailure),
    recall: fn(tx, Recall) -> Result(Nil, HandlerFailure),
    /// Returns a settled delegate occurrence's result to its bundle
    /// (`returning`).
    returning: Option(fn(tx, Occurrence(output)) -> Result(Nil, HandlerFailure)),
  )
}

/// What a policy's `Consult` hands to the consulted decision point.
pub type Consultation(output) {
  Consultation(
    point: String,
    occurrence: Key,
    subject: Subject,
    context: Manifest,
    recommendation: Recommendation(output),
  )
}

/// A desk for `point`. `drives` picks the gated tool for a final output,
/// so a point whose output has several variants can drive one tool per
/// variant. The tool it returns closes over that output, and so can its
/// guard; a guard should read only its parameters, the transaction and the
/// subject, and leave checks on the output to `checking` (where their
/// evidence is recorded) and thresholds to the policy. `under` reads the current policy in the caller's transaction,
/// so publishing a version is a write. `over` is the storage port.
pub fn desk(
  point: Point(o, k),
  drives tool: fn(o) -> Gated(o, tx),
  under policy: fn(tx) -> Result(Policy, String),
  over port: Port(tx),
) -> Desk(o, k, tx) {
  Desk(
    point:,
    tool:,
    policy:,
    port:,
    consult: fn(_, consultation) {
      Error("no decision point is wired to answer " <> consultation.point)
    },
    check: fn(_, _) { Ok([]) },
    items: None,
    hand: fn(_, _, _, point) {
      Error(ApplicationFailed(
        "no delegate point is wired to judge an item at " <> point,
      ))
    },
    recall: fn(_, _) { Ok(Nil) },
    returning: None,
  )
}

/// One item of a bundle handed to a delegate point, as the bundle desk's
/// `handing_over` handler receives it (ADR 0078): pass it to `take` on the
/// desk of the delegate point it names (`hand_over_point`), in the same
/// transaction. Only the library builds one and only `take` reads it, so
/// the delegate occurrence is always the library's own: its id is the key
/// the bundle later recalls and matches its return by.
pub opaque type HandOver(o) {
  HandOver(
    /// The bundle occurrence the item belongs to.
    bundle: Key,
    point: String,
    /// The key of the delegate occurrence: from the bundle's key, the
    /// item's name and the how-manieth hand-over of the item this is.
    key: Key,
    subject: Subject,
    /// The bundle recommendation's context, whole, and a reference to the
    /// bundle's record at its recommendation (`Ref("occurrence", bundle,
    /// seq)`), so the delegate's card can show the other commands as
    /// recommended and none of the operators' judgments.
    context: Manifest,
    /// The one command, with the bundle's recommender and no signals.
    recommendation: Recommendation(o),
  )
}

/// The delegate point a hand-over goes to: the desk to `take` it at.
pub fn hand_over_point(hand_over: HandOver(o)) -> String {
  hand_over.point
}

/// A delegate occurrence the bundle no longer needs, because the bundle
/// settled first: expire it with `recall` on the delegate point's desk.
pub opaque type Recall {
  Recall(bundle: Key, point: String, key: Key)
}

/// The delegate point the recalled item was handed to.
pub fn recall_point(recall: Recall) -> String {
  recall.point
}

/// A delegate occurrence's result for its bundle, as the delegate desk's
/// `returning` handler receives it: pass it to `returned` on the bundle
/// desk, in the same transaction.
pub opaque type Return(o) {
  Return(
    bundle: Key,
    /// The key the bundle gave the delegate occurrence when it handed the
    /// item over. It names the hand-over: the bundle finds the item by it.
    key: Key,
    from: String,
    /// Who judged it at the delegate point, when a person did.
    by: Option(String),
    outcome: ReturnOutcome(o),
  )
}

/// How a delegate occurrence settled.
pub type ReturnOutcome(o) {
  /// Released as handed over.
  ReturnApproved
  /// Released corrected to `command`, for `reason`.
  ReturnCorrected(command: o, reason: Reason)
  /// Rejected, for `reason`.
  ReturnRejected(reason: Reason)
  /// Settled without a verdict: expired, withdrawn or refused, as `cause`
  /// says.
  ReturnUnjudged(cause: String)
}

/// The bundle a return goes to.
pub fn return_bundle(sent: Return(o)) -> Key {
  sent.bundle
}

/// How the delegate occurrence settled.
pub fn return_outcome(sent: Return(o)) -> ReturnOutcome(o) {
  sent.outcome
}

/// The key of the delegate occurrence for the `n`th hand-over of `item`
/// from `bundle`: each hand-over of an item gets a key of its own, and
/// `take`, the return and the recall all compute it here. It is built,
/// never parsed: a return is matched by comparing keys.
///
/// The readable form is `<bundle>/<item>/<n>`. A slash in the item name is
/// escaped, so that form names one hand-over only (`a` handing over `b/c`
/// and `a/b` handing over `c` would otherwise share it). A bundle key is
/// itself a key, so the readable form of a long one, or of a long item
/// name, may not be a key: when it is not (too long, or an item name that
/// holds U+0000), it is replaced by `hand-over:` and the SHA-256 of the
/// readable form, 74 bytes. The two forms never meet, since the readable
/// one always holds a slash and the other never does, and two hand-overs
/// share a digest only if SHA-256 collides.
fn delegate_key(bundle: Key, item: String, n: Int) -> Key {
  let escaped = item |> string.replace("%", "%25") |> string.replace("/", "%2F")
  let readable =
    keys.to_string(bundle) <> "/" <> escaped <> "/" <> int.to_string(n)
  case keys.new(readable) {
    Ok(key) -> key
    Error(_) -> {
      // 74 bytes of ASCII: always a key.
      let assert Ok(key) = keys.new("hand-over:" <> model.digest(readable))
      key
    }
  }
}

/// The trigger kind of a delegate occurrence's proposal. It only names the
/// trigger: an application may use the same kind for its own proposals, so it
/// proves nothing. What makes an occurrence a delegate is its parent
/// (`is_delegate`).
const hand_over_kind = "hand_over"

/// The name a delegate occurrence's `released` entry gives in place of a
/// gated tool: its release is the return to its bundle.
pub const return_tool = "return"

/// Whether the occurrence is a delegate occurrence: one `take` recommended
/// for an item a bundle handed over. Its parent says so, and nothing else
/// does: only `take` records `ParentBundle`, which no proposal can hang from
/// (`HangsFrom`). So no occurrence an application recommended, under whatever
/// trigger kind and parent, is released without its tool.
fn is_delegate(current: Occurrence(o)) -> Bool {
  case current.parent {
    Some(vocabulary.ParentBundle(_)) -> True
    Some(vocabulary.ParentRun(_))
    | Some(vocabulary.ParentOccurrence(_))
    | None -> False
  }
}

/// How a bundle point's desk hands an item to a delegate point and takes
/// one back (ADR 0078). `hand` passes the hand-over to `decisions.take` on
/// the desk of the delegate point it names (`hand_over_point`); `recall`
/// expires a delegate occurrence whose bundle settled first, with
/// `decisions.recall` on that desk (`recall_point`). Both run in the
/// transaction of the verb that needs them.
pub fn handing_over(
  desk: Desk(Bundle(o), Bundled, tx),
  hand hand: fn(tx, HandOver(o)) -> Result(Nil, HandlerFailure),
  recall recall: fn(tx, Recall) -> Result(Nil, HandlerFailure),
) -> Desk(Bundle(o), Bundled, tx) {
  let handing = fn(tx, current: Occurrence(Bundle(o)), name: String, point) {
    let standing = occurrence.standing(current).0
    case bundle.named(bundle.items(standing), name) {
      Error(Nil) ->
        Error(ApplicationFailed("the bundle holds no item " <> name))
      Ok(command) ->
        hand(
          tx,
          HandOver(
            bundle: current.id,
            point:,
            key: delegate_key(
              current.id,
              name,
              occurrence.hand_overs(current, name),
            ),
            subject: current.subject,
            context: vocabulary.Manifest(
              ..current.context,
              refs: list.append(current.context.refs, [
                // The bundle's record at its recommendation: the commands
                // as recommended, and none of the operators' judgments.
                Ref(
                  kind: "occurrence",
                  id: keys.to_string(current.id),
                  revision: int.to_string(recommended_seq(current)),
                ),
              ]),
            ),
            recommendation: vocabulary.Recommendation(
              ..current.recommendation,
              output: command,
              signals: [],
            ),
          ),
        )
    }
  }
  Desk(..desk, hand: handing, recall:)
}

/// The sequence number of the occurrence's `recommended` entry.
fn recommended_seq(current: Occurrence(o)) -> Int {
  list.find_map(current.entries, fn(entry) {
    case entry.event {
      entry.Recommended(..) -> Ok(entry.seq)
      _ -> Error(Nil)
    }
  })
  |> result.unwrap(1)
}

/// Recommend the delegate occurrence of a hand-over at its delegate point
/// (ADR 0078), in the transaction of the hand-over: the bundle desk's
/// `hand` handler calls it with the hand-over it received, on the desk of
/// the point the hand-over names.
///
/// The occurrence is the library's own. Its id is the hand-over's key, its
/// trigger names the hand-over, it hangs from the bundle, and it carries
/// the bundle's context and recommender with the one command as its
/// output. It is judged with the ordinary verbs; its release runs no tool
/// and is the return to the bundle.
///
/// The delegate's record begins with an expectation due now and its
/// recommendation, written together, so the recommendation is never late.
/// A hand-over taken again finds the occurrence it made and writes
/// nothing. A desk of another point than the hand-over names is refused
/// `HandOverFailed`, and a key that already holds anything but this
/// hand-over's occurrence `KeyTaken`.
pub fn take(
  desk: Desk(o, Ordinary, tx),
  tx: tx,
  hand_over: HandOver(o),
) -> Result(Occurrence(o), Refusal) {
  run(desk, tx, hand_over.key, Taking(hand_over:))
  |> result.try(begun)
}

/// The rules of `take`, on the entries loaded under the hand-over's key.
fn taking(
  ground: Ground(o, k),
  key: Key,
  entries: List(Entry(o)),
  now: Timestamp,
  hand_over: HandOver(o),
) -> Result(Change(o), Refusal) {
  let point = ground.point
  let trigger =
    vocabulary.Trigger(kind: hand_over_kind, id: keys.to_string(hand_over.key))
  let parent = vocabulary.ParentBundle(hand_over.bundle)
  case occurrence.fold(key, entries) {
    // The delegate's expectation and recommendation, in one append: due
    // now, and never late (ADR 0098).
    Error(occurrence.NoEntries) -> {
      use #(expected, _) <- result.try(expected_event(
        point,
        expectation(
          trigger:,
          about: hand_over.subject,
          recommend_by: At(now),
          tries: budget.one,
        ),
        now,
      ))
      begin(
        ground,
        key,
        Proposal(
          ..proposal(
            context: hand_over.context,
            recommending: hand_over.recommendation,
          ),
          parent: Some(parent),
        ),
        NewKey(expected:, decide_by: None),
        now,
      )
      |> result.map(grew)
    }
    // An occurrence already under the key must be this hand-over's own.
    Ok(found) -> {
      use taken <- result.try(mine(point, found))
      check(
        taken.trigger == trigger && taken.parent == Some(parent),
        KeyTaken(point: taken.point),
      )
      |> result.replace(Unchanged)
    }
    // A key the application expected is not the hand-over's.
    Error(occurrence.NotYet(pending)) -> Error(KeyTaken(point: pending.point))
    Error(occurrence.NoRecommendation) -> Error(not_a_record())
  }
}

/// How a delegate point's desk returns its results (ADR 0078): when an
/// occurrence `take` recommended at it settles, `with` runs in the
/// same transaction and passes the `Return` to `returned` on the bundle
/// desk. A recalled occurrence returns nothing.
pub fn returning(
  desk: Desk(o, k, tx),
  with send: fn(tx, Return(o)) -> Result(Nil, HandlerFailure),
) -> Desk(o, k, tx) {
  let returning = fn(tx, current: Occurrence(o)) {
    case return_of(current) {
      Some(sent) -> send(tx, sent)
      None -> Ok(Nil)
    }
  }
  Desk(..desk, returning: Some(returning))
}

/// The return a settled delegate occurrence sends its bundle, or `None`
/// when it is not a delegate occurrence (one `take` recommended), has not
/// settled, or was recalled. Only the library builds a `Return`, from the
/// record, so none can be forged.
pub fn return_of(current: Occurrence(o)) -> Option(Return(o)) {
  case current.parent {
    Some(vocabulary.ParentBundle(id: bundle)) -> {
      let by = case occurrence.decided_by(current) {
        Some(occurrence.APerson(subject:)) -> Some(subject)
        _ -> None
      }
      let sent = fn(outcome) {
        Some(Return(
          bundle:,
          key: current.id,
          from: current.point,
          by:,
          outcome:,
        ))
      }
      case current.status {
        occurrence.Released(final:, ..) ->
          case final == current.recommendation.output {
            True -> sent(ReturnApproved)
            False ->
              sent(ReturnCorrected(
                command: final,
                reason: last_correction_reason(current),
              ))
          }
        occurrence.Rejected(reason:, ..) -> sent(ReturnRejected(reason:))
        // The bundle recalled it: nobody waits for its return.
        occurrence.Expired(ending.Recalled) -> None
        occurrence.Expired(ending.DeadlinePassed) ->
          sent(ReturnUnjudged("expired"))
        occurrence.Expired(ending.Superseded(event:)) ->
          sent(ReturnUnjudged("superseded by " <> event))
        // No verb writes a delegate that began expired after its
        // expectation ended: `take` refuses an expected key and `settle` a
        // bundle parent. Named for exhaustiveness, unjudged, with how.
        occurrence.Expired(ending.Abandoned(_) as cause)
        | occurrence.Expired(ending.GaveUp(_) as cause) ->
          sent(ReturnUnjudged(ending.describe(cause)))
        occurrence.Withdrawn(..) -> sent(ReturnUnjudged("withdrawn"))
        occurrence.Refused(..) -> sent(ReturnUnjudged("refused"))
        // Not settled: nothing to return yet.
        occurrence.Recommended(..)
        | occurrence.Awaiting(..)
        | occurrence.WaitingForReturns
        | occurrence.Accepted(..)
        | occurrence.Held(..) -> None
      }
    }
    Some(vocabulary.ParentRun(_))
    | Some(vocabulary.ParentOccurrence(_))
    | None -> None
  }
}

fn last_correction_reason(current: Occurrence(o)) -> Reason {
  list.filter_map(occurrence.verdicts(current), fn(given) {
    case given.verdict {
      Correct(reason:, ..) -> Ok(reason)
      _ -> Error(Nil)
    }
  })
  |> list.last
  |> result.unwrap(vocabulary.Reason("corrected", None))
}

/// The item policy of a bundle point's desk, read in the caller's transaction
/// like the policy (ADR 0078): at admission it pre-judges every command, and
/// the pre-judgments are kept on the `policy_applied` entry. Without it, a
/// bundle has no pre-judgments and the operator judges the whole list.
pub fn item_policy(
  desk: Desk(Bundle(o), Bundled, tx),
  under items: fn(tx) -> Result(ItemPolicy, String),
) -> Desk(Bundle(o), Bundled, tx) {
  Desk(..desk, items: Some(items))
}

/// How this desk reaches the points its policy may consult. The handler
/// recommends at the consulted point, whose gated tool calls `inform` on
/// this occurrence, in this transaction or a later one.
pub fn consulting(
  desk: Desk(o, k, tx),
  with consult: fn(tx, Consultation(o)) -> Result(Nil, String),
) -> Desk(o, k, tx) {
  Desk(..desk, consult:)
}

/// A check the release makes with the output in hand, such as "the amount
/// is covered by the balance": it runs after the gated tool's guard and
/// before its executor, inside the same savepoint, and returns the
/// evidence it relied on, which the release records beside the guard's in
/// `relied`, or a `Stop`. It sees a `ToRelease`, never a `Released`, so it
/// cannot reach the executor. A threshold on the output alone belongs in
/// the policy; this is for a fact of the world that must be compared with
/// the output at release.
pub fn checking(
  desk: Desk(o, k, tx),
  with check: fn(tx, ToRelease(o)) -> Result(List(Ref), Stop),
) -> Desk(o, k, tx) {
  Desk(..desk, check:)
}

/// The desk's point.
pub fn point_of(desk: Desk(o, k, tx)) -> Point(o, k) {
  desk.point
}

/// What a recommender proposes. The trigger and the subject are the key's
/// expectation's. Build one with `proposal` and add what applies with
/// `asked_by`, `hanging_from` and `valid_until`.
pub opaque type Proposal(output) {
  Proposal(
    context: Manifest,
    recommendation: Recommendation(output),
    parent: Option(Parent),
    requester: Option(String),
    valid_until: Option(Timestamp),
  )
}

/// A proposal that hangs from nothing and that nobody asked for.
pub fn proposal(
  context context: Manifest,
  recommending recommendation: Recommendation(o),
) -> Proposal(o) {
  Proposal(
    context:,
    recommendation:,
    parent: None,
    requester: None,
    valid_until: None,
  )
}

/// The person who asked. `SomeoneElseHolding` keeps them from approving
/// it. A recommendation by `Person(subject)` is that person's request
/// without this.
pub fn asked_by(proposal: Proposal(o), requester: String) -> Proposal(o) {
  Proposal(..proposal, requester: Some(requester))
}

/// What the occurrence hangs from, so settling it can start what follows:
/// a run, or the occurrence that consulted this one. Only a hand-over
/// hangs an occurrence from a bundle, so a proposal cannot.
pub fn hanging_from(proposal: Proposal(o), parent: HangsFrom) -> Proposal(o) {
  let parent = case parent {
    vocabulary.FromRun(run:) -> vocabulary.ParentRun(run:)
    vocabulary.FromOccurrence(id:) -> vocabulary.ParentOccurrence(id:)
  }
  Proposal(..proposal, parent: Some(parent))
}

/// The occurrence's own deadline, an instant the application knows, such
/// as the end of a service window. The deadline written on the
/// recommendation is the earliest of this, the point's validity counted
/// from the recommendation, and the decision deadline the key's expectation
/// carries (`decided_by`): a proposal brings a deadline earlier, never later.
/// When it has already passed, the recommendation is recorded and expires
/// at once. The instant is kept in whole milliseconds, rounded down.
pub fn valid_until(
  proposal: Proposal(o),
  at deadline: Timestamp,
) -> Proposal(o) {
  Proposal(..proposal, valid_until: Some(whole_milliseconds(deadline)))
}

/// Why a verb did not do what was asked. Every refusal leaves nothing the
/// caller must keep: roll the transaction back.
///
/// `Refusal` may gain variants in a minor release; keep a `_` branch.
pub type Refusal {
  /// No occurrence of this point has this id.
  UnknownOccurrence
  /// The key was tried and nothing was recommended yet; these are the
  /// failed attempts.
  NotRecommended(attempts: List(occurrence.FailedAttempt))
  /// The occurrence is not waiting for this: it settled, or its deadline
  /// passed, or it waits for a consulted point.
  NotAwaiting
  /// The occurrence no longer waits because `by`'s verdict settled it:
  /// accepted it (held or released after) or rejected it. Only a verdict
  /// settles this way; an occurrence that expired, was withdrawn or was
  /// refused by the tool is `NotAwaiting`. The same verdict sent again on
  /// the same card or ticket is not refused: it returns the occurrence.
  AlreadyDecided(by: String)
  /// This validator may not open or decide this occurrence.
  NotEligible
  /// The point's declaration does not allow this verdict.
  VerdictNotAllowed
  /// A rejection or a correction needs a reason category.
  ReasonRequired
  /// A verdict for missing context needs a note saying what was missing.
  NoteRequired
  /// The card names no recorded showing of this occurrence to this
  /// validator: a ticket for someone else, or a card opened while the
  /// occurrence was not waiting for verdicts.
  NeverShown
  /// The output that stands was corrected after this card was shown. Open
  /// the card again to see the output the verdict would be about.
  OutputChanged
  /// The occurrence is not on hold, or its hold has already ended.
  NotHeld
  /// Only whoever decided may withdraw.
  NotTheDecider
  /// The occurrence has not been released, so nothing outside the database
  /// can have happened yet.
  NotReleased
  /// The occurrence was not sampled for a review, or is not released yet.
  NotSampled
  /// The occurrence has not settled, so there is no outcome to assess.
  NotSettled
  /// The occurrence is not waiting for an answer from this point.
  NotConsulting
  /// A bundle verb was given a reason for this item, which is in neither
  /// the list the card showed nor the final list.
  UnknownItem(item: String)
  /// A bundle verb was given two reasons for this item.
  ReasonGivenTwice(item: String)
  /// `with_judgment` or `review_bundle` changed this item (corrected,
  /// removed or added it) without a reason for it.
  ReasonMissing(item: String)
  /// A recommendation's signals, or a consulted point's answer, hold facts
  /// the point does not declare from that source, or of the wrong type: a
  /// signal must be declared with `signal`, an answer with `answer` from
  /// the point that gives it.
  InvalidFacts(faults: List(Fault))
  /// The guard or the gated tool refused the release. `give` undid the
  /// verdict, and the refusal is on the record in the same transaction.
  ToolRefused(reason: String)
  /// The policy, asked again on the list this verdict would leave, denies
  /// it (`policy.Deny`); `version` is that policy's. A deny is never passed:
  /// change the list or reject it. `give` put the refusal on the record in
  /// the same transaction; `preview` writes nothing.
  PolicyDenies(reason: Reason, version: Int)
  /// The guard, the release check or the tool could not tell (`Unsure`).
  /// Nothing was recorded; roll back and try again later.
  ToolUnsure(reason: String)
  /// The handler wired with `consulting` failed to ask `point`.
  ConsultFailed(point: String, reason: String)
  /// The handler wired to hand an item over failed to ask the delegate
  /// point `point`, or no handler is wired. When the desk it called
  /// refused, `reason` describes that refusal, unless the refusal says to
  /// redeliver: that one is returned as it is. `ReturnFailed` and
  /// `RecallFailed` hold the same.
  HandOverFailed(point: String, reason: String)
  /// `with_judgment` leaves out an item the item policy left to a person:
  /// every such item is judged explicitly.
  ItemUnjudged(item: String)
  /// The judgment given to `with_judgment` names an item the list does not
  /// hold, or adds one it already holds.
  BadJudgment(fault: bundle.JudgmentFault)
  /// The judgment given to `with_judgment` removes every item: a bundle is
  /// never empty, so reject the list instead.
  NothingLeft
  /// The judgment given to `with_judgment` names an item that is out with
  /// a delegate point: only its delegate judges it.
  ItemHandedOver(item: String)
  /// `returned` with a return no item of the bundle is out for: `key` is
  /// the delegate key the return carries. The bundle handed nothing to that
  /// point under it, the item returned already or was handed over again
  /// since, or the bundle settled.
  NotHandedOver(key: Key)
  /// The handler wired with `returning` failed to return a delegate
  /// occurrence's result to its bundle.
  ReturnFailed(reason: String)
  /// The handler wired with `handing_over` failed to recall the delegate
  /// occurrence at `point` of a bundle that settled.
  RecallFailed(point: String, reason: String)
  /// The key's expectation ended before anything was recommended under it,
  /// with this cause: it lapsed at its own deadline by the store clock
  /// (`DeadlinePassed`; the instant is on the record), a newer event
  /// superseded it (`Superseded`), the application abandoned it
  /// (`Abandoned`) or gave up on it (`GaveUp`, with the failure). Nothing
  /// can be decided under the key. Nothing was written. `read` and every
  /// verb that needs an occurrence refuse such a key this way. A runtime
  /// drops the job as done.
  EndedBefore(cause: ending.ExpiryCause)
  /// `attempt`, `settle` or `work` on a key nothing
  /// expects: it holds nothing. Its expectation may not be visible yet
  /// (its transaction has not committed), so a runtime delivers the job
  /// again after a backoff, and sets it aside once the attempts are used.
  NotExpected
  /// `expect` or `recommend_once` on a key expected about another
  /// subject, or, while it is open, for another trigger. These are the
  /// key's. Nothing was written.
  ExpectedOtherwise(trigger: Trigger, subject: Subject)
  /// A deadline no store can hold: beyond the year 9999. Nothing was
  /// written.
  BadDeadline
  /// The key already holds a record this verb may not use, of `point`.
  /// `recommend_once`, `expect` or `settle` meet it on a key another
  /// point's record holds: keys are one namespace across every point of a
  /// store. `take` meets it on a delegate key that holds anything but the
  /// hand-over's own occurrence, such as a key the application expected
  /// at the delegate point itself; `point` then names that point.
  KeyTaken(point: String)
  /// `expect`, `attempt` or `settle` was given the key of a delegate
  /// occurrence, which hangs from the bundle that handed it an item: the
  /// key belongs to its hand-over, and only `take` recommends it.
  ReservedParent(bundle: Key)
  /// `recommend_once` or `settle` was given reads
  /// that give one read two contents: on the recommendation, across it and
  /// the reads of the cascade stages that abstained before it, or on the
  /// failure. No run makes such reads, and no replay could give each reader
  /// what it received, so nothing was written.
  ContradictoryReads(two: vocabulary.TwoContents)
  /// The policy could not be read.
  NoPolicy(reason: String)
  /// The policy read for this point fails `publishable`.
  Unpublishable(faults: List(Fault))
  /// The stored record does not decode with this point's codec. `reason`
  /// names the entry and the cause the codec gave.
  Unreadable(reason: String)
  /// The point's codec cannot encode an output to be stored.
  Unencodable(reason: String)
  /// The store refused or failed.
  StoreFailed(error: StoreError)
}

/// Why a handler the application wrote (a settlement follower, a wake-up
/// or job handler) failed: one type both runtimes take.
pub type HandlerFailure {
  /// A verb of the desk refused; `disposition` classifies it.
  DeskRefused(refusal: Refusal)
  /// The application's own work failed, such as a call to another system.
  ApplicationFailed(reason: String)
}

/// What becomes of a job whose handler failed, or of a call a desk refused.
/// A runtime decides everything from this value, without looking at the
/// failure.
pub type Handling {
  /// Deliver the job again soon, and do not count this failure: the store
  /// was contended, or its outcome is unknown. Nothing about the job is
  /// wrong.
  Redeliver
  /// Deliver the job again after a backoff, and count this failure toward
  /// setting the job aside: the application's own work failed, or a desk
  /// refusal that may pass later or may never pass. When the
  /// runtime's attempts are used, it sets the job aside as for `SetAside`.
  Backoff
  /// Set the job aside now for an operator, without delivering it again:
  /// the record does not decode, and every delivery would fail the same
  /// way.
  SetAside
  /// The job is done; drop it. The desk refused for a reason another
  /// delivery will not change: the occurrence moved on, the job was not
  /// eligible, or the request was malformed.
  Drop
}

/// What a runtime does with a handler's failure: the `disposition` of a
/// desk refusal, and `Backoff` for an application failure.
pub fn handling(failure: HandlerFailure) -> Handling {
  case failure {
    ApplicationFailed(_) -> Backoff
    DeskRefused(refusal:) -> disposition(refusal)
  }
}

/// What to do after a refusal, without reading its text. Every variant is
/// named here, so a new one cannot be classified by accident. The answer is
/// about the record the verb was called on: a refusal about another record
/// that a handler met reaches the caller as `HandOverFailed`,
/// `ReturnFailed` or `RecallFailed`.
///
/// | Refusal | Handling | Why |
/// | --- | --- | --- |
/// | `StoreFailed(Contended)`, `StoreFailed(Unavailable)` | `Redeliver` | Nothing written, or the outcome is unknown; another try is the remedy |
/// | `StoreFailed(Conflict)` | `Backoff` | A rerun reloads the record, but a conflict that repeats is a second writer that needs looking at |
/// | `NoPolicy`, `ConsultFailed`, `HandOverFailed`, `ReturnFailed`, `RecallFailed`, `ToolUnsure` | `Backoff` | May pass later (a policy published, a handler wired, a provider back), or may never |
/// | `NotExpected` | `Backoff` | The expectation's transaction may not have committed yet; a key that is never expected is set aside once the attempts are used |
/// | `Unreadable`, `Unpublishable`, `InvalidFacts`, `ContradictoryReads`, `Unencodable`, `KeyTaken`, `ReservedParent` | `SetAside` | An operator must fix the record, the policy, the answer, the reads, the codec or the key; the occurrence or its trigger still waits |
/// | every other refusal | `Drop` | The occurrence moved on (settled, decided, expired, not waiting for this), or the request can never apply |
pub fn disposition(refusal: Refusal) -> Handling {
  case refusal {
    StoreFailed(store.Contended(_)) | StoreFailed(store.Unavailable(_)) ->
      Redeliver
    StoreFailed(store.Conflict(_))
    | NoPolicy(_)
    | ConsultFailed(..)
    | HandOverFailed(..)
    | ReturnFailed(_)
    | RecallFailed(..)
    | ToolUnsure(_)
    | NotExpected -> Backoff
    Unreadable(_)
    | Unpublishable(_)
    | InvalidFacts(_)
    | ContradictoryReads(_)
    | Unencodable(_)
    | KeyTaken(_)
    | ReservedParent(_) -> SetAside
    UnknownOccurrence
    | NotRecommended(_)
    | NotAwaiting
    | AlreadyDecided(_)
    | NotEligible
    | VerdictNotAllowed
    | ReasonRequired
    | NoteRequired
    | NeverShown
    | OutputChanged
    | NotHeld
    | NotTheDecider
    | NotReleased
    | NotSampled
    | NotSettled
    | NotConsulting
    | UnknownItem(_)
    | ReasonGivenTwice(_)
    | ReasonMissing(_)
    | EndedBefore(_)
    | ExpectedOtherwise(..)
    | BadDeadline
    | ToolRefused(..)
    | PolicyDenies(..)
    | ItemUnjudged(_)
    | BadJudgment(_)
    | NothingLeft
    | ItemHandedOver(_)
    | NotHandedOver(_) -> Drop
  }
}

/// What a guard, a release check or an executor answers when a verb it
/// ran refused, or a store call of its own failed (pass
/// `StoreFailed(error)`), so the refusal keeps its meaning through the
/// verb that runs the tool:
///
/// | Refusal | Stop |
/// | --- | --- |
/// | `StoreFailed(Contended)` | `Contended`: nothing was written; the outer verb fails as contention |
/// | any other `Redeliver` or `Backoff` refusal | `Unsure`: the outer verb fails with `ToolUnsure` |
/// | a `SetAside` or `Drop` refusal | `Refuse` |
pub fn stop_for(refusal: Refusal) -> Stop {
  case refusal, disposition(refusal) {
    StoreFailed(store.Contended(detail:)), _ -> vocabulary.Contended(detail:)
    _, Redeliver | _, Backoff -> Unsure(describe(refusal))
    _, SetAside | _, Drop -> Refuse(describe(refusal))
  }
}

/// The reason category that requires a note: the validator knows
/// something the card does not show and must say what.
pub const missing_context = "missing_context"

/// The reason category of every correction a bundle verb records
/// (`with_judgment`, `review_bundle`), with no note: the verdict says only
/// that the list was revised, and the reason for each change is the item
/// reason beside it (`occurrence.item_reasons`). An application that
/// counts verdict reasons reads this category as "see the item reasons".
pub const revised = "revised"

/// A refusal as one line of text, for a person.
pub fn describe(refusal: Refusal) -> String {
  case refusal {
    UnknownOccurrence -> "no such occurrence"
    NotRecommended(attempts:) ->
      "nothing was recommended yet after "
      <> int.to_string(list.length(attempts))
      <> " failed attempts"
    NotAwaiting -> "the occurrence is not waiting for a verdict"
    AlreadyDecided(by:) -> "the occurrence was decided by " <> by
    NotEligible -> "this validator may not decide this occurrence"
    VerdictNotAllowed -> "the declaration does not allow this verdict"
    ReasonRequired -> "a rejection or a correction needs a reason"
    NoteRequired -> "say what was missing before deciding on missing context"
    NeverShown -> "this card was never shown to this validator"
    OutputChanged -> "the output was corrected after this card was shown"
    NotHeld -> "the occurrence is not on hold"
    NotTheDecider -> "only whoever decided may withdraw"
    NotReleased -> "the occurrence has not been released"
    NotSampled -> "the occurrence was not sampled for review"
    NotSettled -> "the occurrence has not settled yet"
    NotConsulting -> "the occurrence is not waiting for an answer from there"
    UnknownItem(item:) ->
      "the item " <> item <> " is in neither the list shown nor the final list"
    ReasonGivenTwice(item:) -> "the item " <> item <> " is given two reasons"
    ReasonMissing(item:) -> "the item " <> item <> " changed without a reason"
    InvalidFacts(faults:) ->
      "the facts are not declared from their source: "
      <> string.join(list.map(faults, policy.describe), "; ")
    ToolRefused(reason:) -> reason
    PolicyDenies(reason:, ..) -> denial_text(reason)
    ToolUnsure(reason:) -> "the tool could not tell: " <> reason
    ConsultFailed(point:, reason:) ->
      "consulting " <> point <> " failed: " <> reason
    HandOverFailed(point:, reason:) ->
      "handing an item to " <> point <> " failed: " <> reason
    ItemUnjudged(item:) -> "the item " <> item <> " needs a person's judgment"
    BadJudgment(fault: bundle.NotInList(item:)) ->
      "the judgment names " <> item <> ", which the list does not hold"
    BadJudgment(fault: bundle.AlreadyInList(item:)) ->
      "the judgment adds " <> item <> ", which the list already holds"
    BadJudgment(fault: bundle.ItemIsOut(item:)) ->
      "the judgment names " <> item <> ", which is out with its delegate point"
    BadJudgment(fault: bundle.HandedAndJudged(item:)) ->
      "the judgment both hands " <> item <> " over and judges it"
    BadJudgment(fault: bundle.NotADelegate(point:)) ->
      "the judgment hands an item to "
      <> point
      <> ", which the point does not declare as a delegate"
    NothingLeft -> "the judgment leaves no command; reject the list instead"
    ItemHandedOver(item:) ->
      "the item " <> item <> " is out with its delegate point"
    NotHandedOver(key:) ->
      "no item is out with that delegate point under the key "
      <> keys.to_string(key)
    ReturnFailed(reason:) -> "returning to the bundle failed: " <> reason
    RecallFailed(point:, reason:) ->
      "recalling the item at " <> point <> " failed: " <> reason
    KeyTaken(point:) -> "the key is taken by a record of " <> point
    ContradictoryReads(two:) ->
      "the reads give " <> two.name <> "(" <> two.argument <> ") two contents"
    ReservedParent(bundle:) ->
      "the key belongs to a hand-over from the bundle "
      <> keys.to_string(bundle)
    EndedBefore(cause:) ->
      "ended before it was recommended: " <> ending.describe(cause)
    NotExpected -> "nothing is expected under this key"
    ExpectedOtherwise(..) ->
      "the key is expected for another trigger or about another subject"
    BadDeadline -> "the deadline is beyond what a store can hold"
    NoPolicy(reason:) -> "the policy could not be read: " <> reason
    Unpublishable(faults:) ->
      "the policy cannot be used: "
      <> string.join(list.map(faults, policy.describe), "; ")
    Unreadable(reason:) -> "the record does not decode: " <> reason
    Unencodable(reason:) -> "the output does not encode: " <> reason
    StoreFailed(error:) -> store.describe(error)
  }
}

// -- Recommending -----------------------------------------------------------------

/// A key: the id of a record (`decisions/key`). A trigger's expectation
/// and recommendation live under it, and every verb that names a record
/// takes one. Build one with `key`, or take a fresh one with `new_key`.
pub type Key =
  keys.Key

/// Why a text is not a key: `decisions/key.KeyError`.
pub type KeyError =
  keys.KeyError

/// The key `text` names, when a store can hold it: not empty, at most
/// `decisions/key.max_bytes` bytes, and without U+0000.
pub fn key(text: String) -> Result(Key, KeyError) {
  keys.new(text)
}

/// A fresh key from the store (`new_id`), for a recommendation no trigger
/// names twice. An id that is not a key is a corrupt store: `Unreadable`.
pub fn new_key(desk: Desk(o, k, tx), tx: tx) -> Result(Key, Refusal) {
  stored_key(desk.port.new_id(tx))
}

/// An id a store gave back, read once as a key: one that is not a key is
/// a corrupt record, `Unreadable`.
fn stored_key(id: String) -> Result(Key, Refusal) {
  keys.from_store(id) |> result.map_error(Unreadable)
}

/// The key as text, as a store keeps it.
pub fn key_to_string(key: Key) -> String {
  keys.to_string(key)
}

/// Recommend under `key`, once: the only verb that starts an occurrence.
/// The record a key names always begins with its expectation.
///
/// - **A new key** gets the expectation and the recommendation in one
///   append, and answers `OnceRecommended(occurrence)`. A recommendation
///   written with its expectation is never late, so `recommend_by` does
///   not bound it, even when it has already passed (ADR 0098); its
///   `decided_by` bounds the decision as it bounds any.
/// - **A key already expected** is `expect`ed again with this expectation,
///   and when the expectation is still open its try is settled with
///   `Recommend(proposal)`: the same trigger delivered again finds the
///   occurrence it made, `OnceRecommended(first)`, and writes nothing; an
///   ended key answers `OnceEnded(cause)`; another subject, or another
///   trigger while the key is open, is refused `ExpectedOtherwise`.
///
/// Safe under concurrent deliveries because the port locks a key that does
/// not exist yet. A key another point's occurrence holds is refused
/// `KeyTaken`, so prefix keys with something the point owns; a
/// recommendation no trigger names twice takes `new_key`.
///
/// **Deadlines.** The deadline written on the recommendation is the
/// earliest of the point's validity counted from now, the proposal's
/// (`valid_until`) and the expectation's `decided_by`. When the
/// occurrence's own has already passed by the store clock, the
/// recommendation is recorded and the occurrence expires at once with
/// `DeadlinePassed`: no policy runs and nothing is shown or released.
///
/// A trigger whose key must be superseded while the model works is expected
/// first and settled through `attempt` and `settle`; see "The superseding
/// window" on `happened`.
pub fn recommend_once(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: Key,
  expectation expectation: Expectation,
  proposal proposal: Proposal(o),
) -> Result(Once(o), Refusal) {
  // A turn's `Recommending` in two steps, each appended on its own as the
  // desk always did: the expectation, then the open try's settlement.
  use ran <- result.try(run(
    desk,
    tx,
    key,
    RecommendingOnce(expectation:, proposal:),
  ))
  case standing_in(key, ran.record) {
    Recommended(found) -> Ok(OnceRecommended(found))
    Ended(cause) -> Ok(OnceEnded(cause))
    // Expecting it again wrote at most a nearer deadline: settle the open
    // try on what is stored now.
    Open(taken) ->
      run(desk, tx, key, Trying(attempt: taken, outcome: Recommend(proposal)))
      |> result.try(begun)
      |> result.map(OnceRecommended)
  }
}

/// `recommend_once` on a key that holds nothing: the expectation and the
/// recommendation together.
fn recommend_new(
  ground: Ground(o, k),
  key: Key,
  expectation: Expectation,
  proposal: Proposal(o),
  now: Timestamp,
) -> Result(Draft(o), Refusal) {
  use #(expected, _) <- result.try(expected_event(
    ground.point,
    expectation,
    now,
  ))
  begin(
    ground,
    key,
    proposal,
    NewKey(expected:, decide_by: expectation.decide_by),
    now,
  )
}

/// What `recommend_once` answers: the key's one occurrence, or how its
/// expectation ended before anything was recommended.
pub type Once(output) {
  /// The key's occurrence: the one just recommended, or the one the same
  /// trigger already made. It began expired when it came after a lapse,
  /// an abandon or a give-up: read its status.
  OnceRecommended(Occurrence(output))
  /// The key's expectation ended before anything was recommended, with
  /// this cause.
  OnceEnded(ending.ExpiryCause)
}

/// The occurrence `recommend_once` answered, or `EndedBefore(cause)` for a
/// key whose expectation ended before anything was recommended: the
/// refusal `read` gives such a key.
pub fn once_occurrence(once: Once(o)) -> Result(Occurrence(o), Refusal) {
  case once {
    OnceRecommended(found) -> Ok(found)
    OnceEnded(cause) -> Error(EndedBefore(cause))
  }
}

/// A proposal an application recommends hangs from no bundle, and its
/// reads give each read one content. The library's own proposals (`take`,
/// which hands a delegate the bundle's stored recommendation) are not
/// checked: they hang from the bundle by design, and their reads are the
/// bundle's, which this check passed when the bundle was recommended.
fn own_proposal(proposal: Proposal(o)) -> Result(Nil, Refusal) {
  let recommendation = proposal.recommendation
  // The stages that abstained read first, as the export orders them.
  vocabulary.abstained(recommendation.explanation)
  |> list.map(fn(stage) { stage.reads })
  |> list.append([recommendation.reads])
  |> one_content_each
}

/// A record that has not begun may still be expected or attempted: it has
/// not ended, and its own deadline has not passed by the store clock.
fn still_open(
  pending: occurrence.Pending,
  now: Timestamp,
) -> Result(Nil, Refusal) {
  case pending.ended, occurrence.pending_has_lapsed(pending, now) {
    Some(cause), _ -> Error(EndedBefore(cause))
    None, True -> Error(EndedBefore(ending.DeadlinePassed))
    None, False -> Ok(Nil)
  }
}

/// `events` added to a record that has not begun. When they leave the
/// record lapsed (an expectation whose deadline has already passed), its
/// expiry is added with them.
fn pending_write(
  key: Key,
  entries: List(Entry(o)),
  events: List(Event(o)),
  now: Timestamp,
) -> Result(Change(o), Refusal) {
  let after = fn(events) {
    list.append(entries, pending_entries(entries, events, now))
  }
  let written = after(events)
  let written = case occurrence.fold(key, written) {
    Error(occurrence.NotYet(pending)) ->
      case occurrence.pending_has_lapsed(pending, now) {
        True ->
          after(list.append(events, [entry.Expired(ending.DeadlinePassed)]))
        False -> written
      }
    _ -> written
  }
  case occurrence.fold(key, written) {
    Error(occurrence.NotYet(_)) -> Ok(Grew(after: written, owed: []))
    _ -> Error(not_a_record())
  }
}

fn pending_entries(
  entries: List(Entry(o)),
  events: List(Event(o)),
  now: Timestamp,
) -> List(Entry(o)) {
  let first = list.length(entries) + 1
  list.index_map(events, fn(event, index) {
    entry.Entry(seq: first + index, at: now, event:)
  })
}

// -- Expectations ----------------------------------------------------------------

/// When a recommendation must exist by: a span counted on the store clock
/// when `expect` runs, read after the key's lock, or an instant.
pub type Deadline {
  Within(Duration)
  At(Timestamp)
}

/// How many tries an expectation allows (ADR 0100): at least one.
/// `decisions/tries.Tries`; `tries` is the only constructor.
pub type Tries =
  budget.Tries

/// Why `tries` refused a count: `decisions/tries.TriesError`.
pub type TriesError =
  budget.TriesError

/// `count` tries, refused `TooFewTries` below one.
pub fn tries(count: Int) -> Result(Tries, TriesError) {
  budget.new(count)
}

/// A promise that a recommendation for a key will exist by an instant
/// (ADR 0092), within a number of tries (ADR 0100). `expectation` is the
/// only constructor, so there is no expectation without an end.
pub opaque type Expectation {
  Expectation(
    trigger: Trigger,
    subject: Subject,
    recommend_by: Deadline,
    decide_by: Option(Timestamp),
    tries: Tries,
  )
}

/// An expectation that a recommendation about `subject`, for `trigger`,
/// exists by `recommend_by`. At it, by the store clock, the expectation
/// lapses (`DeadlinePassed`), whether or not its wake-up is delivered.
/// It ends the expectation only: the decision of an occurrence recommended
/// in time is bounded by the point's validity, the proposal's deadline
/// and `decided_by`, never by this (ADR 0093).
///
/// `tries` is how many tries may fail before the expectation ends: the
/// failure of the last ends it `GaveUp` with that failure (ADR 0100), so
/// no caller counts attempts. Expected again, a key keeps the tries it was
/// first given.
pub fn expectation(
  trigger trigger: Trigger,
  about subject: Subject,
  recommend_by recommend_by: Deadline,
  tries tries: Tries,
) -> Expectation {
  Expectation(trigger:, subject:, recommend_by:, decide_by: None, tries:)
}

/// The tries an expectation allows before it gives up. A runtime that
/// bounds a key's deliveries reads them to refuse a bound below them.
pub fn expectation_tries(expectation: Expectation) -> Tries {
  expectation.tries
}

/// The decision deadline the occurrence that follows is given: one bound
/// of its effective deadline, with the point's validity counted from the
/// recommendation and the proposal's own. A `recommend_by` later than it
/// is brought to it, since nothing recommended after it could be decided.
/// Kept in whole milliseconds, rounded down; `expect` refuses one no
/// store can hold (`BadDeadline`). Given twice, the earlier instant is
/// kept: a deadline only moves earlier.
pub fn decided_by(expectation: Expectation, at at: Timestamp) -> Expectation {
  let at = whole_milliseconds(at)
  let decide_by =
    occurrence.earliest(option.values([Some(at), expectation.decide_by]))
  Expectation(..expectation, decide_by:)
}

/// Where an expectation stands: open, recommended or ended.
pub type Standing(output) {
  /// Nothing is recommended and nothing ended the expectation: the bearer
  /// may try, as this numbered attempt.
  Open(Attempt)
  /// The recommendation exists, and this is the first and only one. It
  /// began expired when it came after a lapse, an abandon or a give-up:
  /// read its status. Nothing is recommended after a supersession.
  Recommended(Occurrence(output))
  /// The expectation ended before anything was recommended, with this
  /// cause.
  Ended(ending.ExpiryCause)
}

/// The right to settle one numbered try (ADR 0094). Only `expect`,
/// `attempt` and `settle` make one. It is a value, not a lease, and it is
/// not stored: two holders of one number may both run, and the record
/// keeps at most one failed attempt for the number; a recommendation is
/// kept if it is the first, whatever its number. `settle` judges it against
/// the record under its key as it is: a desk of another point refuses it
/// `UnknownOccurrence`; a store where the key is not expected (another
/// store, or the same after the `expect` that gave it rolled back) refuses
/// it `NotExpected`; and where the key was expected again since, its number
/// is fresh or stale against that record like any other.
pub opaque type Attempt {
  Attempt(point: String, key: Key, number: Int, recommend_by: Timestamp)
}

/// The try's number: one more than the failed attempts on the record when
/// it was made.
pub fn attempt_number(attempt: Attempt) -> Int {
  attempt.number
}

/// The key the try is a try of.
pub fn attempt_key(attempt: Attempt) -> Key {
  attempt.key
}

/// The name of the point whose key the try is a try of.
pub fn attempt_point(attempt: Attempt) -> String {
  attempt.point
}

/// When the try's expectation lapses: its `recommend_by` as the store
/// resolved it.
pub fn attempt_due(attempt: Attempt) -> Timestamp {
  attempt.recommend_by
}

/// What a try came to.
pub type Outcome(output) {
  /// It recommended this proposal.
  Recommend(Proposal(output))
  /// It failed. The failure is history, and the application may try
  /// again, unless this was the expectation's last try: then the
  /// expectation ends `GaveUp` with this failure.
  Failed(Failure)
  /// It failed, and the application will not try again, whatever tries
  /// are left: the expectation ends `GaveUp` with this failure, kept on the
  /// ending whether or not the try was fresh. Use it to stop early when a
  /// try fails; the last try's `Failed` ends the expectation the same way.
  GaveUp(Failure)
  /// The application stops trying for a reason that is no failure (the
  /// input is gone, the trigger no longer matters, its job was set aside):
  /// the expectation ends `Abandoned(reason)`, whether or not the try was
  /// fresh, and no failed attempt is written. A caller holding a failure
  /// settles `GaveUp(failure)` instead, so the record says why.
  Abandon(reason: String)
}

/// Expect a recommendation under `key`, in the transaction that receives
/// the trigger, and say where it stands, so the receiving transaction can
/// run the first try itself (`Open(attempt)`, numbered 1 on a new key).
/// From then on `happened` for a newer event about the subject supersedes
/// the record before it begins. Call it after the `happened` the trigger
/// itself reports, and in the transaction that admits the job that will
/// try, so the expectation and the job exist together or not at all.
///
/// `Within(span)` is counted on the store clock read after the key's lock.
/// The expectation is written with its expiry at once when `recommend_by`
/// has already passed, and answers `Ended(DeadlinePassed)`, so the
/// receiving transaction still commits. A deadline no store can hold
/// (beyond the year 9999) is refused `BadDeadline`.
///
/// Safe to repeat. Again with the same trigger and subject it writes
/// nothing unless it brings a deadline earlier: a deadline never moves
/// later, and a later one is ignored. A key that already ended answers
/// `Ended(cause)`, and one already recommended answers
/// `Recommended(first)`, writing nothing, whatever the trigger. Another
/// subject is refused `ExpectedOtherwise` in every state, and another
/// trigger while the key is open: one key is one trigger about one
/// subject.
pub fn expect(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: Key,
  expectation expectation: Expectation,
) -> Result(Standing(o), Refusal) {
  run(desk, tx, key, Doing(Expecting(expectation:)))
  |> result.map(fn(ran) { standing_in(key, ran.record) })
}

/// Where the key stands, as its record holds it.
fn standing_in(key: Key, record: Record(o)) -> Standing(o) {
  case record {
    Begun(found) -> Recommended(found)
    NotBegun(pending) -> standing_of(key, pending)
  }
}

/// The `expected` entry of an expectation, its `recommend_by` counted on
/// the store clock read after the key's lock, and refused `BadDeadline`
/// when no store can hold a deadline.
fn expected_event(
  point: Point(o, k),
  expectation: Expectation,
  now: Timestamp,
) -> Result(#(Event(o), Timestamp), Refusal) {
  let by = case expectation.recommend_by {
    Within(span) -> timestamp.add(now, span)
    At(at) -> at
  }
  let by =
    occurrence.earliest(option.values([Some(by), expectation.decide_by]))
    |> option.unwrap(by)
    |> whole_milliseconds
  use Nil <- result.try(check(
    entry.holdable(by)
      && option.map(expectation.decide_by, entry.holdable) != Some(False),
    BadDeadline,
  ))
  Ok(#(
    entry.Expected(
      point: point.name,
      trigger: expectation.trigger,
      subject: expectation.subject,
      recommend_by: by,
      decide_by: expectation.decide_by,
      tries: expectation.tries,
    ),
    by,
  ))
}

/// `expect`, on the entries `fetch` loaded and locked under `key`, at
/// `now`: what it writes, if anything.
fn expect_loaded(
  point: Point(o, k),
  key: Key,
  entries: List(Entry(o)),
  now: Timestamp,
  expectation: Expectation,
) -> Result(Change(o), Refusal) {
  use #(expected, by) <- result.try(expected_event(point, expectation, now))
  let otherwise = fn(trigger, subject) {
    Error(ExpectedOtherwise(trigger:, subject:))
  }
  case occurrence.fold(key, entries) {
    Ok(found) -> {
      use found <- result.try(mine(point, found))
      use Nil <- result.try(not_handed_over(found))
      case found.subject == expectation.subject {
        True -> Ok(Unchanged)
        False -> otherwise(found.trigger, found.subject)
      }
    }
    Error(occurrence.NoRecommendation) -> Error(not_a_record())
    Error(occurrence.NoEntries) -> pending_write(key, entries, [expected], now)
    Error(occurrence.NotYet(pending)) ->
      case
        pending.subject == expectation.subject,
        pending.ended,
        pending.trigger == expectation.trigger
      {
        False, _, _ -> otherwise(pending.trigger, pending.subject)
        True, Some(_), _ -> Ok(Unchanged)
        True, None, same_trigger ->
          case occurrence.pending_has_lapsed(pending, now), same_trigger {
            // Ended by time, whatever the trigger: the expiry is written.
            True, _ -> lapse(key, entries, now)
            False, False -> otherwise(pending.trigger, pending.subject)
            False, True ->
              case
                timestamp.compare(by, pending.recommend_by) != order.Lt
                && !earlier(expectation.decide_by, pending.decide_by)
              {
                True -> Ok(Unchanged)
                False -> {
                  // The key keeps its first tries; the entry states them.
                  use #(again, _) <- result.try(expected_event(
                    point,
                    Expectation(..expectation, tries: pending.tries),
                    now,
                  ))
                  pending_write(key, entries, [again], now)
                }
              }
          }
      }
  }
}

/// Whether `new` is a deadline earlier than `old`: any deadline is earlier
/// than none.
fn earlier(new: Option(Timestamp), old: Option(Timestamp)) -> Bool {
  case new, old {
    Some(new), Some(old) -> timestamp.compare(new, old) == order.Lt
    Some(_), None -> True
    None, _ -> False
  }
}

/// Where the key's expectation stands, and the next try when it is open,
/// numbered one more than the failed attempts on the record. It writes
/// nothing, except the expiry of a record whose `recommend_by` passed and
/// whose expiry is not written yet (its wake-up is late or was lost),
/// with its settlement notice. A key nothing expects is refused
/// `NotExpected`: its expectation may not have committed yet.
pub fn attempt(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: Key,
) -> Result(Standing(o), Refusal) {
  run(desk, tx, key, Attempting)
  |> result.map(fn(ran) { standing_in(key, ran.record) })
}

/// The rules of `attempt`, on the entries loaded under `key`.
fn attempting(
  point: Point(o, k),
  key: Key,
  entries: List(Entry(o)),
  now: Timestamp,
) -> Result(Change(o), Refusal) {
  case occurrence.fold(key, entries) {
    Ok(found) ->
      mine(point, found)
      |> result.try(not_handed_over)
      |> result.replace(Unchanged)
    Error(occurrence.NoEntries) -> Error(NotExpected)
    Error(occurrence.NoRecommendation) -> Error(not_a_record())
    Error(occurrence.NotYet(pending)) ->
      case pending.ended, occurrence.pending_has_lapsed(pending, now) {
        None, True -> lapse(key, entries, now)
        _, _ -> Ok(Unchanged)
      }
  }
}

/// Settle a try under the record's lock, against the record as it is
/// (ADR 0094). The count is the failed attempts on the record; the try is
/// fresh when its number is the count plus one, stale otherwise (an older
/// try, or a newer one from a transaction that rolled back).
///
/// | The key | `Recommend` | `Failed` | `GaveUp` | `Abandon` |
/// | --- | --- | --- | --- | --- |
/// | open | recorded, the policy runs: `Recommended` | fresh: the attempt is written, `Open(count + 2)`; stale: nothing, `Open(count + 1)` | fresh: the attempt and the ending; stale: the ending only; `Ended(GaveUp(failure))`, one notice | fresh or stale: the ending only, `Ended(Abandoned(reason))`, one notice |
/// | open, the fresh try is the last of its tries | the same | fresh: the attempt and the ending, `Ended(GaveUp(failure))`, one notice; stale: nothing, `Open(count + 1)` | the same | the same |
/// | open, `recommend_by` passed, expiry not written | the expiry, then the recommendation, which starts `Expired(DeadlinePassed)` | the expiry: `Ended(DeadlinePassed)` | the same | the same |
/// | lapsed, abandoned or given up | recorded, starts `Expired(cause)`: no policy, no second notice | nothing: `Ended(cause)` | nothing | nothing |
/// | superseded | nothing: `Ended(Superseded(event))` | nothing | nothing | nothing |
/// | recommended | nothing: `Recommended(the first)` | nothing | nothing | nothing |
///
/// The number never matters for `Recommend`: the first recommendation is
/// the only one; one that comes after a lapse, an abandon or a give-up
/// is kept inert, and one that comes after a supersession is not recorded.
/// The occurrence's trigger and subject are the expectation's. An attempt
/// of another point is refused `UnknownOccurrence`.
pub fn settle(
  desk: Desk(o, k, tx),
  tx: tx,
  attempt attempt: Attempt,
  with outcome: Outcome(o),
) -> Result(Standing(o), Refusal) {
  settled(desk, tx, attempt, outcome) |> result.map(fn(settled) { settled.0 })
}

/// `settle`, and whether this settlement wrote a live recommendation: the
/// rule table's `Recommend` row on an open key, whose occurrence did not
/// begin expired. `work` answers `Made` from it.
fn settled(
  desk: Desk(o, k, tx),
  tx: tx,
  attempt: Attempt,
  outcome: Outcome(o),
) -> Result(#(Standing(o), Bool), Refusal) {
  let key = attempt.key
  use ran <- result.map(run(desk, tx, key, Trying(attempt:, outcome:)))
  // Written here, and live unless it began expired (after a lapse, an
  // abandon or a give-up, or past its own deadline).
  let live = case ran.moved, ran.record {
    True, Begun(made) ->
      case made.status {
        occurrence.Expired(_) -> False
        _ -> True
      }
    _, _ -> False
  }
  #(standing_in(key, ran.record), live)
}

/// The checks a settlement's outcome passes before the record is read.
fn outcome_checks(outcome: Outcome(o)) -> Result(Nil, Refusal) {
  case outcome {
    Recommend(proposal) -> own_proposal(proposal)
    Failed(failure) | GaveUp(failure) -> one_content_each([failure.reads])
    Abandon(_) -> Ok(Nil)
  }
}

/// The rule table of `settle`, on the entries loaded under the key, at
/// `now`.
fn settle_loaded(
  ground: Ground(o, k),
  key: Key,
  entries: List(Entry(o)),
  now: Timestamp,
  attempt: Attempt,
  outcome: Outcome(o),
) -> Result(Change(o), Refusal) {
  let point = ground.point
  case occurrence.fold(key, entries) {
    Ok(found) ->
      mine(point, found)
      |> result.try(fn(found) {
        not_handed_over(found) |> result.replace(Unchanged)
      })
    Error(occurrence.NoEntries) -> Error(NotExpected)
    Error(occurrence.NoRecommendation) -> Error(not_a_record())
    Error(occurrence.NotYet(pending)) -> {
      let fresh = list.length(pending.attempts) + 1 == attempt.number
      let failed = fn(failure) {
        entry.AttemptFailed(
          point: point.name,
          trigger: pending.trigger,
          subject: pending.subject,
          failure:,
        )
      }
      let write = fn(events) { pending_write(key, entries, events, now) }
      case outcome, pending.ended, occurrence.pending_has_lapsed(pending, now) {
        _, Some(ending.Superseded(_)), _ -> Ok(Unchanged)
        Recommend(proposal), _, _ ->
          begin(
            ground,
            key,
            proposal,
            ExpectedKey(prior: entries, pending:),
            now,
          )
          |> result.map(grew)
        _, Some(_), _ -> Ok(Unchanged)
        _, None, True -> lapse(key, entries, now)
        Failed(failure), None, False ->
          case fresh, budget.is_last(pending.tries, attempt.number) {
            True, True ->
              write([failed(failure), entry.Expired(ending.GaveUp(failure))])
            True, False -> write([failed(failure)])
            False, _ -> Ok(Unchanged)
          }
        GaveUp(failure), None, False ->
          case fresh {
            True ->
              write([failed(failure), entry.Expired(ending.GaveUp(failure))])
            False -> write([entry.Expired(ending.GaveUp(failure))])
          }
        Abandon(reason:), None, False ->
          write([entry.Expired(ending.Abandoned(reason:))])
      }
    }
  }
}

/// One delivery of an expected key (ADR 0101): take the key's try in one
/// transaction (`attempt`), run `try` outside any transaction, and settle
/// what it answered in another (`settle`), and answer what this delivery
/// did (ADR 0102). `in` runs a body in a transaction of the store's; the
/// two bodies never share one, so the model call holds no lock.
///
/// - `Made(attempt:, occurrence:)`: this delivery's settlement wrote the
///   key's recommendation, and the occurrence it began is live. The
///   record writes one recommendation per key, so at most one delivery of
///   a key answers `Made`: an application emits its "recommended" event
///   from it.
/// - `Tried(attempt:, outcome:, standing:)`: this delivery ran its try and
///   settled `outcome`; the record may not keep it. A failure, a give-up
///   or an abandon; a recommendation that began expired (the key lapsed,
///   was abandoned or given up while the try ran); or any outcome of a try
///   that found the key already recommended or ended when it settled
///   (another delivery holding the same number, a newer event). `standing`
///   is where the key stands after it: `Open(next)` after a failed try
///   with tries left.
/// - `Untried(standing:)`: the key was not open (recommended, ended,
///   superseded), and `try` did not run.
/// - A key nothing expects is refused `NotExpected`, and a delivery should
///   retry while the expectation may not have committed.
///
/// `Open(next)` is an answer, not a failure: the try failed and another
/// may follow, so a job queue delivers it again after a backoff, without
/// counting it against the job's own attempts: the expectation's tries
/// end the key, `GaveUp` with the last failure. When the queue gives up on
/// the job for another reason, `abandon` the key with that reason, so it
/// ends with one notice.
///
/// `work` is for a try that runs outside any transaction, such as a model
/// call. A step whose output must be kept in the transaction that settles
/// it (`decisions_fabric.outcome`, which keeps a run's reads as evidence)
/// takes the try and settles it there itself, with `expect` or `attempt`
/// and `settle`.
pub fn work(
  desk: Desk(o, k, tx),
  in run: fn(fn(tx) -> Result(Worked(o), Refusal)) -> Result(Worked(o), Refusal),
  key key: Key,
  try try: fn(Attempt) -> Outcome(o),
) -> Result(Worked(o), Refusal) {
  // The first body only carries the key's standing out of its
  // transaction; an open key's try is in it.
  use taken <- result.try(
    run(fn(tx) { attempt(desk, tx, key:) |> result.map(Untried) }),
  )
  case taken {
    Untried(Open(taken)) -> {
      let outcome = try(taken)
      run(fn(tx) {
        use #(standing, live) <- result.map(settled(desk, tx, taken, outcome))
        case standing, live {
          Recommended(made), True -> Made(attempt: taken, occurrence: made)
          _, _ -> Tried(attempt: taken, outcome:, standing:)
        }
      })
    }
    other -> Ok(other)
  }
}

/// What one delivery through `work` came to (ADR 0102). A variant that ran
/// a try carries its `Attempt`, so a caller knows which try it was
/// (`attempt_number`); `worked_standing` gives where the key stands after
/// any of them.
pub type Worked(output) {
  /// This delivery's settlement wrote the key's recommendation, and
  /// `occurrence` began live. At most one delivery of a key answers it.
  Made(attempt: Attempt, occurrence: Occurrence(output))
  /// This delivery ran its try and settled `outcome`; the record may not
  /// keep it. The key stands at `standing`. Two deliveries holding one try
  /// number at once can both answer `Tried` (ADR 0094).
  Tried(attempt: Attempt, outcome: Outcome(output), standing: Standing(output))
  /// The key was not open, recommended or ended: no try ran, and this is
  /// where the key stands.
  Untried(standing: Standing(output))
}

/// Where the key stands after a delivery: the occurrence `Made` began, or
/// the standing `Tried` and `Untried` carry.
pub fn worked_standing(worked: Worked(o)) -> Standing(o) {
  case worked {
    Made(occurrence:, ..) -> Recommended(occurrence)
    Tried(standing:, ..) | Untried(standing:) -> standing
  }
}

/// End the open expectation under `key` with `reason` (ADR 0101): its try
/// is taken (`attempt`) and settled `Abandon(reason)`, in the caller's
/// transaction, so the key ends `Abandoned(reason)` with one notice. A key
/// that is not open answers its standing and writes nothing; a key nothing
/// expects is refused `NotExpected`. A runtime calls it when it gives up on
/// a key's job, so the expectation does not lapse without a trace.
pub fn abandon(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: Key,
  reason reason: String,
) -> Result(Standing(o), Refusal) {
  case attempt(desk, tx, key:) {
    Ok(Open(taken)) -> settle(desk, tx, attempt: taken, with: Abandon(reason))
    other -> other
  }
}

/// Why `admit` admitted nothing: the desk refused, or `enqueue` failed
/// with the runtime's own error, kept as its type. Either way the
/// transaction is to roll back.
pub type AdmitError(e) {
  AdmitRefused(refusal: Refusal)
  EnqueueFailed(error: e)
}

/// Admit a trigger under `key`, in the transaction that learnt of it
/// (ADR 0101): `expect` the key, and run `enqueue`, in the same
/// transaction, only when the key was not expected before and is open
/// now, so a job queue holds at most one job per key and every job has an
/// expectation. Answers where the key stands. A refusal of `expect`
/// (`AdmitRefused`) or an error of `enqueue` (`EnqueueFailed`) fails the
/// transaction, and nothing is admitted.
///
/// Safe to repeat: a key already expected, recommended or ended runs no
/// `enqueue`, and `expect` still applies an earlier deadline.
pub fn admit(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: Key,
  expectation expectation: Expectation,
  enqueue enqueue: fn() -> Result(Nil, e),
) -> Result(Standing(o), AdmitError(e)) {
  // `attempt` locks the key, whether it exists or not, and refuses a key
  // nothing expects without writing.
  use new <- result.try(case attempt(desk, tx, key:) {
    Error(NotExpected) -> Ok(True)
    Error(refusal) -> Error(AdmitRefused(refusal))
    Ok(_) -> Ok(False)
  })
  use standing <- result.try(
    expect(desk, tx, key:, expectation:) |> result.map_error(AdmitRefused),
  )
  case new, standing {
    True, Open(_) ->
      enqueue()
      |> result.replace(standing)
      |> result.map_error(EnqueueFailed)
    _, _ -> Ok(standing)
  }
}

/// A delegate occurrence's key belongs to its hand-over: only `take`
/// recommends it, and no expectation is the application's to keep there.
fn not_handed_over(found: Occurrence(o)) -> Result(Nil, Refusal) {
  case found.parent {
    Some(vocabulary.ParentBundle(id:)) -> Error(ReservedParent(bundle: id))
    Some(vocabulary.ParentRun(_))
    | Some(vocabulary.ParentOccurrence(_))
    | None -> Ok(Nil)
  }
}

/// The expiry of a record whose `recommend_by` passed.
fn lapse(
  key: Key,
  entries: List(Entry(o)),
  now: Timestamp,
) -> Result(Change(o), Refusal) {
  pending_write(key, entries, [entry.Expired(ending.DeadlinePassed)], now)
}

fn standing_of(key: Key, pending: occurrence.Pending) -> Standing(o) {
  case pending.ended {
    Some(cause) -> Ended(cause)
    None ->
      Open(Attempt(
        point: pending.point,
        key:,
        number: list.length(pending.attempts) + 1,
        recommend_by: pending.recommend_by,
      ))
  }
}

/// `Ok(Nil)` when the reads, taken together, give each read one content;
/// otherwise the first read they give two, as the refusal. A run's reads
/// always pass; only reads a caller built apart, each valid alone, can
/// give one read two contents together.
fn one_content_each(all: List(vocabulary.Reads)) -> Result(Nil, Refusal) {
  list.flat_map(all, vocabulary.received)
  |> vocabulary.reads
  |> result.replace(Nil)
  |> result.map_error(ContradictoryReads)
}

/// What a key holds when its occurrence begins: nothing, so its
/// expectation (`expected`, with the decision deadline it gives) is
/// written with the recommendation; or an expectation already, with the
/// entries stored under it.
type Start(o) {
  NewKey(expected: Event(o), decide_by: Option(Timestamp))
  ExpectedKey(prior: List(Entry(o)), pending: occurrence.Pending)
}

/// Begin an occurrence under `id` with the proposal, from what the key
/// holds (`start`): on a `NewKey` the expectation is written with the
/// recommendation, in one append, and never makes it late; on an
/// `ExpectedKey` the recommendation follows the entries stored under the
/// record not begun.
/// The recommendation carries the effective deadline. When the
/// occurrence's own deadline (the record's or the proposal's) has passed,
/// the occurrence is recorded expired and no policy runs; a record not
/// begun that lapsed and was not yet expired is expired first, so a late
/// recommendation always follows the expiry.
fn begin(
  ground: Ground(o, k),
  id: Key,
  proposal: Proposal(o),
  start: Start(o),
  now: Timestamp,
) -> Result(Draft(o), Refusal) {
  let point = ground.point
  let #(prior, leading, pending, decide_by) = case start {
    NewKey(expected:, decide_by:) -> #(
      [],
      [entry.Entry(seq: 1, at: now, event: expected)],
      None,
      decide_by,
    )
    ExpectedKey(prior:, pending:) -> #(
      prior,
      [],
      Some(pending),
      pending.decide_by,
    )
  }
  let faults =
    fact_faults(point, proposal.recommendation.signals, from: fn(source) {
      case source {
        FromSignal(..) -> True
        FromOutput(..) | FromAnswer(..) -> False
      }
    })
  use Nil <- result.try(check(faults == [], InvalidFacts(faults)))
  // The deadline the occurrence was given itself, on its expectation or
  // its proposal; the point's validity bounds it further.
  let own =
    occurrence.earliest(option.values([decide_by, proposal.valid_until]))
  let deadline =
    occurrence.earliest(
      option.values([
        option.map(point.validity, timestamp.add(now, _)),
        own,
      ]),
    )
  // Only the occurrence's own deadline can have passed before it is
  // recommended; a point's validity, counted from now, is applied by the
  // policy and the wake-ups as it always was.
  let own_passed = case own {
    Some(at) -> timestamp.compare(now, at) != order.Lt
    None -> False
  }
  let lapsed_first = case pending {
    Some(pending) -> occurrence.pending_has_lapsed(pending, now)
    None -> False
  }
  let expiry = case lapsed_first {
    True -> [
      entry.Entry(
        seq: list.length(prior) + list.length(leading) + 1,
        at: now,
        event: entry.Expired(ending.DeadlinePassed),
      ),
    ]
    False -> []
  }
  let prior_written = list.append(prior, leading) |> list.append(expiry)
  let first =
    entry.Entry(
      seq: list.length(prior_written) + 1,
      at: now,
      event: entry.Recommended(
        point: point.name,
        parent: proposal.parent,
        requester: case proposal.requester, proposal.recommendation.by {
          Some(requester), _ -> Some(requester)
          None, Person(subject:) -> Some(subject)
          None, _ -> None
        },
        context: proposal.context,
        recommendation: proposal.recommendation,
        valid_until: deadline,
      ),
    )
  case occurrence.fold(id, list.append(prior_written, [first])) {
    Ok(recommended) -> {
      let draft = Draft(occurrence: recommended, now:, owed: [])
      case recommended.status, own_passed {
        // Expired before it began: kept on the record, and no policy runs.
        occurrence.Expired(_), _ -> Ok(draft)
        // Its own deadline has passed already: expired at once, no policy.
        _, True -> Ok(add(draft, entry.Expired(ending.DeadlinePassed)))
        _, False -> run_policy(ground, draft)
      }
    }
    Error(_) -> Error(not_a_record())
  }
}

// -- Cards --------------------------------------------------------------------------

/// The only way to a verdict: an occurrence as it was shown to one
/// validator. Only `open` and `resume` construct one. Its output type ties
/// it to points of that output type at compile time; two points with one
/// output type are told apart at run time, where a desk refuses another
/// point's occurrence with `UnknownOccurrence`.
pub opaque type Card(output) {
  Card(
    occurrence: Occurrence(output),
    validator: Validator,
    seen: Int,
    allowed: Verdicts,
    surface: Option(Surface),
  )
}

/// What a card is known by outside this process: the occurrence and the
/// entry that showed it. A page or another system keeps this and nothing
/// else, and gets the card back with `resume`.
pub type Ticket {
  Ticket(occurrence: Key, seen: Int)
}

/// Show an occurrence to a validator, and record the showing. Only an
/// occurrence a verdict can be given on opens: one waiting for verdicts,
/// to a holder of a set it waits for (`NotEligible` otherwise), or one
/// released and sampled, for its review. Any other is refused with what
/// a card would run into: `AlreadyDecided(by)` when someone's verdict
/// settled it, `NotSampled` when the policy released it unsampled, and
/// `NotAwaiting` otherwise (waiting for a consulted point, expired,
/// withdrawn, refused, or its validity has passed). A queue page read
/// before the lock learns it here.
///
/// The showing records every input (a context reference or one of the
/// model's reads) whose `latest` revision differs from the one the model
/// had. Drift says only that the content differs now: it cannot tell a
/// change in the world from one the release itself caused (a read of
/// "does the patient exist" differs once the release created them).
pub fn open(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
  by validator: Validator,
  latest latest: fn(Ref) -> String,
) -> Result(Card(o), Refusal) {
  use ran <- result.try(run(
    desk,
    tx,
    id,
    Doing(Opening(by: validator, latest:)),
  ))
  use shown <- result.map(begun(ran))
  // The showing is the validator's last: the one recorded now, or the
  // same showing `open` gave again.
  let seen =
    list.fold(shown.entries, 0, fn(seen, entry) {
      case entry.event {
        entry.Opened(by:, ..) if by == validator.subject -> entry.seq
        _ -> seen
      }
    })
  Card(
    occurrence: shown,
    validator:,
    seen:,
    allowed: desk.point.verdicts,
    surface: None,
  )
}

/// The rules of `open`, on the loaded record.
fn opening(
  point: Point(o, k),
  draft: Draft(o),
  validator: Validator,
  latest: fn(Ref) -> String,
) -> Result(Change(o), Refusal) {
  let current = draft.occurrence
  use Nil <- result.try(live(draft))
  use Nil <- result.try(may_look(point, current, validator))
  use Nil <- result.try(check(is_showing(current), nothing_to_do(current)))
  case showing(current, by: validator, latest:) {
    // The same showing, so the record does not grow with every view.
    Some(_) -> Ok(Unchanged)
    None -> {
      let drift = drifted(current, latest)
      Ok(grew(add(draft, entry.Opened(by: validator.subject, drifted: drift))))
    }
  }
}

/// The card's ticket.
pub fn ticket(card: Card(o)) -> Ticket {
  Ticket(occurrence: card.occurrence.id, seen: card.seen)
}

/// The validator's showing that `open` returns again instead of recording
/// a new one, or `None` when `open` would record a new showing.
///
/// The rule: the validator's latest showing is the same showing while
/// nothing but showings (to anyone) was recorded after it, and every
/// input (a context reference or one of the model's reads) drifted to the
/// same `latest` revision it drifted to then. Any other entry after it, or
/// a change in drift, makes the next `open` a new showing. `open` applies
/// this function, so the answer is the one it gives.
///
/// It reads only the occurrence it is given, so an occurrence read without
/// a lock can be out of date. A ticket from it is checked under the lock
/// by `resume` (`NeverShown`, `OutputChanged`, `NotAwaiting`). It says
/// nothing about whether `open` would admit the validator.
///
/// A verdict is not a showing. Once a validator decides a card, the
/// verdict follows their showing, so `showing` returns `None` for them,
/// and `open` then refuses the card: `AlreadyDecided(by:)` when their
/// verdict settled the occurrence, `NotEligible` while they approve the
/// output that stands and it awaits other approvers. After another
/// validator corrects the output, they decide again on the new output,
/// and `open` records a new showing for them. `None` alone does not mean
/// that `open` would succeed or fail.
pub fn showing(
  occurrence current: Occurrence(o),
  by validator: Validator,
  latest latest: fn(Ref) -> String,
) -> Option(Ticket) {
  let drift = drifted(current, latest)
  let shown =
    list.filter_map(current.entries, fn(entry) {
      case entry.event {
        entry.Opened(by:, drifted:) if by == validator.subject ->
          Ok(#(entry.seq, drifted))
        _ -> Error(Nil)
      }
    })
    |> list.last
  case shown {
    Ok(#(seen, recorded)) if recorded == drift ->
      case
        list.all(current.entries, fn(entry) {
          case entry.event {
            entry.Opened(..) -> True
            _ -> entry.seq <= seen
          }
        })
      {
        True -> Some(Ticket(occurrence: current.id, seen:))
        False -> None
      }
    _ -> None
  }
}

/// The card again, in a later request, from its ticket. It is the same
/// showing, so nothing is recorded. A ticket that names no showing of
/// this occurrence to this validator is refused with `NeverShown`; one
/// shown before the output was corrected by someone else, with
/// `OutputChanged`; one whose occurrence's validity has passed, with
/// `NotAwaiting`; and, while the occurrence awaits, a holder the
/// eligibility does not admit, with `NotEligible`, unless their verdict on
/// this showing still counts toward the output that stands, so they can
/// send it again.
pub fn resume(
  desk: Desk(o, k, tx),
  tx: tx,
  ticket: Ticket,
  by validator: Validator,
) -> Result(Card(o), Refusal) {
  use draft <- result.try(load(desk, tx, ticket.occurrence))
  let current = draft.occurrence
  use Nil <- result.try(check(
    was_shown(current, validator, ticket.seen),
    NeverShown,
  ))
  use Nil <- result.try(live(draft))
  use Nil <- result.try(check(
    !is_stale(current, validator, ticket.seen),
    OutputChanged,
  ))
  // Admitted as `give` would admit them. A holder whose verdict on this
  // showing still counts (they approve, or corrected to, the output that
  // stands) may resume it whatever the eligibility now asks, so that the
  // same verdict sent again on it stands: a correction on a bundle point
  // may wait for a set its author does not hold.
  let decided_here =
    list.any(current.entries, fn(entry) {
      case entry.event {
        entry.Decided(by:, seen:, ..) ->
          by == validator.subject && seen == ticket.seen
        _ -> False
      }
    })
    && list.contains(occurrence.standing(current).1, validator.subject)
  use Nil <- result.try(case current.status, decided_here {
    occurrence.Awaiting(eligible:), False ->
      check(
        occurrence.admits(current, eligible, validator.subject, validator.holds),
        NotEligible,
      )
    _, _ -> Ok(Nil)
  })
  Ok(Card(
    occurrence: current,
    validator:,
    seen: ticket.seen,
    allowed: desk.point.verdicts,
    surface: None,
  ))
}

/// The occurrence as the card shows it, with every entry recorded up to
/// the card's last action.
pub fn shown(card: Card(o)) -> Occurrence(o) {
  card.occurrence
}

/// Who holds the card.
pub fn holder(card: Card(o)) -> Validator {
  card.validator
}

/// The verdicts the card's point allows.
pub fn allowed(card: Card(o)) -> Verdicts {
  card.allowed
}

/// The card, saying what the act given on it comes through, such as `"desk"`
/// or `"mcp:claude-desktop"`. Every entry that records a person's judgment
/// given on the card keeps it: `decided`, `reviewed`, `handed_over`, and
/// `verdict_refused` however the verdict was refused (ADR 0081). The library
/// never reads it: what a surface means, and how it is spelled, is the
/// application's. A card from `open` or `resume` has none, and an act given
/// on it is recorded without one.
///
/// It never fails, because a surface decides nothing and must not cost a
/// person their verdict. An empty text names no surface, so the card is
/// left with none, and a text longer than `vocabulary.max_surface_bytes`
/// is cut to that length (`vocabulary.surface`). Said again, it replaces
/// what the card said before.
///
/// ```gleam
/// use card <- result.try(decisions.resume(desk, tx, ticket, by: validator))
/// card
/// |> decisions.through("mcp:" <> client)
/// |> decisions.decide(desk, tx, _, Approve)
/// ```
pub fn through(card: Card(o), surface: String) -> Card(o) {
  Card(..card, surface: vocabulary.surface(name: surface))
}

/// What the verdict given on the card comes through, when `through` said
/// (`vocabulary.surface_name` gives its text).
pub fn surface(card: Card(o)) -> Option(Surface) {
  card.surface
}

/// The validator opened more than the card showed. `result` is the
/// reference to the evidence of what that read returned, named as the
/// library names a read (`model.reference`; `model.capture` stores it).
pub fn expand(
  desk: Desk(o, k, tx),
  tx: tx,
  card: Card(o),
  read read: String,
  result captured: Ref,
) -> Result(Card(o), Refusal) {
  act(
    desk,
    tx,
    card,
    Expanding(ticket: ticket(card), by: card.validator, read:, result: captured),
  )
}

/// The validator enters what they know from outside the card.
pub fn note(
  desk: Desk(o, k, tx),
  tx: tx,
  card: Card(o),
  note: String,
) -> Result(Card(o), Refusal) {
  act(desk, tx, card, Noting(ticket: ticket(card), by: card.validator, note:))
}

/// An input given on a card, which comes back with the record it left.
fn act(
  desk: Desk(o, k, tx),
  tx: tx,
  card: Card(o),
  input: Input(o),
) -> Result(Card(o), Refusal) {
  run(desk, tx, card.occurrence.id, Doing(input))
  |> result.try(begun)
  |> result.map(fn(occurrence) { Card(..card, occurrence:) })
}

/// The rules of `expand` and `note`: an act on a card that changes nothing
/// but the record, while the occurrence is shown.
fn acting(draft: Draft(o), event: Event(o)) -> Result(Draft(o), Refusal) {
  use Nil <- result.try(check(is_showing(draft.occurrence), NotAwaiting))
  use Nil <- result.try(live(draft))
  Ok(add(draft, event))
}

/// Why a card for this occurrence would be of no use: someone's verdict
/// settled it, it waits for something other than verdicts, or it was
/// released without being sampled for review.
fn nothing_to_do(current: Occurrence(o)) -> Refusal {
  case settled_by_verdict(current), current.status {
    Ok(by), _ -> AlreadyDecided(by:)
    Error(Nil), occurrence.Released(..) -> NotSampled
    Error(Nil), _ -> NotAwaiting
  }
}

/// Who settled the occurrence with a verdict: the validator whose verdict
/// accepted it (it is accepted, held or released by them) or rejected it.
/// `Error(Nil)` when no verdict settled it, for one when it expired after a
/// partial approval.
fn settled_by_verdict(current: Occurrence(o)) -> Result(String, Nil) {
  case current.status {
    occurrence.Accepted(by: occurrence.ByValidator(subject:), ..)
    | occurrence.Held(by: occurrence.ByValidator(subject:), ..)
    | occurrence.Released(by: occurrence.ByValidator(subject:), ..) ->
      Ok(subject)
    occurrence.Rejected(by: occurrence.ByValidator(subject:), ..) -> Ok(subject)
    _ -> Error(Nil)
  }
}

/// Waiting for a verdict, or released and waiting for its sampled review.
fn is_showing(current: Occurrence(o)) -> Bool {
  case current.status {
    occurrence.Awaiting(_) -> True
    occurrence.Released(..) -> current.sampled
    _ -> False
  }
}

fn drifted(current: Occurrence(o), latest: fn(Ref) -> String) -> List(Ref) {
  list.append(
    current.context.refs,
    vocabulary.received(current.recommendation.reads),
  )
  // Each reference drifts once.
  |> list.unique
  |> list.filter_map(fn(ref) {
    case latest(ref) {
      revision if revision == ref.revision -> Error(Nil)
      revision -> Ok(Ref(..ref, revision:))
    }
  })
}

/// Whether `validator` may review a sampled release: not whoever decided
/// it, asked for it, recommended it as their own act or reviewed it, and,
/// when the point names reviewers, a holder of that set.
fn may_review(
  point: Point(o, k),
  current: Occurrence(o),
  validator: Validator,
) -> Bool {
  let who = validator.subject
  let excluded =
    current.requester == Some(who)
    || current.recommendation.by == Person(who)
    || list.any(occurrence.verdicts(current), fn(given) { given.by == who })
    || list.any(occurrence.reviews(current), fn(given) { given.by == who })
    || case point.reviewers {
      Some(set) -> !list.contains(validator.holds, set)
      None -> False
    }
  !excluded
}

/// A waiting occurrence is shown only to holders of a set it waits for,
/// and one waiting for its review only to the point's reviewers.
fn may_look(
  point: Point(o, k),
  current: Occurrence(o),
  validator: Validator,
) -> Result(Nil, Refusal) {
  case current.status, point.reviewers {
    // The same rule `give` applies: admitted, and not already an
    // approver of the output that stands.
    occurrence.Awaiting(eligible:), _ ->
      check(is_eligible(eligible, validator, current), NotEligible)
    // The same rule `review` applies to a sampled release.
    occurrence.Released(..), _ if current.sampled ->
      check(may_review(point, current, validator), NotEligible)
    _, _ -> Ok(Nil)
  }
}

/// Refused with `NotAwaiting` once the validity of an undecided
/// occurrence has passed, whether or not its wake-up was delivered.
fn live(draft: Draft(o)) -> Result(Nil, Refusal) {
  check(!occurrence.has_lapsed(draft.occurrence, draft.now), NotAwaiting)
}

/// A showing of the occurrence to this validator is recorded at `seen`.
fn was_shown(current: Occurrence(o), validator: Validator, seen: Int) -> Bool {
  list.any(current.entries, fn(entry) {
    case entry.seq == seen, entry.event {
      True, entry.Opened(by:, ..) -> by == validator.subject
      _, _ -> False
    }
  })
}

/// Whether the list or its judgments changed since the card's showing, by
/// someone else's act: a correction, a hand-over, a delegate's return or a
/// review's correction, after which the next reviewer judges the output it
/// left (`occurrence.reviewed`) on a fresh card. The validator's own act on
/// that same showing does not make it stale, so their retry is recognised.
fn is_stale(current: Occurrence(o), validator: Validator, seen: Int) -> Bool {
  list.any(current.entries, fn(entry) {
    entry.seq > seen
    && case entry.event {
      entry.Decided(by:, verdict: Correct(..), seen: given_on, ..)
      | entry.HandedOver(by:, seen: given_on, ..) ->
        by != validator.subject || given_on != seen
      entry.Reviewed(by:, verdict: Correct(..), ..) -> by != validator.subject
      entry.Returned(..) -> True
      _ -> False
    }
  })
}

// -- Verdicts -------------------------------------------------------------------------

/// A judgment of the bundle a card showed, naming nothing yet, to build
/// with `bundle.keep`, `change`, `remove`, `add`, `move` and `hand_over`
/// (or `bundle.whole`) and give as `with_judgment` (ADR 0078). It answers
/// this card's showing: given with another card it is refused
/// `OutputChanged`. Keeping an item the item policy pre-denied puts it back
/// where it was recommended.
pub fn judging(card: Card(Bundle(o))) -> bundle.Judgment(o) {
  bundle.judging(occurrence: card.occurrence.id, seen: card.seen)
}

/// The judgment applied to the bundle its card showed, with what the
/// record says of that showing: the list shown, the items the item policy
/// pre-denied, each with the recommended items before it, and the items
/// out with a delegate point. The judgment supplies none of them.
fn applied(
  point: Point(Bundle(o), Bundled),
  card: Card(Bundle(o)),
  judgment: bundle.Judgment(o),
) -> bundle.Applied(o) {
  let at_showing = at_showing(card.occurrence, card.seen)
  let denied =
    list.filter_map(occurrence.item_states(at_showing), fn(pair) {
      case pair.1 {
        occurrence.PreJudged(item_policy.PreDeny(_)) -> Ok(pair.0)
        _ -> Error(Nil)
      }
    })
  let recommended = bundle.items(card.occurrence.recommendation.output)
  let names = bundle.names(recommended)
  let set_aside =
    list.index_fold(recommended, [], fn(set_aside, one, index) {
      case list.contains(denied, vocabulary.item_name(one.0)) {
        True -> [#(one, list.take(names, index)), ..set_aside]
        False -> set_aside
      }
    })
    |> list.reverse
  bundle.apply(
    judgment,
    to: shown_at(card),
    set_aside:,
    out: list.map(occurrence.outstanding(at_showing), fn(pair) { pair.0 }),
    delegates: delegates(point),
  )
}

/// What submitting a judgment would do, without writing anything (ADR
/// 0078): it runs every check that giving it runs, in the caller's
/// transaction, and asks the policy as `give` would. A refusal is
/// what `give` would refuse, such as `ItemUnjudged` naming an item
/// still to judge, or `PolicyDenies`.
pub fn preview(
  desk: Desk(Bundle(o), Bundled, tx),
  tx: tx,
  card: Card(Bundle(o)),
  judgment: bundle.Judgment(o),
) -> Result(Preview(Bundle(o)), Refusal) {
  use ruling <- result.try(ruling(desk.point, card, judgment))
  use draft <- result.try(load(desk, tx, card.occurrence.id))
  use given <- result.try(judge(ground(desk, tx), draft, card, ruling))
  Ok(case given {
    Stands(occurrence) -> AlreadyGiven(occurrence.status)
    Judged(draft:, ..) ->
      case draft.occurrence.status {
        occurrence.Accepted(final:, ..) -> WouldRelease(final:)
        occurrence.Awaiting(eligible:) -> WouldWait(for: eligible)
        occurrence.WaitingForReturns -> WouldWaitForReturns
        status -> AlreadyGiven(status)
      }
  })
}

/// What `preview` says submitting a judgment would do.
pub type Preview(output) {
  /// The list would be accepted and released (or held), as `final`.
  WouldRelease(final: output)
  /// The list would wait for whoever `for` admits.
  WouldWait(for: Eligible)
  /// The list would wait for the items out with their delegate points.
  WouldWaitForReturns
  /// The same judgment was given already, and the occurrence stands so.
  AlreadyGiven(status: occurrence.Status(output))
}

/// The act a judgment gives on the card's list: a hand-over when it hands
/// an item to a delegate point, otherwise a verdict; or a refusal its
/// mistakes earn before anything is loaded.
fn ruling(
  point: Point(Bundle(o), Bundled),
  card: Card(Bundle(o)),
  judgment: bundle.Judgment(o),
) -> Result(Ruling(Bundle(o)), Refusal) {
  let shown = shown_at(card)
  // A judgment answers one showing: started from another card, it is not
  // a judgment of the list this card showed.
  use Nil <- result.try(check(
    bundle.showing(judgment) == #(card.occurrence.id, card.seen),
    OutputChanged,
  ))
  let judgment = applied(point, card, judgment)
  use Nil <- result.try(case bundle.faults(judgment) {
    // Only its delegate judges an item that is out.
    [bundle.ItemIsOut(item:), ..] -> Error(ItemHandedOver(item))
    [fault, ..] -> Error(BadJudgment(fault))
    [] -> Ok(Nil)
  })
  use final <- result.try(
    bundle.outcome(judgment) |> result.replace_error(NothingLeft),
  )
  let to =
    list.map(bundle.handed_over(judgment), fn(pair) {
      #(vocabulary.item_name(pair.0), pair.1)
    })
  // An item they kept with another command than the card showed is
  // changed: on a pre-approved item that overrides the pre-judgment.
  let judged =
    list.map(bundle.judged_items(judgment), fn(pair) {
      let #(name, kept) = pair
      entry.JudgedItem(
        item: name,
        how: case kept, bundle.named(bundle.items(shown), name) {
          False, _ -> entry.Removed
          True, Ok(was) ->
            case bundle.named(bundle.items(final), name) == Ok(was) {
              True -> entry.Kept
              False -> entry.Changed
            }
          True, Error(Nil) -> entry.Kept
        },
      )
    })
  let reasons = bundle.reasons(judgment)
  let reasons_checked =
    bundle_reasons(shown, final, reasons, card.validator, required: True)
  let checks = fn(current: Occurrence(Bundle(o))) {
    use given <- result.try(reasons_checked(current))
    let judged_names = list.map(judged, fn(one) { one.item })
    let handed_names = list.map(to, fn(pair) { pair.0 })
    let states = occurrence.item_states(current)
    // Only its delegate judges an item that is out.
    use Nil <- result.try(
      case
        list.find(list.append(judged_names, handed_names), fn(name) {
          case list.key_find(states, name) {
            Ok(occurrence.Out(_)) -> True
            _ -> False
          }
        })
      {
        Ok(name) -> Error(ItemHandedOver(name))
        Error(Nil) -> Ok(Nil)
      },
    )
    use Nil <- result.try(
      case
        list.find(states, fn(pair) {
          case pair.1 {
            occurrence.PreJudged(item_policy.NeedsOperator)
            | occurrence.ReturnedUnjudged(..) -> True
            _ -> False
          }
          && !list.contains(judged_names, pair.0)
          && !list.contains(handed_names, pair.0)
        })
      {
        Ok(#(name, _)) -> Error(ItemUnjudged(name))
        Error(Nil) -> Ok(Nil)
      },
    )
    // Keeping what the item policy pre-denied overrides it, with a reason.
    let overridden =
      list.find(judged, fn(one) {
        entry.is_kept(one.how)
        && case list.key_find(states, one.item) {
          Ok(occurrence.PreJudged(item_policy.PreDeny(_))) -> True
          _ -> False
        }
        && result.is_error(bundle.named(given, one.item))
      })
    case overridden {
      Ok(one) -> Error(ReasonMissing(one.item))
      Error(Nil) -> Ok(given)
    }
  }
  Ok(case to {
    [] -> Rules(verdict: bundle_verdict(shown, final), reasons: checks, judged:)
    [first, ..rest] ->
      HandsOver(
        list: case final == shown {
          True -> AsShown
          False -> Changed(output: final)
        },
        reasons: checks,
        judged:,
        first:,
        rest:,
      )
  })
}

/// A verdict on a card, not yet given. `give` gives it.
pub opaque type Answer(output, kind) {
  Answer(
    card: Card(output),
    ruling: fn(Point(output, kind)) -> Result(Ruling(output), Refusal),
  )
}

/// This verdict on this card.
///
/// The card must be a recorded showing to its holder (`NeverShown`), shown
/// after the last correction by anyone else (`OutputChanged`), and the
/// validity must not have passed (`NotAwaiting`), whether or not the
/// wake-up that expires it was delivered. Under `Several`, a validator
/// gives one verdict per output that stands: after approving, they may not
/// reject or correct the same output (`NotEligible`); after someone else
/// corrects it, they decide again on the new output.
///
/// The entry keeps the card's surface (`through`).
///
/// It is for an ordinary point. A bundle is judged with `with_judgment` and
/// `with_rejection`, which keep a reason per changed item.
pub fn with_verdict(card: Card(o), verdict: Verdict(o)) -> Answer(o, Ordinary) {
  Answer(card:, ruling: fn(_) { Ok(plain(verdict)) })
}

/// One operator's judgment of a bundle, in one atomic act (ADR 0078):
/// the judgment built from the card with `judging`, approving the list it
/// leaves. It is `Approve` when that list equals the list the card showed,
/// and otherwise `Correct(output: list, reason: Reason(revised, None))`,
/// given with all the checks and refusals; the item
/// reasons and the items judged are kept on the `decided` entry. On a
/// bundle the item policy pre-judged, and after any correction, the policy
/// is asked again on the list as it stands.
///
/// Refused, writing nothing: a judgment with a mistake (`BadJudgment`), or
/// one started from another card (`OutputChanged`); one that removes
/// every item (`NothingLeft`); one that leaves out an item the item policy
/// left to a person (`ItemUnjudged`); a corrected, removed or added item,
/// or a pre-judgment overridden (a pre-denied item kept), without a reason
/// (`ReasonMissing`); a reason for an item in neither list
/// (`UnknownItem`), two for one item (`ReasonGivenTwice`), or an item
/// reason with no category (`ReasonRequired`) or on missing context
/// without a note (`NoteRequired`). A list the policy denies
/// (`PolicyDenies`) is refused on the record.
///
/// This and `with_rejection` are the only answers to a bundle's card, so no
/// correction of a bundle is recorded without its item reasons or without
/// asking the policy again.
pub fn with_judgment(
  card: Card(Bundle(o)),
  judgment: bundle.Judgment(o),
) -> Answer(Bundle(o), Bundled) {
  Answer(card:, ruling: ruling(_, card, judgment))
}

/// The rejection outright of a bundle, with a reason per item when the
/// operator gives some: `Reject(reason)`, the item reasons kept on the
/// `decided` entry. Each reason must name an item of the list the card
/// showed, once, under the category and note rules of `with_judgment`. No
/// item reason is required.
pub fn with_rejection(
  card: Card(Bundle(o)),
  reason reason: Reason,
  reasons reasons: List(#(Item, Reason)),
) -> Answer(Bundle(o), Bundled) {
  Answer(card:, ruling: fn(_) { Ok(rejecting(card, reason, reasons)) })
}

/// What became of an answer, inside its transaction: taken, or refused by
/// the policy or the tool. A runner (`in:`) passes it on as it is, and
/// commits either; `turned_down` tells it which.
pub opaque type Answered(output) {
  /// The record took it: a release, a rejection, a first approval, a hold.
  Taken(occurrence: Occurrence(output))
  /// What `act` wrote is undone and the refusal is on the record.
  TurnedDown(refusal: Refusal)
}

/// The refusal that is now on the record, for work of the host's that
/// commits with it. `None` when the record took the answer.
pub fn turned_down(answered: Answered(o)) -> Option(Refusal) {
  case answered {
    Taken(..) -> None
    TurnedDown(refusal:) -> Some(refusal)
  }
}

/// Why `act` was undone.
type Undone(o, e) {
  /// The verdict was given before and stands.
  Repeated(Occurrence(o))
  /// A refusal to put on the record, of this verdict on this card, by this
  /// policy version when the policy denied it.
  ToRecord(
    refusal: Refusal,
    reason: String,
    card: Card(o),
    verdict: Verdict(o),
    denied_by: Option(Int),
  )
  NothingStays(e)
}

/// Give a verdict. `act` opens or resumes the card, writes what the host
/// writes for the verdict, and returns the answer (`with_verdict`,
/// `with_judgment` or `with_rejection`); `in` runs it in a transaction, and
/// `lift` puts a refusal in the host's own error type:
///
/// ```gleam
/// decisions.give(desk, in: transaction(db, _), lift: fn(e) { e }, act: fn(tx) {
///   use Nil <- result.try(store_the_parameters(tx))
///   use card <- result.map(decisions.resume(desk, tx, ticket, by: operator))
///   decisions.with_verdict(card, Approve)
/// })
/// ```
///
/// An accepted output is held when the point has a hold, and released
/// otherwise, in this transaction: the guard and the gated tool run here.
///
/// | The record's answer | What `act` wrote | On the record | `give` returns |
/// |---|---|---|---|
/// | Takes the verdict | Stays | The verdict | `Ok` |
/// | The same verdict on the same card, given before | Undone, since the first call kept it | Nothing new | `Ok` |
/// | The policy denies, or the tool refuses | Undone | The refusal | `PolicyDenies`, `ToolRefused` |
/// | The store fails to write the refusal | Undone | Nothing | `StoreFailed`, whose detail names the refusal |
/// | The record is gone or does not decode | Undone | Nothing | That error, such as `UnknownOccurrence` |
/// | Any other error, the host's own included | Undone | Nothing | That error |
///
/// - `Ok` does not mean released. It is also a rejection, a first of two
///   approvals, a hold, and a bundle that waits for its delegates. After a
///   hold the tool can still refuse. A row that needs the release belongs in
///   the gated tool or in the settlement follower.
/// - Everything is written in the transaction `in` runs, so a refusal lasts
///   only when that transaction commits. `in` passes the answer on as it is.
///   Work that must commit with the outcome goes there, after the body; read
///   `turned_down`.
/// - Several verdicts in one transaction use `in: fn(body) { body(tx) }`. A
///   refused one leaves the others as they are. To keep them, go on after
///   its error: a transaction that ends in the error keeps nothing.
/// - Take locks first in `act`. PostgreSQL gives back the locks taken there
///   when `act` is undone. One that must outlast a refusal is taken in `in`,
///   before the body.
/// - A card opened in `act` is undone with it, so its showing is
///   recorded again with the refusal. On PostgreSQL the undo gives the
///   record's lock back, so someone else can change the record in between.
///   The answer is then `StoreFailed(Contended)`, never `Ok`: the verdict,
///   the refusal, the showing and what `act` wrote are gone, and the call can
///   be repeated. It opens a card on the record as it is then. What the host
///   wrote in `in`, outside the body, is its own: it stays when the host goes
///   on after the error and commits. The refusal of a card shown before is
///   recorded all the same, on that showing.
/// - To rule that out, `read` the record in `in`, before the body. That holds
///   its lock until the transaction ends, as
///   `a_record_read_before_the_body_stays_locked_test` in
///   `decisions_postgres/give_test` shows.
/// - The record itself must exist before `act`. One made there is undone
///   with it, and there is no record left to put a refusal on:
///   `UnknownOccurrence`. The same call would end the same way again.
///
/// The same verdict sent again on the same card runs nothing, unless someone
/// else corrected the output since, by a verdict or a review: the card is
/// then refused with `OutputChanged`, as `resume` refuses its ticket,
/// whatever the occurrence has become. Sent again through another surface
/// it still stands, and keeps the surface it was first recorded with.
pub fn give(
  desk: Desk(o, k, tx),
  in run: fn(fn(tx) -> Result(Answered(o), e)) -> Result(Answered(o), e),
  lift lift: fn(Refusal) -> e,
  act act: fn(tx) -> Result(Answer(o, k), e),
) -> Result(Occurrence(o), e) {
  use given <- result.try(run(giving(desk, _, lift, act)))
  case given {
    Taken(occurrence:) -> Ok(occurrence)
    TurnedDown(refusal:) -> Error(lift(refusal))
  }
}

fn giving(
  desk: Desk(o, k, tx),
  tx: tx,
  lift: fn(Refusal) -> e,
  act: fn(tx) -> Result(Answer(o, k), e),
) -> Result(Answered(o), e) {
  use answered <- result.try(
    store.atomically(desk.port, tx, fn(tx) {
      use Answer(card:, ruling:) <- result.try(
        act(tx) |> result.map_error(NothingStays),
      )
      use ruling <- result.try(
        ruling(desk.point)
        |> result.map_error(fn(refusal) { NothingStays(lift(refusal)) }),
      )
      let to_record = fn(refusal, reason, denied_by) {
        let verdict = verdict_of(ruling)
        Error(ToRecord(refusal:, reason:, card:, verdict:, denied_by:))
      }
      case judge_card(desk, tx, card, ruling) {
        Ok(#(found, True)) -> Ok(found)
        Ok(#(found, False)) -> Error(Repeated(found))
        Error(ToolRefused(reason:) as refusal) ->
          to_record(refusal, reason, None)
        Error(PolicyDenies(reason:, version:) as refusal) ->
          to_record(refusal, denial_text(reason), Some(version))
        Error(refusal) -> Error(NothingStays(lift(refusal)))
      }
    })
    |> result.map_error(fn(error) { lift(StoreFailed(error)) }),
  )
  case answered {
    Ok(found) | Error(Repeated(found)) -> Ok(Taken(found))
    Error(ToRecord(refusal:, reason:, card:, verdict:, denied_by:)) -> {
      // The undo gave back the record's lock, so this write can fail too. In
      // a savepoint of its own it harms nothing else in the transaction.
      let act = RecordingRefusal(card:, verdict:, reason:, denied_by:)
      let recorded =
        store.atomically(desk.port, tx, run(desk, _, card.occurrence.id, act))
        |> result.map_error(StoreFailed)
        |> result.flatten
      case recorded {
        Ok(_) -> Ok(TurnedDown(refusal))
        Error(why) -> Error(lift(not_recorded(refusal, why)))
      }
    }
    Error(NothingStays(error)) -> Error(error)
  }
}

/// Why a refusal is not on the record. A store failure also names the
/// refusal in its detail. Anything else is about the record itself, such as
/// `UnknownOccurrence` for one made in `act`, and keeps its own meaning, so
/// `disposition` does not say to try again what would fail again.
fn not_recorded(refusal: Refusal, why: Refusal) -> Refusal {
  let detail = fn(said) { said <> "; not recorded: " <> describe(refusal) }
  case why {
    StoreFailed(store.Contended(detail: said)) ->
      StoreFailed(store.Contended(detail(said)))
    StoreFailed(store.Unavailable(detail: said)) ->
      StoreFailed(store.Unavailable(detail(said)))
    StoreFailed(store.Conflict(detail: said)) ->
      StoreFailed(store.Conflict(detail(said)))
    _ -> why
  }
}

fn rejecting(
  card: Card(Bundle(o)),
  reason: Reason,
  reasons: List(#(Item, Reason)),
) -> Ruling(Bundle(o)) {
  let shown = shown_at(card)
  Rules(
    verdict: Reject(reason),
    reasons: bundle_reasons(
      shown,
      shown,
      reasons,
      card.validator,
      required: False,
    ),
    judged: [],
  )
}

/// The review counterpart of `with_judgment`, on a sampled and released
/// bundle: `Approve` when `final` equals the list the card showed (the
/// released list, or the list an earlier review's correction left:
/// `occurrence.reviewed`), otherwise a
/// correction to `final` with the category `revised`, with all the
/// checks and refusals of `review`. The same reasons are required and
/// refused as for `with_judgment`, and they are kept on the `reviewed`
/// entry. A review releases nothing and asks no policy; it is what
/// `learning.bundle_tally` reads as the final list. To reject the released
/// list on review, call `reject_reviewed_bundle`.
pub fn review_bundle(
  desk: Desk(Bundle(o), Bundled, tx),
  tx: tx,
  card: Card(Bundle(o)),
  final final: Bundle(o),
  reasons reasons: List(#(Item, Reason)),
) -> Result(Occurrence(Bundle(o)), Refusal) {
  let shown = shown_at(card)
  let verdict = bundle_verdict(shown, final)
  review_with(
    desk,
    tx,
    card,
    verdict,
    bundle_reasons(shown, final, reasons, card.validator, required: True),
  )
}

/// The rejection, on review, of a sampled and released bundle: the review
/// counterpart of `with_rejection`, a `Reject(reason)` with all the checks
/// and refusals of `review`, the optional item reasons kept on the
/// `reviewed` entry under the rules of `with_rejection`. It changes no
/// outcome; `learning.bundle_tally` then counts the proposal as rejected.
pub fn reject_reviewed_bundle(
  desk: Desk(Bundle(o), Bundled, tx),
  tx: tx,
  card: Card(Bundle(o)),
  reason reason: Reason,
  reasons reasons: List(#(Item, Reason)),
) -> Result(Occurrence(Bundle(o)), Refusal) {
  let shown = shown_at(card)
  review_with(
    desk,
    tx,
    card,
    Reject(reason),
    bundle_reasons(shown, shown, reasons, card.validator, required: False),
  )
}

/// The verdict a bundle verb gives for `final` on a card that showed
/// `shown`: an approval of the same list, and otherwise a correction to
/// `final` whose reason is the category `revised`. The whole correction
/// carries no reason of its own, because every change in it has one.
fn bundle_verdict(shown: Bundle(o), final: Bundle(o)) -> Verdict(Bundle(o)) {
  case final == shown {
    True -> Approve
    False -> revising(final)
  }
}

/// A correction of the whole bundle to `final`.
fn revising(final: o) -> Verdict(o) {
  Correct(
    output: final,
    reason: vocabulary.Reason(category: revised, note: None),
  )
}

/// The output that stood when the card was shown: the output of the
/// record up to the card's showing, an earlier review's correction
/// included (`occurrence.reviewed`), so it is the output the card showed. A card resumed later carries the
/// record as it is now, so the verdict a retry computes is the one the
/// first call computed.
fn shown_at(card: Card(o)) -> o {
  at_showing(card.occurrence, card.seen) |> occurrence.reviewed
}

/// The occurrence with the entries its record held at the showing numbered
/// `seen`. Its other fields stay as they are now.
fn at_showing(current: Occurrence(o), seen: Int) -> Occurrence(o) {
  occurrence.Occurrence(
    ..current,
    entries: list.filter(current.entries, fn(entry) { entry.seq <= seen }),
  )
}

/// The check of a bundle verdict's item reasons, run on the record loaded
/// under the verdict's lock: each names an item of `shown` or `final`,
/// once, with a category, and a note of the validator's on missing
/// context; when `required`, every item corrected, removed or added has
/// one. It returns the reasons as the entry keeps them.
fn bundle_reasons(
  shown: Bundle(o),
  final: Bundle(o),
  reasons: List(#(Item, Reason)),
  validator: Validator,
  required required: Bool,
) -> fn(Occurrence(Bundle(o))) -> Result(List(#(Item, Reason)), Refusal) {
  fn(current) {
    let known = list.append(bundle.items(shown), bundle.items(final))
    use given <- result.try(
      list.try_fold(reasons, [], fn(given, pair) {
        let #(item, reason) = pair
        let name = vocabulary.item_name(item)
        use Nil <- result.try(check(
          result.is_ok(list.key_find(known, item)),
          UnknownItem(name),
        ))
        use Nil <- result.try(check(
          result.is_error(list.key_find(given, item)),
          ReasonGivenTwice(name),
        ))
        use Nil <- result.try(reason_given(current, validator, reason))
        Ok(list.append(given, [pair]))
      }),
    )
    let changed =
      list.filter_map(bundle.diff(shown, final), fn(one) {
        case one.change {
          bundle.Corrected(..) | bundle.Removed(_) | bundle.Added(_) ->
            Ok(one.item)
          bundle.Kept(..) -> Error(Nil)
        }
      })
    let missing =
      list.find(changed, fn(item) {
        result.is_error(list.key_find(given, item))
      })
    case required, missing {
      True, Ok(item) -> Error(ReasonMissing(vocabulary.item_name(item)))
      _, _ -> Ok(given)
    }
  }
}

/// The item reasons of a verdict on an output with no items.
fn no_reasons(_: Occurrence(o)) -> Result(List(#(Item, Reason)), Refusal) {
  Ok([])
}

/// The ruling of a verdict on an output with no items.
fn plain(verdict: Verdict(o)) -> Ruling(o) {
  Rules(verdict:, reasons: no_reasons, judged: [])
}

/// Give a card's ruling to its record: the occurrence as it stands, and
/// whether the verdict changed it. One given before stands and changes
/// nothing.
fn judge_card(
  desk: Desk(o, k, tx),
  tx: tx,
  card: Card(o),
  ruling: Ruling(o),
) -> Result(#(Occurrence(o), Bool), Refusal) {
  let judging =
    Judging(
      ticket: ticket(card),
      by: card.validator,
      surface: card.surface,
      ruling:,
    )
  use ran <- result.try(run(desk, tx, card.occurrence.id, judging))
  use found <- result.map(begun(ran))
  #(found, ran.moved)
}

/// A judged verdict's draft: an accepted output is held or released;
/// rejected, waiting for more approvals, or with items out, it is as
/// judged.
fn given_draft(
  point: Point(o, k),
  draft: Draft(o),
  hold: Option(Duration),
) -> Draft(o) {
  case draft.occurrence.status {
    occurrence.Accepted(..) -> accept(point, draft, hold)
    _ -> draft
  }
}

/// Hand each item to its delegate point, once the entries that record it
/// are appended, and read the record again: a delegate may return in the
/// same transaction.
fn hand_each(
  desk: Desk(o, k, tx),
  tx: tx,
  saved: Occurrence(o),
  to: List(#(String, String)),
) -> Result(Occurrence(o), Refusal) {
  case to {
    [] -> Ok(saved)
    _ -> {
      use Nil <- result.try(
        list.try_each(to, fn(pair) {
          desk.hand(tx, saved, pair.0, pair.1)
          |> result.map_error(
            handler_refusal(_, HandOverFailed(point: pair.1, reason: _)),
          )
        }),
      )
      read(desk, tx, saved.id)
    }
  }
}

/// The verdict a ruling is checked as and, when it is refused, kept as. A
/// hand-over is an approval of the list it leaves.
fn verdict_of(ruling: Ruling(o)) -> Verdict(o) {
  case ruling {
    Rules(verdict:, ..) -> verdict
    HandsOver(list: AsShown, ..) -> Approve
    HandsOver(list: Changed(output:), ..) -> revising(output)
  }
}

/// The list a hand-over leaves on the record.
fn left(list: Left(o), current: Occurrence(o), seen: Int) -> o {
  case list {
    Changed(output:) -> output
    AsShown -> occurrence.standing(at_showing(current, seen)).0
  }
}

/// A verdict checked and appended to the loaded record, with the policy's
/// answer on a bundle point, before anything is accepted, held, released
/// or saved: what `give` commits and what `preview` reads.
type Given(o) {
  /// The same verdict on the same card was given already, and stands.
  Stands(occurrence: Occurrence(o))
  Judged(draft: Draft(o), hold: Option(Duration))
}

fn judge(
  ground: Ground(o, k),
  draft: Draft(o),
  card: Card(o),
  ruling: Ruling(o),
) -> Result(Given(o), Refusal) {
  let point = ground.point
  let verdict = verdict_of(ruling)
  let validator = card.validator
  let waiting = draft.occurrence
  // A card shown before someone else's correction is refused below, and
  // its verdict is never a retry, so its item reasons are not checked.
  let stale = is_stale(waiting, validator, card.seen)
  // The item reasons, checked against the record loaded under the lock.
  // A refusal is returned below, after the card's own checks.
  let checked = case stale {
    True -> Error(OutputChanged)
    False -> ruling.reasons(waiting)
  }
  // A retry is recognised by the checks as they ran when it was first
  // given, on the record as the card showed it: after a hand-over the
  // item is out now, and the same act would no longer pass them. A card
  // someone else's act made stale is never a retry.
  //
  // The surface is left out of the comparison on purpose: the same act
  // sent again through another surface is still the same act, so it stands
  // and the entry keeps the surface it was first given through.
  let given = case stale {
    True -> Error(OutputChanged)
    False -> ruling.reasons(at_showing(waiting, card.seen))
  }
  let given_here =
    list.any(waiting.entries, fn(entry) {
      case entry.event, ruling {
        entry.Decided(by:, verdict: was, seen:, reasons:, judged:, ..),
          Rules(..)
        ->
          by == validator.subject
          && was == verdict
          && seen == card.seen
          && given == Ok(reasons)
          && judged == ruling.judged
        entry.HandedOver(by:, seen:, reasons:, judged:, to:, standing:, ..),
          HandsOver(list:, first:, rest:, ..)
        ->
          by == validator.subject
          && seen == card.seen
          && given == Ok(reasons)
          && judged == ruling.judged
          && to == [first, ..rest]
          && standing == left(list, waiting, card.seen)
        _, _ -> False
      }
    })
  // The same verdict on the same card, sent again, stands: once the
  // occurrence has moved on, while that approval still counts or, for a
  // hand-over, as the act that put the bundle where it is.
  let hands_over = case ruling {
    HandsOver(..) -> True
    Rules(..) -> False
  }
  let stands =
    given_here
    && {
      !occurrence.is_undecided(waiting.status)
      || list.contains(occurrence.standing(waiting).1, validator.subject)
      || hands_over
    }
  case stands, waiting.status {
    True, _ -> Ok(Stands(waiting))
    False, occurrence.Awaiting(eligible:) -> {
      use Nil <- result.try(check(
        was_shown(waiting, validator, card.seen),
        NeverShown,
      ))
      use Nil <- result.try(live(draft))
      use Nil <- result.try(check(!stale, OutputChanged))
      use Nil <- result.try(check(
        is_eligible(eligible, validator, waiting),
        NotEligible,
      ))
      use Nil <- result.try(allowed_verdict(point, waiting, validator, verdict))
      use reasons <- result.try(checked)
      let draft =
        add(draft, case ruling {
          Rules(verdict:, judged:, ..) ->
            entry.Decided(
              by: validator.subject,
              verdict:,
              seen: card.seen,
              holds: validator.holds,
              reasons:,
              judged:,
              surface: card.surface,
            )
          HandsOver(list:, judged:, first:, rest:, ..) ->
            entry.HandedOver(
              by: validator.subject,
              seen: card.seen,
              holds: validator.holds,
              reasons:,
              judged:,
              to: [first, ..rest],
              standing: left(list, waiting, card.seen),
              surface: card.surface,
            )
        })
      // On a bundle point, a correction asks the policy again on the new
      // list before anything is accepted, and so does any approval of a
      // bundle the item policy pre-judged, whose judgment counts changed.
      // An approval of a list the policy denied after a return asks it
      // again too: that deny refuses every act on the list until one
      // changes or rejects it, item policy or none.
      let asks_again = case verdict {
        Correct(..) -> True
        Approve ->
          occurrence.is_prejudged(waiting)
          || hands_over
          || option.is_some(occurrence.sent_back_to(waiting))
        Reject(_) -> False
      }
      use #(asked, hold) <- result.try(case point.after_correction, asks_again {
        AsksAgain(_), True ->
          reask(ground, draft, fn(reason, _, version) {
            Error(PolicyDenies(reason:, version:))
          })
        AsksAgain(_), False | KeepsTheAnswer, _ -> Ok(#(draft, None))
      })
      // While an item is out the answer is only checked for a deny: the
      // policy is asked again when the last item returns.
      Ok(case occurrence.outstanding(draft.occurrence) {
        [] -> Judged(draft: asked, hold:)
        _ -> Judged(draft:, hold: None)
      })
    }
    // A card that no longer shows the output that stands is refused as
    // `resume` refuses its ticket, whatever the occurrence has become.
    False, _ if stale ->
      Error(case was_shown(waiting, validator, card.seen) {
        True -> OutputChanged
        False -> NeverShown
      })
    False, _ ->
      Error(case settled_by_verdict(waiting) {
        Ok(by) -> AlreadyDecided(by:)
        Error(Nil) -> NotAwaiting
      })
  }
}

/// Ask the policy again on the standing output, after a correction on a
/// bundle point, on the facts that describe the corrected list
/// (`standing_facts`): the output facts computed from it, and nothing the
/// recommender or a consulted point said about the list it replaced. The
/// answer is appended as a `policy_applied` entry, and the fold decides
/// from it whether the acceptance stands or the occurrence waits. A consult
/// asks the policy's default instead, keeping the answer's later steps: the
/// verb that corrects does not start a consultation.
/// It returns the hold of a proceeding answer, which takes the place of
/// the point's hold for this acceptance, as the first answer's would.
fn reask(
  ground: Ground(o, k),
  draft: Draft(o),
  denied: fn(Reason, Eligible, Int) ->
    Result(#(policy.Outcome, Option(Eligible)), Refusal),
) -> Result(#(Draft(o), Option(Duration)), Refusal) {
  let current = draft.occurrence
  use published <- result.try(ground.policy() |> result.map_error(NoPolicy))
  use Nil <- result.try(
    publishable(ground.point, published) |> result.map_error(Unpublishable),
  )
  let counts = occurrence.judgment_counts(current)
  let facts =
    standing_facts(ground.point, current)
    |> list.append(count_facts(ground.point, counts))
  let #(outcome, later) =
    policy.timeline(
      published,
      current.recommendation.by,
      facts,
      waited: waited_minutes(current, draft.now),
    )
  // The later steps stay: only the immediate consult falls back.
  let outcome = case outcome {
    policy.Consult(..) -> policy.Ask(policy.otherwise(published))
    _ -> outcome
  }
  let outcome =
    unjudged_never_proceeds(outcome, counts, policy.otherwise(published))
  // A deny refuses the act that asked, or stands for another answer where
  // nobody's act can be refused.
  use #(outcome, deny_asks) <- result.try(case outcome {
    policy.Deny(reason:) ->
      denied(reason, policy.otherwise(published), policy.version(published))
    _ -> Ok(#(outcome, None))
  })
  let #(sampled, hold) = case outcome {
    policy.Proceed(sample:, hold:) -> #(is_sampled(sample, current.id), hold)
    policy.Ask(_) | policy.Consult(..) | policy.Deny(..) -> #(False, None)
  }
  // A deny that sends the bundle to a set ends the policy's timeline: no
  // later step overrides where it went.
  let later = case deny_asks {
    Some(_) -> []
    None -> later
  }
  {
    Ok(#(
      add(
        draft,
        entry.PolicyApplied(
          version: policy.version(published),
          outcome:,
          sampled:,
          later:,
          items: [],
          item_version: None,
          standing: None,
          deny_asks:,
        ),
      ),
      hold,
    ))
  }
}

/// Why the policy denies, as the text a refusal and a `verdict_refused`
/// entry keep.
fn denial_text(reason: Reason) -> String {
  "the policy denies it: "
  <> reason.category
  <> case reason.note {
    Some(note) -> " (" <> note <> ")"
    None -> ""
  }
}

/// Put a refused verdict on the loaded record. It changes no status. The
/// same verdict refused again on the same showing, for the same reason, is
/// that refusal: nothing is appended, and the entry keeps the surface it was
/// first given through, as a verdict does.
///
/// A showing recorded in the act that was undone is recorded again first,
/// so the refusal names a showing the record holds.
fn recording_refusal(
  draft: Draft(o),
  card: Card(o),
  verdict: Verdict(o),
  reason: String,
  denied_by: Option(Int),
) -> Result(Change(o), Refusal) {
  let by = card.validator.subject
  use #(draft, seen) <- result.map(
    case was_shown(draft.occurrence, card.validator, card.seen) {
      True -> Ok(#(draft, card.seen))
      False -> {
        // Written again only on the record the card showed. Another entry
        // since could be one this validator never saw.
        use Nil <- result.map(check(
          list.all(draft.occurrence.entries, list.contains(
            card.occurrence.entries,
            _,
          )),
          StoreFailed(store.Contended("the record changed since its showing")),
        ))
        let shown = add(draft, entry.Opened(by:, drifted: drift_shown(card)))
        #(shown, list.length(shown.occurrence.entries))
      }
    },
  )
  let refused =
    entry.VerdictRefused(
      by:,
      verdict:,
      seen:,
      reason:,
      denied_by:,
      surface: card.surface,
    )
  let recorded =
    list.any(draft.occurrence.entries, fn(e) {
      case e.event {
        entry.VerdictRefused(..) as was ->
          entry.VerdictRefused(..was, surface: card.surface) == refused
        _ -> False
      }
    })
  case recorded {
    True -> Unchanged
    False -> grew(add(draft, refused))
  }
}

/// What had drifted when this card was shown.
fn drift_shown(card: Card(o)) {
  list.find_map(card.occurrence.entries, fn(one) {
    case one.event {
      entry.Opened(drifted:, ..) if one.seq == card.seen -> Ok(drifted)
      _ -> Error(Nil)
    }
  })
  |> result.unwrap([])
}

/// A verdict after the fact, on a sampled and released occurrence, given
/// on a recorded showing (`open` records one). It changes no outcome and
/// counts toward agreement. Each reviewer reviews once; whoever decided
/// the occurrence, asked for it, or recommended it as their own act may
/// not review it; and when the point names reviewers (`reviewed_by`), only
/// holders of that set may (`NotEligible`).
///
/// It takes the desk of an ordinary point; a released bundle is reviewed
/// with `review_bundle` and `reject_reviewed_bundle`.
pub fn review(
  desk: Desk(o, Ordinary, tx),
  tx: tx,
  card: Card(o),
  verdict: Verdict(o),
) -> Result(Occurrence(o), Refusal) {
  review_with(desk, tx, card, verdict, no_reasons)
}

fn review_with(
  desk: Desk(o, k, tx),
  tx: tx,
  card: Card(o),
  verdict: Verdict(o),
  item_reasons: fn(Occurrence(o)) -> Result(List(#(Item, Reason)), Refusal),
) -> Result(Occurrence(o), Refusal) {
  run(
    desk,
    tx,
    card.occurrence.id,
    Revising(
      ticket: ticket(card),
      by: card.validator,
      surface: card.surface,
      verdict:,
      reasons: item_reasons,
    ),
  )
  |> result.try(begun)
}

/// The rules of `review`, on the loaded record.
fn reviewing(
  point: Point(o, k),
  draft: Draft(o),
  card: Card(o),
  verdict: Verdict(o),
  item_reasons: fn(Occurrence(o)) -> Result(List(#(Item, Reason)), Refusal),
) -> Result(Draft(o), Refusal) {
  case draft.occurrence.sampled, draft.occurrence.status {
    True, occurrence.Released(..) -> {
      let current = draft.occurrence
      use Nil <- result.try(check(
        was_shown(current, card.validator, card.seen),
        NeverShown,
      ))
      use Nil <- result.try(check(
        !is_stale(current, card.validator, card.seen),
        OutputChanged,
      ))
      use Nil <- result.try(check(
        may_review(point, current, card.validator),
        NotEligible,
      ))
      use Nil <- result.try(allowed_verdict(
        point,
        current,
        card.validator,
        verdict,
      ))
      use reasons <- result.try(item_reasons(current))
      Ok(add(
        draft,
        entry.Reviewed(
          by: card.validator.subject,
          verdict:,
          reasons:,
          surface: card.surface,
        ),
      ))
    }
    _, _ -> Error(NotSampled)
  }
}

/// The decider takes a held output back before its hold ends. The decider
/// is the validator whose verdict accepted it, or the person whose own act
/// the policy let proceed. Once the hold has ended by the store's clock it
/// is refused with `NotHeld`, whether or not the wake-up that releases it
/// was delivered.
pub fn withdraw(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
  by who: String,
) -> Result(Occurrence(o), Refusal) {
  run(desk, tx, id, Doing(Withdrawing(by: who))) |> result.try(begun)
}

/// `withdraw` by a validator: the decider, or a holder of the set the
/// point names with `withdrawn_by`. Refused with `NotTheDecider` for anyone
/// else, and with `NotHeld` once the hold has ended.
pub fn withdraw_as(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
  by validator: Validator,
) -> Result(Occurrence(o), Refusal) {
  run(desk, tx, id, Doing(WithdrawingAs(by: validator)))
  |> result.try(begun)
}

/// Whether `validator` may withdraw as a holder of the point's
/// `withdrawn_by` set.
fn entitled(point: Point(o, k), validator: Validator) -> Bool {
  case point.withdrawers {
    Some(set) -> list.contains(validator.holds, set)
    None -> False
  }
}

/// The rules of `withdraw`, on the loaded record.
fn withdrawing(
  draft: Draft(o),
  who: String,
  entitled: Bool,
) -> Result(Draft(o), Refusal) {
  case draft.occurrence.status {
    occurrence.Held(by: decider, until:, ..) -> {
      use Nil <- result.try(check(
        timestamp.compare(draft.now, until) == order.Lt,
        NotHeld,
      ))
      let is_decider = case decider, draft.occurrence.recommendation.by {
        occurrence.ByValidator(subject:), _ -> subject == who
        occurrence.ByPolicy(_), Person(subject:) -> subject == who
        occurrence.ByPolicy(_), _ -> False
      }
      use Nil <- result.try(check(entitled || is_decider, NotTheDecider))
      Ok(add(draft, entry.Withdrawn(by: who)))
    }
    _ -> Error(NotHeld)
  }
}

// -- The world and the system --------------------------------------------------------

/// What `happened` did.
pub type Supersession(output) {
  Supersession(
    /// The occurrences it expired: undecided or held ones, which had a
    /// recommendation.
    expired: List(Occurrence(output)),
    /// The keys of records it ended before they began: expected, perhaps
    /// with failed attempts. Settling their try answers
    /// `Ended(Superseded)`, except for a record whose own deadline had
    /// already passed: it expired as `DeadlinePassed`, and a later
    /// recommendation is recorded expired.
    not_begun: List(Key),
    /// The occurrences about the subject that could not be read, with why:
    /// `Unreadable` for one that does not decode, and `UnknownOccurrence` for
    /// an id under which the store holds no record of this point. Nothing was
    /// written about them. The others were still superseded.
    unreadable: List(#(Key, Refusal)),
    /// The ids `waiting` returned that are not keys, as the store holds
    /// them: corrupt records, which nothing supersedes. The others were
    /// still superseded.
    corrupt: List(String),
  )
}

/// A world event happened to a subject. Every record of this point about
/// that subject that has released nothing expires as superseded, when the
/// point declares the event with `superseded_by`:
///
/// - a record that has not begun (`expect`ed, perhaps with failed
///   attempts): settling its try then writes nothing, so the work in
///   flight for an older trigger never shows or releases anything; one
///   whose own deadline (its `recommend_by`) had already passed expires as
///   `DeadlinePassed` instead, and its wake-up is cancelled;
/// - an undecided occurrence; one whose validity had already passed
///   expires as `DeadlinePassed`, which is what ended it;
/// - a held occurrence: its hold's wake-up is cancelled and its output is
///   never released.
///
/// A released occurrence is untouched. A record that cannot be read is
/// reported and does not stop the others. Each superseded record admits
/// one settlement notice.
///
/// **The subject lock.** For an event the point declares, `happened` first
/// loads `subject_lock(point, subject)` through the port, which locks that
/// id for the rest of the transaction, and only then reads `waiting`. So
/// two `happened` about one subject of one point run one after the other,
/// and the second sees every record the first committed, including the key
/// its transaction `expect`ed: two triggers about one subject admitted at
/// the same moment cannot both miss each other. A transaction that calls
/// only `expect` or `recommend_once`, without `happened`,
/// takes no subject lock and is ordered by nothing here. An event the
/// point does not declare takes no lock. A store error while waiting for
/// the lock is `StoreFailed` (`Contended` after a long wait), so the
/// delivery is tried again.
///
/// **A handler that refuses.** A bundle that ends recalls the items it
/// handed over, and a delegate that ends returns to its bundle. When that
/// handler refuses, `happened` answers its refusal, as every verb does
/// (`RecallFailed`, `ReturnFailed`, or `StoreFailed` when the store was busy or
/// lost). The library does not roll back: the transaction is yours. Roll it back, with
/// everything the event did to the subject's other records, and deliver the
/// event again: committing after it would keep an ending whose other half is
/// missing.
///
/// A handler can also refuse because the other record is damaged: a delegate
/// that does not decode cannot be recalled, so its bundle cannot end, and the
/// event stops for the whole subject until the record is repaired. On
/// PostgreSQL an operator can take the bundle out of the way with
/// `decisions_postgres.set_aside`: the event then passes it by.
///
/// Locks are taken in one order: the subject lock, then the records in the
/// order `waiting` returns. In a transaction that also expects a key, call
/// `happened` before `expect`: the other order could deadlock with a
/// transaction that follows this one, and would supersede the key just
/// expected.
///
/// **The superseding window.** A worker that recommends from an older
/// trigger and commits after `happened` would create an occurrence nothing
/// supersedes. Call `happened` and then `expect` with that trigger's key in
/// the transaction that received it, and a later `happened` supersedes it
/// before it begins; the window stays open only for a key that was not
/// expected first.
pub fn happened(
  desk: Desk(o, k, tx),
  tx: tx,
  event: String,
  about subject: Subject,
) -> Result(Supersession(o), Refusal) {
  let none =
    Supersession(expired: [], not_begun: [], unreadable: [], corrupt: [])
  case list.contains(desk.point.superseded_by, event) {
    False -> Ok(none)
    True -> {
      // The subject lock first, then the records in `waiting`'s order.
      use _ <- result.try(
        desk.port.load(tx, subject_lock(point: desk.point.name, subject:))
        |> result.map_error(StoreFailed),
      )
      use ids <- result.try(
        desk.port.waiting(tx, desk.point.name, subject)
        |> result.map_error(StoreFailed),
      )
      use done <- result.map(
        list.try_fold(ids, none, fn(done, stored) {
          case keys.from_store(stored) {
            // A corrupt record: reported, and the others still superseded.
            Error(_) ->
              Ok(Supersession(..done, corrupt: [stored, ..done.corrupt]))
            Ok(id) -> superseded(desk, tx, done, id, event)
          }
        }),
      )
      Supersession(
        expired: list.reverse(done.expired),
        not_begun: list.reverse(done.not_begun),
        unreadable: list.reverse(done.unreadable),
        corrupt: list.reverse(done.corrupt),
      )
    }
  }
}

/// `done` with the record under `id` superseded by `event`, or reported
/// unreadable when nothing was written about it. A store error stops
/// `happened`, and so does any refusal after the ending was written: the
/// ending and its recall, or its return, stay together or not at all.
fn superseded(
  desk: Desk(o, k, tx),
  tx: tx,
  done: Supersession(o),
  id: Key,
  event: String,
) -> Result(Supersession(o), Refusal) {
  case prepare(desk, tx, id, Superseding(event:)) {
    Error(StoreFailed(error)) -> Error(StoreFailed(error))
    Error(refusal) ->
      Ok(Supersession(..done, unreadable: [#(id, refusal), ..done.unreadable]))
    Ok(ready) -> {
      use ran <- result.map(carry_out(desk, tx, id, ready))
      case ran {
        Ran(moved: False, ..) -> done
        Ran(record: Begun(expired), ..) ->
          Supersession(..done, expired: [expired, ..done.expired])
        Ran(record: NotBegun(_), ..) ->
          Supersession(..done, not_begun: [id, ..done.not_begun])
      }
    }
  }
}

/// The prefix of every subject lock id (`subject_lock`). It is reserved:
/// do not use it for keys of your own.
pub const subject_lock_prefix = "decisions.subject-lock:"

/// The id `happened` loads, purely as a lock, before it reads which
/// records of `point` about `subject` are waiting: `subject_lock_prefix`
/// followed by the lowercase hex SHA-256 of the point name, the subject's
/// kind and the subject's id, each written as its byte length, a colon and
/// the text. The length prefixes keep the parts apart, so `("a", "b:c")`
/// and `("a:b", "c")` give different ids, and the id is 87 bytes however
/// long the parts are. No entry is ever stored under it.
///
/// A key of your own that equalled it would still be harmless: `happened`
/// ignores what the load returns and only waits on the lock, so such a
/// record would merely make `happened` about that subject wait for its
/// transactions too. Matching 64 hex digits of a SHA-256 takes a choice,
/// not an accident; the reserved prefix rules out the choice.
pub fn subject_lock(point point: String, subject subject: Subject) -> Key {
  let part = fn(text) {
    int.to_string(bit_array.byte_size(bit_array.from_string(text)))
    <> ":"
    <> text
  }
  let body = part(point) <> part(subject.kind) <> part(subject.id)
  // 87 bytes of ASCII: always a key.
  let assert Ok(lock) = keys.new(subject_lock_prefix <> model.digest(body))
  lock
}

/// The rules of `happened` for one of the subject's waiting records, on
/// the entries loaded under `id`: an undecided or held occurrence, or a
/// record not begun, ends superseded (or by its own deadline, when that
/// passed first).
fn superseding(
  point: Point(o, k),
  id: Key,
  entries: List(Entry(o)),
  now: Timestamp,
  event: String,
) -> Result(Change(o), Refusal) {
  let folded = occurrence.fold(id, entries)
  case folded {
    Error(occurrence.NotYet(occurrence.Pending(ended: None, ..) as pending)) -> {
      // A record whose own deadline had already passed ended by it.
      let cause = case occurrence.pending_has_lapsed(pending, now) {
        True -> ending.DeadlinePassed
        False -> ending.Superseded(event:)
      }
      pending_write(id, entries, [entry.Expired(cause)], now)
    }
    Error(occurrence.NotYet(_)) -> Ok(Unchanged)
    _ -> {
      use draft <- result.try(drafted(point, now, folded))
      case is_supersedable(draft.occurrence.status) {
        False -> Ok(Unchanged)
        True -> {
          let cause = case occurrence.has_lapsed(draft.occurrence, draft.now) {
            True -> ending.DeadlinePassed
            False -> ending.Superseded(event:)
          }
          Ok(grew(add(draft, entry.Expired(cause))))
        }
      }
    }
  }
}

/// The consulted decision point `from` settled: its final output arrives
/// as facts, and the policy current now is read again with them (so a
/// version published while the consulted point worked applies).
///
/// Refused with `NotConsulting` unless the occurrence waits for exactly
/// that point, with `InvalidFacts` when a fact is not declared by this
/// point (`signal`) or has another type, and with `NotAwaiting` once the
/// validity has passed.
pub fn inform(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
  from from: String,
  facts facts: Facts,
) -> Result(Occurrence(o), Refusal) {
  run(desk, tx, id, Doing(Informing(from:, facts:)))
  |> result.try(begun)
}

/// The rules of `inform`, on the loaded record.
fn informing(
  ground: Ground(o, k),
  draft: Draft(o),
  from: String,
  facts: Facts,
) -> Result(Draft(o), Refusal) {
  use Nil <- result.try(live(draft))
  case draft.occurrence.status {
    occurrence.Recommended(consulting: Some(point)) if point == from -> {
      let faults =
        fact_faults(ground.point, facts, from: fn(source) {
          case source {
            FromAnswer(point:, ..) -> point == from
            FromOutput(..) | FromSignal(..) -> False
          }
        })
      use Nil <- result.try(check(faults == [], InvalidFacts(faults)))
      run_policy(ground, add(draft, entry.Informed(from:, facts:)))
    }
    _ -> Error(NotConsulting)
  }
}

/// A delegate point's result for one item this bundle handed over (ADR
/// 0078), in the transaction where the delegate occurrence settled (the
/// delegate desk's `returning` handler calls it). It only records: it
/// appends one `returned` entry, in which an approval keeps the item, a
/// correction replaces its command, a rejection removes it, and an
/// unjudged return leaves it needing a person on the bundle again. It
/// reads no policy and releases nothing, so the bundle's policy and tool
/// never fail the delegate's verdict.
///
/// Once the last item out has returned, the bundle is due at once: its
/// next wake-up (`wake`) asks the policy again on the list as it stands,
/// with no earlier approval counting, and a proceeding answer releases it
/// there, an asking answer waits for that set, and a deny waits for the
/// policy's default set. A bundle that waits for a consulted point is
/// asked again by that point's answer instead, and one past its deadline
/// is expired by its wake-up. Deliver wake-ups.
///
/// Refused with `NotHandedOver` for an item not out with that point, one
/// that returned already, or a bundle that settled.
pub fn returned(
  desk: Desk(Bundle(o), Bundled, tx),
  tx: tx,
  return sent: Return(o),
) -> Result(Occurrence(Bundle(o)), Refusal) {
  run(desk, tx, sent.bundle, Returning(apply: return_to(_, sent)))
  |> result.try(begun)
}

/// The rules of `returned`, on the bundle's loaded record.
fn return_to(
  draft: Draft(Bundle(o)),
  sent: Return(o),
) -> Result(Draft(Bundle(o)), Refusal) {
  let current = draft.occurrence
  let standing = occurrence.standing(current).0
  // Only the hand-over now out may return: the item out with that point
  // whose delegate key is the return's. An earlier delegate of the same
  // item, or any other occurrence, matches none and is refused. The key is
  // compared, never parsed, so an item name may hold a slash.
  use item <- result.try(
    case occurrence.is_undecided(current.status) {
      True ->
        list.find(bundle.items(standing), fn(one) {
          let name = vocabulary.item_name(one.0)
          list.contains(occurrence.outstanding(current), #(name, sent.from))
          && sent.key
          == delegate_key(
            current.id,
            name,
            occurrence.hand_overs(current, name),
          )
        })
        |> result.map(fn(one) { one.0 })
      False -> Error(Nil)
    }
    |> result.replace_error(NotHandedOver(sent.key)),
  )
  let #(result, items) = case sent.outcome {
    ReturnApproved -> #(entry.DelegateApproved, bundle.items(standing))
    ReturnCorrected(command:, reason:) -> #(
      entry.DelegateCorrected(reason),
      list.key_set(bundle.items(standing), item, command),
    )
    ReturnRejected(reason:) -> #(
      entry.DelegateRejected(reason),
      list.filter(bundle.items(standing), fn(one) { one.0 != item }),
    )
    ReturnUnjudged(cause:) -> #(
      entry.DelegateUnjudged(cause),
      bundle.items(standing),
    )
  }
  // A rejection that leaves nothing keeps the list as it stood: a bundle
  // is never empty, and the wake-up that answers the returns rejects it.
  let standing = result.unwrap(bundle.new(items), standing)
  Ok(add(
    draft,
    entry.Returned(from: sent.from, item:, by: sent.by, result:, standing:),
  ))
}

/// The answer to a bundle's returns, at the wake-up `returned` made due
/// (ADR 0078): the policy is asked again on the list as it stands, with no
/// earlier approval counting. A proceeding answer accepts the list, which
/// is held or released as any acceptance nobody waits on; an asking answer
/// waits for that set. A deny cannot refuse anyone's act here, so it is
/// recorded with the policy's default set, where the bundle then waits and
/// whose acts on this list a deny refuses. A list whose every item the
/// delegates rejected is rejected whatever the policy says.
fn answer_returns(
  ground: Ground(o, k),
  draft: Draft(o),
) -> Result(Draft(o), Refusal) {
  let current = draft.occurrence
  case every_item_rejected(ground.point, current) {
    True ->
      Ok(act_on(
        ground.point,
        draft,
        option.unwrap(current.policy_version, 0),
        policy.Deny(vocabulary.Reason(every_item_denied, None)),
        [],
        None,
      ))
    False -> {
      use #(draft, hold) <- result.try(
        reask(ground, draft, fn(reason, otherwise, _) {
          Ok(#(policy.Deny(reason), Some(otherwise)))
        }),
      )
      Ok(given_draft(ground.point, draft, hold))
    }
  }
}

/// Whether the delegates rejected every item the standing list still
/// names: the last rejection left the list as it stood, since a bundle is
/// never empty.
fn every_item_rejected(point: Point(o, k), current: Occurrence(o)) -> Bool {
  case point.after_correction {
    AsksAgain(items: ops) -> {
      let states = occurrence.item_states(current)
      list.all(ops.names(occurrence.standing(current).0), fn(name) {
        case list.key_find(states, name) {
          Ok(occurrence.ByDelegate(kept: False, ..)) -> True
          _ -> False
        }
      })
    }
    KeepsTheAnswer -> False
  }
}

/// Expire a delegate occurrence whose bundle settled first (ADR 0078),
/// with the cause `Recalled`: it returns nothing, and its bundle would
/// refuse a late return. The bundle desk's `recall` handler calls it. A
/// delegate occurrence already settled, or never recommended, is left as
/// it is, and so is any occurrence under that key that is not this
/// bundle's delegate.
pub fn recall(
  desk: Desk(o, k, tx),
  tx: tx,
  recall: Recall,
) -> Result(Nil, Refusal) {
  case run(desk, tx, recall.key, Recalling(recall:)) {
    Error(UnknownOccurrence) | Error(NotRecommended(_)) -> Ok(Nil)
    Error(refusal) -> Error(refusal)
    Ok(_) -> Ok(Nil)
  }
}

/// The rules of `recall`, on the delegate's loaded record.
fn recalling(draft: Draft(o), recall: Recall) -> Change(o) {
  // Only the recalling bundle's own delegate: the key may hold an
  // occurrence of the application's, when the bundle settled before its
  // hand-over was ever taken.
  let its_delegate =
    draft.occurrence.parent == Some(vocabulary.ParentBundle(recall.bundle))
  case its_delegate && is_supersedable(draft.occurrence.status) {
    True -> grew(add(draft, entry.Expired(ending.Recalled)))
    False -> Unchanged
  }
}

/// What a wake-up found.
///
/// It may gain variants in a minor release; keep a `_` branch where a new
/// one needs no decision of yours.
pub type Woken(output) {
  /// Something was due and the occurrence moved.
  Woken(occurrence: Occurrence(output))
  /// Nothing is due before `until`. The wake-up arrived early, for one
  /// because the job queue's clock is ahead of the store's: deliver it
  /// again at `until`.
  NotDue(until: Timestamp)
  /// Nothing is pending: the occurrence settled, or it waits for no time.
  /// A wake-up delivered again is harmless.
  NothingDue
  /// A record that had not begun reached its own deadline (its `recommend_by`)
  /// and expired with `DeadlinePassed`; this is the record now.
  LapsedBefore(pending: occurrence.Pending)
}

/// A wake-up for an occurrence: a hold ended, the validity passed, or
/// waiting changed what the policy says; or for a record not begun whose
/// own deadline (its `recommend_by`) passed, which then expires
/// (`LapsedBefore`). A release checks the guard, the
/// release check and the tool again against the world as it is now; a
/// `Refuse` ends the occurrence `Refused`, an `Unsure` fails the wake-up
/// with `ToolUnsure` and records nothing, so it is delivered again.
///
/// Of the policy's later answers whose time has passed, it applies, in
/// order, the first that proceeds, consults a point not yet consulted, or
/// asks for what the approvals given so far already meet, and otherwise
/// the last. So a wake-up delivered late reaches the outcome one delivered
/// on time would have. Each is applied as the first answer was: one that
/// consults asks the consulted point, one that asks for what the standing
/// approvals meet accepts. A wake-up that finds
/// nothing due writes nothing and names the next time something is due,
/// always in the future, or `NothingDue`.
pub fn wake(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
) -> Result(Woken(o), Refusal) {
  use ran <- result.map(run(desk, tx, id, Doing(Waking)))
  case ran.moved, ran.record {
    True, Begun(moved) -> Woken(moved)
    True, NotBegun(pending) -> LapsedBefore(pending)
    // Nothing was due: the next time something is, always in the future.
    False, record -> {
      let wakes = case record {
        Begun(current) -> occurrence.wake_times(current)
        NotBegun(pending) -> occurrence.pending_wake_times(pending)
      }
      case
        list.find(wakes, fn(at) { timestamp.compare(ran.now, at) == order.Lt })
      {
        Ok(at) -> NotDue(at)
        Error(Nil) -> NothingDue
      }
    }
  }
}

/// The rules of `wake`, on the entries loaded under `id`, at `now`.
fn wake_loaded(
  ground: Ground(o, k),
  id: Key,
  entries: List(Entry(o)),
  now: Timestamp,
) -> Result(Change(o), Refusal) {
  case occurrence.fold(id, entries) {
    Error(occurrence.NotYet(pending)) if pending.point == ground.point.name ->
      wake_pending(id, entries, pending, now)
    folded -> {
      use draft <- result.try(drafted(ground.point, now, folded))
      wake_occurrence(ground, draft)
    }
  }
}

/// A record not begun is due only at its own deadline.
fn wake_pending(
  id: Key,
  entries: List(Entry(o)),
  pending: occurrence.Pending,
  now: Timestamp,
) -> Result(Change(o), Refusal) {
  case occurrence.pending_has_lapsed(pending, now) {
    True -> lapse(id, entries, now)
    False -> Ok(Unchanged)
  }
}

fn wake_occurrence(
  ground: Ground(o, k),
  draft: Draft(o),
) -> Result(Change(o), Refusal) {
  let now = draft.now
  let waiting = draft.occurrence
  let is_due = fn(at) { timestamp.compare(now, at) != order.Lt }
  case waiting.status {
    occurrence.Held(until:, ..) ->
      case is_due(until) {
        True -> Ok(grew(release(draft)))
        False -> Ok(Unchanged)
      }
    // Accepted, and its release not recorded yet: a turn's host has not
    // said what the tool did. The desk, which performs a release before it
    // appends, never stores this status.
    occurrence.Accepted(..) -> Ok(grew(release(draft)))
    occurrence.Recommended(_)
    | occurrence.Awaiting(_)
    | occurrence.WaitingForReturns ->
      case occurrence.has_lapsed(waiting, now) {
        True -> Ok(grew(add(draft, entry.Expired(ending.DeadlinePassed))))
        False -> {
          use <- bool.lazy_guard(
            option.is_some(occurrence.returned_at(waiting)),
            fn() { answer_returns(ground, draft) |> result.map(grew) },
          )
          let waited = waited_minutes(waiting, now)
          let #(passed, _) =
            list.partition(waiting.later, fn(step) { step.after <= waited })
          case first_decisive(waiting, passed), waiting.status {
            Ok(step), occurrence.Awaiting(eligible:) -> {
              let version = option.unwrap(waiting.policy_version, 0)
              let rest =
                list.filter(waiting.later, fn(later) {
                  later.after > step.after
                })
              let outcome = case step.outcome {
                // A point is consulted once: the step keeps the occurrence
                // waiting as it is.
                policy.Consult(point:) ->
                  case was_consulted(waiting, point) {
                    True -> policy.Ask(eligible)
                    False -> step.outcome
                  }
                outcome -> outcome
              }
              let outcome =
                unjudged_never_proceeds(
                  outcome,
                  occurrence.judgment_counts(waiting),
                  eligible,
                )
              Ok(
                grew(act_on(ground.point, draft, version, outcome, rest, None)),
              )
            }
            _, _ -> Ok(Unchanged)
          }
        }
      }
    _ -> Ok(Unchanged)
  }
}

/// Undecided, or accepted and held: nothing has been released.
fn is_supersedable(status: occurrence.Status(o)) -> Bool {
  occurrence.is_undecided(status)
  || case status {
    occurrence.Held(..) -> True
    _ -> False
  }
}

/// Of the steps whose time has passed, in order, the first that proceeds,
/// denies, consults a point not yet consulted, or asks for what the
/// approvals given so far already meet; when none does, the last. So a
/// wake-up delivered late reaches the outcome one delivered on time would
/// have.
///
/// On a bundle with an item that still needs a person, a step that
/// proceeds cannot proceed: applied, it would ask the eligibility that
/// stands and leave the bundle waiting (ADR 0078). So it decides nothing
/// here either, and a later step that denies is not skipped for it.
fn first_decisive(
  waiting: Occurrence(o),
  passed: List(policy.Step),
) -> Result(policy.Step, Nil) {
  let pending = occurrence.has_unjudged(waiting)
  list.find(passed, fn(step) {
    case step.outcome {
      policy.Proceed(..) -> !pending
      policy.Deny(..) -> True
      policy.Consult(point:) -> !was_consulted(waiting, point)
      policy.Ask(eligible) -> occurrence.is_met(waiting, eligible)
    }
  })
  |> result.lazy_or(fn() { list.last(passed) })
}

/// The desk's `wake` with its output type erased, so one job handler can
/// serve every point by name: `#(point name, handler)`. The handler
/// returns `None` when the job is done, and `Some(until)` when it arrived
/// early and must be delivered again at `until`. A store hands its wake-up
/// rows' ids as text; the adapter reads each as a key once, and a row
/// whose id is not one is a corrupt record.
pub fn waker(
  desk: Desk(o, k, tx),
) -> #(String, fn(tx, Key) -> Result(Option(Timestamp), Refusal)) {
  #(desk.point.name, fn(tx, id) {
    wake(desk, tx, id)
    |> result.map(fn(woken) {
      case woken {
        NotDue(until:) -> Some(until)
        Woken(_) | NothingDue | LapsedBefore(_) -> None
      }
    })
  })
}

/// What became of the release outside the database: performed with a
/// receipt, not performed, or not yet known. Report again when a lookup
/// settles an uncertain outcome; the latest report is the one that counts.
pub fn report(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
  effect effect: Effect,
) -> Result(Occurrence(o), Refusal) {
  run(desk, tx, id, Doing(Reporting(effect:))) |> result.try(begun)
}

/// The rules of `report`, on the loaded record.
fn reporting(draft: Draft(o), effect: Effect) -> Result(Draft(o), Refusal) {
  case draft.occurrence.status {
    occurrence.Released(..) -> Ok(add(draft, entry.Effected(effect:)))
    _ -> Error(NotReleased)
  }
}

/// What proved true later, about an occurrence that settled (released,
/// rejected, expired, withdrawn or refused). It is appended and changes no
/// verdict and no output. An occurrence that has not settled is refused
/// with `NotSettled`: there is nothing final yet to judge. Each call
/// appends one assessment; repeating it records the finding again.
pub fn assess(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
  finding assessment: Assessment(o),
) -> Result(Occurrence(o), Refusal) {
  run(desk, tx, id, Doing(Assessing(finding: assessment)))
  |> result.try(begun)
}

/// The rules of `assess`, on the loaded record.
fn assessing(
  draft: Draft(o),
  assessment: Assessment(o),
) -> Result(Draft(o), Refusal) {
  use Nil <- result.try(check(
    occurrence.is_settled(draft.occurrence.status),
    NotSettled,
  ))
  Ok(add(draft, entry.Assessed(assessment:)))
}

/// What a key's record holds: an occurrence, or a record that has not
/// begun (expected, holding failed attempts, or superseded or lapsed at
/// its own deadline before it began).
pub type Record(output) {
  Begun(occurrence: Occurrence(output))
  NotBegun(pending: occurrence.Pending)
}

/// The record under a key, whether or not it has begun. It writes
/// nothing. `UnknownOccurrence` when the key holds nothing of this point.
pub fn read_record(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: Key,
) -> Result(Record(o), Refusal) {
  use #(entries, _) <- result.try(
    fetch(desk, tx, key) |> result.map_error(by_id),
  )
  use record <- result.try(record_of(key, entries))
  case record {
    Begun(found) -> mine(desk.point, found) |> result.replace(record)
    NotBegun(_) -> Ok(record)
  }
}

/// The occurrence as the record holds it now. It writes nothing.
pub fn read(
  desk: Desk(o, k, tx),
  tx: tx,
  occurrence id: Key,
) -> Result(Occurrence(o), Refusal) {
  load(desk, tx, id) |> result.map(fn(draft) { draft.occurrence })
}

// -- A record's turn -----------------------------------------------------------------

/// One input to a decision record's turn (`turn`): what a desk verb is
/// given, for the verbs that act on one record of an ordinary point.
///
/// It may gain variants in a minor release; keep a `_` branch where a new
/// one needs no decision of yours.
pub type Input(output) {
  /// `expect`: a recommendation about the expectation's subject is
  /// expected under the key.
  Expecting(expectation: Expectation)
  /// `recommend_once`: the expectation and the recommendation together on
  /// a key that holds nothing; on an expected key, the key is expected
  /// again and its open try settled with the proposal.
  Recommending(expectation: Expectation, proposal: Proposal(output))
  /// `settle` of the key's next try: its number is one more than the
  /// failed attempts on the record, so it is always the fresh try of the
  /// rule table.
  Settling(outcome: Outcome(output))
  /// `open`: show the occurrence to the validator. A showing the record
  /// already holds writes nothing; its ticket is `showing`'s.
  Opening(by: Validator, latest: fn(Ref) -> String)
  /// `expand`, on the showing `ticket` names.
  Expanding(ticket: Ticket, by: Validator, read: String, result: Ref)
  /// `note`, on the showing `ticket` names.
  Noting(ticket: Ticket, by: Validator, note: String)
  /// A verdict (`with_verdict`), on the showing `ticket` names, through the surface
  /// `through` names (`""` for none).
  Deciding(
    ticket: Ticket,
    by: Validator,
    verdict: Verdict(output),
    through: String,
  )
  /// `review` of a sampled release, on the showing `ticket` names.
  Reviewing(
    ticket: Ticket,
    by: Validator,
    verdict: Verdict(output),
    through: String,
  )
  /// `withdraw` by the decider.
  Withdrawing(by: String)
  /// `withdraw_as`: the decider, or a holder of the point's `withdrawn_by`
  /// set.
  WithdrawingAs(by: Validator)
  /// `inform`: the consulted point `from` answered with these facts.
  Informing(from: String, facts: Facts)
  /// `wake`: a wake-up the host scheduled (`Schedule`) is due, or the host
  /// asks again.
  Waking
  /// What the gated tool said about the release owed (`Release`): the
  /// tool's name and the evidence it relied on, or why it stopped.
  ToolRan(tool: String, answer: Result(List(Ref), Stop))
  /// `report`: what became of the release outside.
  Reporting(effect: Effect)
  /// `assess`: what proved true later about a settled occurrence.
  Assessing(finding: Assessment(output))
}

/// What a turn leaves the host to do outside the record, in order. The
/// desk performs each of them in the verb's transaction: the release
/// before it appends the turn's entries, the others after.
///
/// It may gain variants in a minor release; keep a `_` branch where a new
/// one needs no decision of yours.
pub type Owed(output) {
  /// Hand the final output to the gated tool, at most once per
  /// `release.release_key` (one per record), then give the turn
  /// `ToolRan` with what it said. `by` accepted it; `parent` is what the
  /// occurrence hangs from.
  Release(release: ToRelease(output), by: Decider, parent: Option(Parent))
  /// Replace the record's pending wake-ups with these instants: give the
  /// turn `Waking` at each. An empty list cancels them.
  Schedule(wake_ups: List(Timestamp))
  /// The record settled with this turn: what follows a settled record can
  /// start, once.
  NoticeSettled
  /// The policy consults another point: ask it, and give its answer to
  /// the turn as `Informing`.
  Consult(consultation: Consultation(output))
}

/// What a turn did: the entries it added to the record, in order (store
/// them, or the state they fold to, as you like); the record they leave;
/// and what is owed outside it.
pub type Turned(output) {
  Turned(
    entries: List(Entry(output)),
    record: Record(output),
    effects: List(Owed(output)),
  )
}

/// One verb on one record, as a pure function (ADR 0103): the rules every
/// desk verb on one record runs, with no port, no clock and no store of
/// its own. The caller gives the point, the policy current now, the key
/// and every entry its record holds (`[]` for a key that holds nothing),
/// the time, and one input; the turn answers the entries to add and the
/// effects owed, or the refusal the desk verb would give. It invents no
/// id: the key is the caller's.
///
/// `at` is read as the desk reads its store's clock: in whole
/// milliseconds, and never earlier than the record's last entry.
///
/// The desk is a host of this function: it loads the record, reads the
/// clock, runs the turn, and performs what it owes in the caller's
/// transaction. Another host keeps the desk's guarantees itself. It
/// appends a turn's entries after the ones it gave, and gives each key's
/// turns one at a time, on the record as the last turn left it. It
/// performs `Release` at most once per release key and gives the tool's
/// answer back as `ToolRan`; until it does, the record stands `accepted`
/// (or held past its hold), a wake-up owes the release again, and nothing
/// else may be decided. Whether a refusal after a verdict keeps the
/// verdict is the host's choice of how to perform the release: stored
/// first, the verdict stays and `ToolRan` ends the record `refused`; the
/// desk performs the release before it stores anything, and rolls the
/// verdict back instead.
///
/// Superseding (`happened`), bundles and refused verdicts (`give`) stay with the desk. An occurrence a bundle handed
/// over is refused `ReservedParent`.
pub fn turn(
  point: Point(o, Ordinary),
  under policy: Policy,
  key key: Key,
  record entries: List(Entry(o)),
  at clock: Timestamp,
  doing input: Input(o),
) -> Result(Turned(o), Refusal) {
  let now = not_before(entries, whole_milliseconds(clock))
  let ground = Ground(point:, policy: fn() { Ok(policy) }, items: None)
  use Nil <- result.try(case entries, input {
    [first, ..], Expecting(..)
    | [first, ..], Recommending(..)
    | [first, ..], Settling(..)
    ->
      case point_of_event(first.event) {
        Ok(other) if other != point.name -> Error(KeyTaken(point: other))
        _ -> Ok(Nil)
      }
    _, _ -> Ok(Nil)
  })
  let act = Doing(input)
  use Nil <- result.try(admitted(point, act))
  // A delegate occurrence is the desk's own: its bundle hands it over,
  // and its release is the return to the bundle.
  use Nil <- result.try(case input, occurrence.fold(key, entries) {
    Expecting(..), _ | Recommending(..), _ | Settling(..), _ | Waking, _ ->
      Ok(Nil)
    _, Ok(found) if found.point == point.name ->
      case found.parent {
        Some(vocabulary.ParentBundle(id:)) -> Error(ReservedParent(bundle: id))
        _ -> Ok(Nil)
      }
    _, _ -> Ok(Nil)
  })
  use change <- result.try(stepping(ground, key, entries, now, act))
  turned_of(point, key, entries, change)
}

/// What a turn changed: nothing, or the record's entries now, with what
/// the rules owe.
type Change(o) {
  Unchanged
  Grew(after: List(Entry(o)), owed: List(Owing))
}

fn grew(draft: Draft(o)) -> Change(o) {
  Grew(after: draft.occurrence.entries, owed: draft.owed)
}

/// One change, then the next on the record it left.
fn then(first: Change(o), next: Change(o)) -> Change(o) {
  case first, next {
    _, Unchanged -> first
    Unchanged, _ -> next
    Grew(owed: before, ..), Grew(after:, owed:) ->
      Grew(after:, owed: list.append(before, owed))
  }
}

/// The point a record's first entry names.
fn point_of_event(event: Event(o)) -> Result(String, Nil) {
  case event {
    entry.Expected(point:, ..)
    | entry.AttemptFailed(point:, ..)
    | entry.Recommended(point:, ..) -> Ok(point)
    _ -> Error(Nil)
  }
}

/// What a validator gives on a showing: a verdict, or a hand-over of some
/// of a bundle's items. Each is kept as an entry of its own (`decided`,
/// `handed_over`), and a rejection hands nothing over. `reasons` checks a
/// bundle's item reasons on the loaded record, and `judged` holds the items
/// the validator judged; an output with no items has neither.
type Ruling(o) {
  Rules(
    verdict: Verdict(o),
    reasons: fn(Occurrence(o)) -> Result(List(#(Item, Reason)), Refusal),
    judged: List(entry.JudgedItem),
  )
  /// `first` and `rest` are the items handed over, each with its delegate
  /// point, and `list` is the bundle left on the record.
  HandsOver(
    list: Left(o),
    reasons: fn(Occurrence(o)) -> Result(List(#(Item, Reason)), Refusal),
    judged: List(entry.JudgedItem),
    first: #(String, String),
    rest: List(#(String, String)),
  )
}

/// The list a hand-over leaves: the one the card showed, or another.
type Left(o) {
  AsShown
  Changed(output: o)
}

/// What the rules of one record are given: a turn's input, or an act only
/// the desk gives, because it acts between records, carries what only a
/// bundle has, or names a try a turn has no use for.
type Act(o) {
  /// A turn's input, as `turn` takes it.
  Doing(input: Input(o))
  /// `recommend_once`'s first step: on a key that holds nothing, the
  /// expectation and the recommendation together; on any other, the
  /// expectation again (`Expecting`).
  RecommendingOnce(expectation: Expectation, proposal: Proposal(o))
  /// `attempt`: where the key's expectation stands; it writes only the
  /// expiry of a record whose deadline passed.
  Attempting
  /// `settle` of this try, fresh or stale (ADR 0094).
  Trying(attempt: Attempt, outcome: Outcome(o))
  /// What a validator gave on a showing.
  Judging(
    ticket: Ticket,
    by: Validator,
    surface: Option(Surface),
    ruling: Ruling(o),
  )
  /// A review on a showing, with a bundle's item reasons.
  Revising(
    ticket: Ticket,
    by: Validator,
    surface: Option(Surface),
    verdict: Verdict(o),
    reasons: fn(Occurrence(o)) -> Result(List(#(Item, Reason)), Refusal),
  )
  /// One of the subject's waiting records, as `happened` supersedes it.
  Superseding(event: String)
  /// A hand-over, recommended at its delegate point.
  Taking(hand_over: HandOver(o))
  /// A delegate's return, on its bundle's record.
  Returning(apply: fn(Draft(o)) -> Result(Draft(o), Refusal))
  /// A delegate occurrence its bundle no longer needs.
  Recalling(recall: Recall)
  /// A verdict the policy or the tool refused, after it was undone.
  RecordingRefusal(
    card: Card(o),
    verdict: Verdict(o),
    reason: String,
    denied_by: Option(Int),
  )
}

/// The checks an act passes before its record is read.
fn admitted(point: Point(o, k), act: Act(o)) -> Result(Nil, Refusal) {
  case act {
    Doing(Recommending(proposal:, ..)) | RecommendingOnce(proposal:, ..) ->
      own_proposal(proposal)
    Doing(Settling(outcome:)) -> outcome_checks(outcome)
    Trying(attempt:, outcome:) -> {
      use Nil <- result.try(check(
        attempt.point == point.name,
        UnknownOccurrence,
      ))
      outcome_checks(outcome)
    }
    Taking(hand_over:) ->
      check(
        point.name == hand_over.point,
        HandOverFailed(
          point: hand_over.point,
          reason: "the hand-over was given to the desk of " <> point.name,
        ),
      )
    _ -> Ok(Nil)
  }
}

/// Whether an act names its record by key, as a trigger or a hand-over
/// does, rather than by an occurrence's id: by id, another point's record
/// is simply not this desk's.
fn by_key(act: Act(o)) -> Bool {
  case act {
    Doing(Expecting(..))
    | Doing(Recommending(..))
    | Doing(Settling(..))
    | RecommendingOnce(..)
    | Attempting
    | Trying(..)
    | Taking(..) -> True
    _ -> False
  }
}

/// The rules of one record: one act, on the entries the record holds, at
/// `now`. `turn` runs it on a turn's input, and the desk on every act of
/// its verbs on one record.
fn stepping(
  ground: Ground(o, k),
  key: Key,
  entries: List(Entry(o)),
  now: Timestamp,
  act: Act(o),
) -> Result(Change(o), Refusal) {
  let point = ground.point
  // The acts on an occurrence load it.
  let loaded = fn() { drafted(point, now, occurrence.fold(key, entries)) }
  // A card on the showing a ticket names, as `resume` gives it back.
  let card = fn(draft: Draft(o), ticket: Ticket, by: Validator, surface) {
    use Nil <- result.try(check(ticket.occurrence == key, UnknownOccurrence))
    Ok(Card(
      occurrence: draft.occurrence,
      validator: by,
      seen: ticket.seen,
      allowed: point.verdicts,
      surface:,
    ))
  }
  case act {
    Doing(Expecting(expectation:)) ->
      expect_loaded(point, key, entries, now, expectation)
    RecommendingOnce(expectation:, proposal:) ->
      case entries {
        [] ->
          recommend_new(ground, key, expectation, proposal, now)
          |> result.map(grew)
        _ -> stepping(ground, key, entries, now, Doing(Expecting(expectation:)))
      }
    // The expectation, then the open try settled with the proposal.
    Doing(Recommending(expectation:, proposal:)) -> {
      let once = RecommendingOnce(expectation:, proposal:)
      use first <- result.try(stepping(ground, key, entries, now, once))
      let after = case first {
        Grew(after:, ..) -> after
        Unchanged -> entries
      }
      case record_of(key, after) |> result.map(standing_in(key, _)) {
        Ok(Open(taken)) -> {
          let trying = Trying(attempt: taken, outcome: Recommend(proposal))
          stepping(ground, key, after, now, trying)
          |> result.map(then(first, _))
        }
        _ -> Ok(first)
      }
    }
    Attempting -> attempting(point, key, entries, now)
    // The key's fresh try: one more than the failed attempts on the record.
    Doing(Settling(outcome:)) -> {
      let attempt = case occurrence.fold(key, entries) {
        Error(occurrence.NotYet(pending)) ->
          Attempt(
            point: point.name,
            key:,
            number: list.length(pending.attempts) + 1,
            recommend_by: pending.recommend_by,
          )
        _ -> Attempt(point: point.name, key:, number: 1, recommend_by: now)
      }
      stepping(ground, key, entries, now, Trying(attempt:, outcome:))
    }
    Trying(attempt:, outcome:) -> {
      settle_loaded(ground, key, entries, now, attempt, outcome)
    }
    Doing(Opening(by:, latest:)) -> {
      use draft <- result.try(loaded())
      opening(point, draft, by, latest)
    }
    Doing(Expanding(ticket:, by:, read:, result: captured)) -> {
      use draft <- result.try(loaded())
      use card <- result.try(card(draft, ticket, by, None))
      use Nil <- result.try(check(
        was_shown(draft.occurrence, by, card.seen),
        NeverShown,
      ))
      acting(draft, entry.Expanded(by: by.subject, read:, result: captured))
      |> result.map(grew)
    }
    Doing(Noting(ticket:, by:, note:)) -> {
      use draft <- result.try(loaded())
      use card <- result.try(card(draft, ticket, by, None))
      use Nil <- result.try(check(
        was_shown(draft.occurrence, by, card.seen),
        NeverShown,
      ))
      acting(draft, entry.Noted(by: by.subject, note:)) |> result.map(grew)
    }
    Doing(Deciding(ticket:, by:, verdict:, through:)) -> {
      let surface = vocabulary.surface(name: through)
      let judging = Judging(ticket:, by:, surface:, ruling: plain(verdict))
      stepping(ground, key, entries, now, judging)
    }
    Judging(ticket:, by:, surface:, ruling:) -> {
      use draft <- result.try(loaded())
      use card <- result.try(card(draft, ticket, by, surface))
      use given <- result.map(judge(ground, draft, card, ruling))
      case given, ruling {
        Stands(_), _ -> Unchanged
        Judged(draft:, hold:), Rules(..) ->
          grew(given_draft(point, draft, hold))
        Judged(draft:, hold:), HandsOver(first:, rest:, ..) ->
          given_draft(point, draft, hold)
          |> owe(OwesHandOver(to: [first, ..rest]))
          |> grew
      }
    }
    Doing(Reviewing(ticket:, by:, verdict:, through:)) -> {
      let surface = vocabulary.surface(name: through)
      let revising =
        Revising(ticket:, by:, surface:, verdict:, reasons: no_reasons)
      stepping(ground, key, entries, now, revising)
    }
    Revising(ticket:, by:, surface:, verdict:, reasons:) -> {
      use draft <- result.try(loaded())
      use card <- result.try(card(draft, ticket, by, surface))
      reviewing(point, draft, card, verdict, reasons) |> result.map(grew)
    }
    Doing(Withdrawing(by:)) -> {
      use draft <- result.try(loaded())
      withdrawing(draft, by, False) |> result.map(grew)
    }
    Doing(WithdrawingAs(by:)) -> {
      use draft <- result.try(loaded())
      withdrawing(draft, by.subject, entitled(point, by)) |> result.map(grew)
    }
    Doing(Informing(from:, facts:)) -> {
      use draft <- result.try(loaded())
      informing(ground, draft, from, facts) |> result.map(grew)
    }
    Doing(Waking) -> {
      wake_loaded(ground, key, entries, now)
    }
    Doing(ToolRan(tool:, answer:)) -> {
      use draft <- result.try(loaded())
      let due = case draft.occurrence.status {
        occurrence.Accepted(..) -> Ok(True)
        occurrence.Held(until:, ..) ->
          case timestamp.compare(now, until) {
            order.Lt -> Error(NotAwaiting)
            _ -> Ok(True)
          }
        // Its outcome is recorded already: the same answer again writes
        // nothing.
        occurrence.Released(..) | occurrence.Refused(..) -> Ok(False)
        _ -> Error(NotAwaiting)
      }
      use due <- result.try(due)
      case due {
        True -> ran(draft, tool, answer) |> result.map(grew)
        False -> Ok(Unchanged)
      }
    }
    Doing(Reporting(effect:)) -> {
      use draft <- result.try(loaded())
      reporting(draft, effect) |> result.map(grew)
    }
    Doing(Assessing(finding:)) -> {
      use draft <- result.try(loaded())
      assessing(draft, finding) |> result.map(grew)
    }
    Superseding(event:) -> superseding(point, key, entries, now, event)
    Taking(hand_over:) -> taking(ground, key, entries, now, hand_over)
    Returning(apply:) -> {
      use draft <- result.try(loaded())
      apply(draft) |> result.map(grew)
    }
    Recalling(recall:) -> {
      use draft <- result.map(loaded())
      recalling(draft, recall)
    }
    RecordingRefusal(card:, verdict:, reason:, denied_by:) -> {
      use draft <- result.try(loaded())
      recording_refusal(draft, card, verdict, reason, denied_by)
    }
  }
}

/// The turn a change makes of the entries it was given: the entries it
/// added, the record they leave and the effects owed outside it.
fn turned_of(
  point: Point(o, k),
  key: Key,
  entries: List(Entry(o)),
  change: Change(o),
) -> Result(Turned(o), Refusal) {
  case change {
    Unchanged -> {
      use record <- result.map(record_of(key, entries))
      Turned(entries: [], record:, effects: [])
    }
    Grew(after:, owed:) -> {
      use record <- result.map(record_of(key, after))
      Turned(
        entries: list.drop(after, list.length(entries)),
        record:,
        effects: owed_by(point, key, entries, record, owed),
      )
    }
  }
}

/// The record a list of entries folds to.
fn record_of(key: Key, entries: List(Entry(o))) -> Result(Record(o), Refusal) {
  case occurrence.fold(key, entries) {
    Ok(found) -> Ok(Begun(found))
    Error(occurrence.NotYet(pending)) -> Ok(NotBegun(pending))
    Error(occurrence.NoEntries) -> Error(UnknownOccurrence)
    Error(occurrence.NoRecommendation) -> Error(not_a_record())
  }
}

/// The effects a turn owes: the release, the wake-ups when they changed,
/// the settlement notice when the record settled now, and the
/// consultation, in that order, as the desk performs them.
fn owed_by(
  point: Point(o, k),
  key: Key,
  before: List(Entry(o)),
  after: Record(o),
  owed: List(Owing),
) -> List(Owed(o)) {
  let #(was_wakes, was_settled) = case record_of(key, before) {
    Ok(record) -> wakes_and_settled(record)
    Error(_) -> #([], False)
  }
  let #(wakes, settled) = wakes_and_settled(after)
  let release = case list.contains(owed, OwesRelease), after {
    True, Begun(current) ->
      case current.status {
        occurrence.Accepted(final:, by:) | occurrence.Held(final:, by:, ..) -> [
          Release(
            release: ToRelease(
              output: final,
              subject: current.subject,
              context: current.context,
              release_key: release_key_of(current.id),
            ),
            by:,
            parent: current.parent,
          ),
        ]
        _ -> []
      }
    _, _ -> []
  }
  let consults = case after {
    Begun(current) ->
      list.filter_map(owed, fn(owing) {
        case owing {
          OwesConsult(point: consulted) ->
            Ok(Consult(consultation(point, current, consulted)))
          _ -> Error(Nil)
        }
      })
    NotBegun(_) -> []
  }
  list.flatten([
    release,
    case wakes == was_wakes {
      True -> []
      False -> [Schedule(wakes)]
    },
    case settled && !was_settled {
      True -> [NoticeSettled]
      False -> []
    },
    consults,
  ])
}

fn wakes_and_settled(record: Record(o)) -> #(List(Timestamp), Bool) {
  case record {
    Begun(current) -> #(
      occurrence.wake_times(current),
      occurrence.is_settled(current.status),
    )
    NotBegun(pending) -> #(
      occurrence.pending_wake_times(pending),
      pending.ended != None,
    )
  }
}

// -- Inside ----------------------------------------------------------------------------

/// An occurrence with entries not yet appended, the time the verb runs at,
/// and what the rules left owed outside the record, in order.
type Draft(o) {
  Draft(occurrence: Occurrence(o), now: Timestamp, owed: List(Owing))
}

/// What the rules of one record leave to whoever runs them, beside the
/// entries: a turn returns each but a hand-over as an `Owed`, which the
/// desk performs in the verb's transaction; only a bundle point's rules
/// hand over, and only its desk performs that.
type Owing {
  /// The accepted output is to reach its gated tool.
  OwesRelease
  /// The policy consulted this point.
  OwesConsult(point: String)
  /// These items go to these delegate points, unless the occurrence settled.
  OwesHandOver(to: List(#(String, String)))
}

/// What the rules of one record read besides the record: the point, and
/// the policies, read only when a rule needs them. The desk reads them
/// through the caller's transaction; a turn is given the policy.
type Ground(o, k) {
  Ground(
    point: Point(o, k),
    policy: fn() -> Result(Policy, String),
    items: Option(fn() -> Result(ItemPolicy, String)),
  )
}

fn ground(desk: Desk(o, k, tx), tx: tx) -> Ground(o, k) {
  Ground(
    point: desk.point,
    policy: fn() { desk.policy(tx) },
    items: option.map(desk.items, fn(read) { fn() { read(tx) } }),
  )
}

/// Load and lock the record, decode it, then read the clock: the clock is
/// read after the lock, and never earlier than the last entry.
fn fetch(
  desk: Desk(o, k, tx),
  tx: tx,
  id: Key,
) -> Result(#(List(Entry(o)), Timestamp), Refusal) {
  use stored <- result.try(
    desk.port.load(tx, id) |> result.map_error(StoreFailed),
  )
  use Nil <- result.try(case stored {
    [first, ..] ->
      case entry.point_of(first) {
        Ok(point) if point != desk.point.name -> Error(KeyTaken(point:))
        _ -> Ok(Nil)
      }
    [] -> Ok(Nil)
  })
  use entries <- result.try(
    list.try_map(stored, entry.from_stored(_, desk.point.output))
    |> result.map_error(Unreadable),
  )
  use clock <- result.try(clock(desk, tx))
  Ok(#(entries, not_before(entries, clock)))
}

/// The time a verb runs at: the clock, or the last entry's time when the
/// clock is behind it, so entries are stored in time order.
fn not_before(entries: List(Entry(o)), clock: Timestamp) -> Timestamp {
  case list.last(entries) {
    Ok(last) ->
      case timestamp.compare(clock, last.at) {
        order.Lt -> last.at
        _ -> clock
      }
    Error(Nil) -> clock
  }
}

/// The store's clock in whole milliseconds, the resolution of every stored
/// time. The desk reduces it here, so an adapter with a finer clock cannot
/// store a time a wake-up or a head would not match exactly.
fn clock(desk: Desk(o, k, tx), tx: tx) -> Result(Timestamp, Refusal) {
  desk.port.now(tx)
  |> result.map(whole_milliseconds)
  |> result.map_error(StoreFailed)
}

/// A time in whole milliseconds, rounded down: the resolution of every
/// time the desk stores, schedules or puts on a head.
fn whole_milliseconds(at: Timestamp) -> Timestamp {
  at |> wire.milliseconds |> wire.from_milliseconds
}

fn load(desk: Desk(o, k, tx), tx: tx, id: Key) -> Result(Draft(o), Refusal) {
  use #(entries, now) <- result.try(
    fetch(desk, tx, id) |> result.map_error(by_id),
  )
  drafted(desk.point, now, occurrence.fold(id, entries))
}

/// By id, another point's occurrence is simply not this desk's.
fn by_id(refusal: Refusal) -> Refusal {
  case refusal {
    KeyTaken(_) -> UnknownOccurrence
    _ -> refusal
  }
}

/// The draft of entries already fetched and folded, so a verb that read
/// them for another reason does not read them through the port again.
fn drafted(
  point: Point(o, k),
  now: Timestamp,
  folded: Result(Occurrence(o), occurrence.NotBegun),
) -> Result(Draft(o), Refusal) {
  case folded {
    Ok(found) -> {
      use found <- result.map(mine(point, found))
      Draft(occurrence: found, now:, owed: [])
    }
    Error(occurrence.NoEntries) -> Error(UnknownOccurrence)
    Error(occurrence.NotYet(pending)) ->
      case pending.point == point.name {
        False -> Error(UnknownOccurrence)
        True -> {
          use Nil <- result.try(still_open(pending, now))
          Error(NotRecommended(attempts: pending.attempts))
        }
      }
    Error(occurrence.NoRecommendation) -> Error(not_a_record())
  }
}

/// An occurrence of another point is not this desk's, even when the two
/// points' outputs share a codec.
fn mine(
  point: Point(o, k),
  found: Occurrence(o),
) -> Result(Occurrence(o), Refusal) {
  case found.point == point.name {
    True -> Ok(found)
    False -> Error(UnknownOccurrence)
  }
}

fn not_a_record() -> Refusal {
  Unreadable("the entries do not begin with a recommendation")
}

fn add(draft: Draft(o), event: Event(o)) -> Draft(o) {
  let seq = list.length(draft.occurrence.entries) + 1
  Draft(
    ..draft,
    occurrence: occurrence.apply(
      draft.occurrence,
      entry.Entry(seq:, at: draft.now, event:),
    ),
  )
}

fn owe(draft: Draft(o), owing: Owing) -> Draft(o) {
  Draft(..draft, owed: list.append(draft.owed, [owing]))
}

fn encode(
  entries: List(Entry(o)),
  output: Codec(o),
) -> Result(List(store.Stored), Refusal) {
  list.try_map(entries, entry.to_stored(_, output))
  |> result.map_error(Unencodable)
}

// -- The desk as the host of a turn ----------------------------------------------

/// What the desk did with one act on one record: the record as it stands
/// after the effects (a consulted point or a delegate may write to it in
/// the same transaction), whether the act changed anything, and the time
/// it ran at.
type Ran(o) {
  Ran(record: Record(o), moved: Bool, now: Timestamp)
}

/// The occurrence a record holds: every act on an occurrence leaves one.
fn begun(ran: Ran(o)) -> Result(Occurrence(o), Refusal) {
  case ran.record {
    Begun(found) -> Ok(found)
    NotBegun(_) -> Error(not_a_record())
  }
}

/// The desk as the host of one record's turn: load and lock the record,
/// read the clock, run the act (`stepping`, which `turn` runs too), and
/// perform what it owes in the caller's transaction (`perform`).
///
/// How the desk performs a release is its own choice, the same for every
/// verb: it runs the gated tool before it appends anything, gives the
/// rules its answer (`ToolRan`), and appends the verdict and the release
/// together, so it never stores `accepted`. A refusal of a verdict a
/// validator gave (`Judging`) rolls the verdict back instead
/// (`ToolRefused`): the desk fails the call before it writes.
fn run(
  desk: Desk(o, k, tx),
  tx: tx,
  key: Key,
  act: Act(o),
) -> Result(Ran(o), Refusal) {
  use ready <- result.try(prepare(desk, tx, key, act))
  carry_out(desk, tx, key, ready)
}

/// An act that was not refused, with nothing appended yet.
type Ready(o) {
  Ready(
    turned: Turned(o),
    hand_overs: List(List(#(String, String))),
    moved: Bool,
    now: Timestamp,
  )
}

/// The first half of `run`, up to the append: a refusal here appended
/// nothing. An act that owes a release runs the gated tool here, so the tool
/// may have written rows of its own. Superseding never owes one.
fn prepare(
  desk: Desk(o, k, tx),
  tx: tx,
  key: Key,
  act: Act(o),
) -> Result(Ready(o), Refusal) {
  use Nil <- result.try(admitted(desk.point, act))
  use #(entries, now) <- result.try(case by_key(act) {
    True -> fetch(desk, tx, key)
    False -> fetch(desk, tx, key) |> result.map_error(by_id)
  })
  let ground = ground(desk, tx)
  use change <- result.try(stepping(ground, key, entries, now, act))
  use turned <- result.try(turned_of(desk.point, key, entries, change))
  use change <- result.try(
    case
      list.find_map(turned.effects, fn(owed) {
        case owed {
          Release(..) -> Ok(owed)
          _ -> Error(Nil)
        }
      })
    {
      Ok(Release(release:, by:, parent:)) -> {
        use #(tool, answer) <- result.try(perform_release(
          desk,
          tx,
          key,
          release,
          by,
          parent,
        ))
        use Nil <- result.try(case answer, act {
          Error(Refuse(reason:)), Judging(..) -> Error(ToolRefused(reason:))
          _, _ -> Ok(Nil)
        })
        let #(after, owed) = case change {
          Grew(after:, owed:) -> #(after, owed)
          Unchanged -> #(entries, [])
        }
        let first =
          Grew(after:, owed: list.filter(owed, fn(o) { o != OwesRelease }))
        stepping(ground, key, after, now, Doing(ToolRan(tool:, answer:)))
        |> result.map(then(first, _))
      }
      _ -> Ok(change)
    },
  )
  use turned <- result.map(turned_of(desk.point, key, entries, change))
  let hand_overs = case change {
    Grew(owed:, ..) ->
      list.filter_map(owed, fn(owing) {
        case owing {
          OwesHandOver(to:) -> Ok(to)
          _ -> Error(Nil)
        }
      })
    Unchanged -> []
  }
  Ready(turned:, hand_overs:, moved: change != Unchanged, now:)
}

/// The second half of `run`: append, and perform what is owed. A refusal
/// here can leave part of the act in the transaction, so the verb must
/// refuse with it: only the caller's rollback takes that part back.
fn carry_out(
  desk: Desk(o, k, tx),
  tx: tx,
  key: Key,
  ready: Ready(o),
) -> Result(Ran(o), Refusal) {
  let Ready(turned:, hand_overs:, moved:, now:) = ready
  use record <- result.map(perform(desk, tx, key, turned, hand_overs))
  Ran(record:, moved:, now:)
}

/// Perform a turn in the caller's transaction: append its entries under
/// the record's new head, then each effect in order (the release was
/// performed before the append), then hand items over. A consultation and
/// a hand-over read the record again, since either may write to it in this
/// same transaction.
fn perform(
  desk: Desk(o, k, tx),
  tx: tx,
  key: Key,
  turned: Turned(o),
  hand_overs: List(List(#(String, String))),
) -> Result(Record(o), Refusal) {
  let port = desk.port
  let name = desk.point.name
  use stored <- result.try(encode(turned.entries, desk.point.output))
  use Nil <- result.try(case stored {
    [] -> Ok(Nil)
    _ ->
      port.append(tx, key, head_of(turned.record), stored)
      |> result.map_error(StoreFailed)
  })
  use record <- result.try(
    list.try_fold(turned.effects, turned.record, fn(record, owed) {
      case owed {
        Release(..) -> Ok(record)
        Schedule(wake_ups:) ->
          port.schedule(tx, name, key, wake_ups)
          |> result.map_error(StoreFailed)
          |> result.replace(record)
        NoticeSettled -> {
          use Nil <- result.try(
            port.settled(tx, name, key) |> result.map_error(StoreFailed),
          )
          case record {
            Begun(current) -> settling(desk, tx, current)
            NotBegun(_) -> Ok(Nil)
          }
          |> result.replace(record)
        }
        Consult(consultation:) -> {
          use Nil <- result.try(
            desk.consult(tx, consultation)
            |> result.map_error(ConsultFailed(
              point: consultation.point,
              reason: _,
            )),
          )
          read(desk, tx, key) |> result.map(Begun)
        }
      }
    }),
  )
  list.try_fold(hand_overs, record, fn(record, to) {
    case record {
      Begun(current) ->
        case occurrence.is_settled(current.status) {
          True -> Ok(record)
          False -> hand_each(desk, tx, current, to) |> result.map(Begun)
        }
      NotBegun(_) -> Ok(record)
    }
  })
}

/// The head a store keeps beside a record.
fn head_of(record: Record(o)) -> store.Head {
  case record {
    Begun(current) -> occurrence.head(current)
    NotBegun(pending) -> occurrence.pending_head(pending)
  }
}

/// What a consulted point is asked about this occurrence: the
/// recommendation the policy judges (`judged`).
fn consultation(
  point: Point(o, k),
  current: Occurrence(o),
  consulted: String,
) -> Consultation(o) {
  Consultation(
    point: consulted,
    occurrence: current.id,
    subject: current.subject,
    context: current.context,
    recommendation: judged(point, current),
  )
}

/// A handler's failure as the verb's refusal. A refusal of the nested verb
/// is about another record, and `disposition` speaks about the verb's own,
/// so it becomes `failed`, with its description as the reason. One keeps its
/// meaning: `Redeliver`, since trying again is the right answer whichever
/// record was busy.
fn handler_refusal(
  failure: HandlerFailure,
  failed: fn(String) -> Refusal,
) -> Refusal {
  case failure {
    ApplicationFailed(reason) -> failed(reason)
    // `take` refused the hand-over itself, and no other record: it is
    // already this verb's failure, and is not described twice.
    DeskRefused(HandOverFailed(reason:, ..)) -> failed(reason)
    DeskRefused(refusal) ->
      case disposition(refusal) {
        Redeliver -> refusal
        Backoff | SetAside | Drop -> failed(describe(refusal))
      }
  }
}

/// What an occurrence that settles now owes others (ADR 0078): a bundle
/// recalls each item still out with a delegate point, and a delegate
/// occurrence returns its result to its bundle. Both in the same
/// transaction, after the entries are appended.
fn settling(
  desk: Desk(o, k, tx),
  tx: tx,
  current: Occurrence(o),
) -> Result(Nil, Refusal) {
  use Nil <- result.try(
    list.try_each(occurrence.outstanding(current), fn(pair) {
      desk.recall(
        tx,
        Recall(
          bundle: current.id,
          point: pair.1,
          key: delegate_key(
            current.id,
            pair.0,
            occurrence.hand_overs(current, pair.0),
          ),
        ),
      )
      |> result.map_error(
        handler_refusal(_, RecallFailed(point: pair.1, reason: _)),
      )
    }),
  )
  case desk.returning {
    Some(returning) ->
      case returning(tx, current) {
        // The bundle settled meanwhile, or no longer waits for this
        // hand-over: the return is moot, and the delegate still settles.
        Error(DeskRefused(NotHandedOver(_))) -> Ok(Nil)
        Error(failure) -> Error(handler_refusal(failure, ReturnFailed))
        Ok(Nil) -> Ok(Nil)
      }
    None -> Ok(Nil)
  }
}

fn waited_minutes(current: Occurrence(o), now: Timestamp) -> Int {
  let #(seconds, _) =
    timestamp.difference(occurrence.recommended_at(current), now)
    |> duration.to_seconds_and_nanoseconds
  seconds / 60
}

/// Read the policy over everything it may read, and act on its answer.
fn run_policy(
  ground: Ground(o, k),
  draft: Draft(o),
) -> Result(Draft(o), Refusal) {
  let point = ground.point
  let current = draft.occurrence
  use published <- result.try(ground.policy() |> result.map_error(NoPolicy))
  use Nil <- result.try(
    publishable(point, published) |> result.map_error(Unpublishable),
  )
  use pre <- result.try(prejudge(ground, current))
  // At its first answer a pre-judged bundle is read as it would be
  // released, without the items just pre-denied, with the judgment counts
  // of the pre-judgments. Every later answer reads the recommendation the
  // policy judges (`judged`), which is also what a consulted point was
  // sent: on an ordinary point the recommendation as it came, whatever a
  // correction that still waits made of the output.
  let #(judging, counts) = case pre {
    Some(pre) -> #(
      vocabulary.Recommendation(
        ..current.recommendation,
        output: result.unwrap(pre.standing, current.recommendation.output),
      ),
      occurrence.counts_of(
        list.map(pre.items, fn(pair) { #(pair.0, occurrence.PreJudged(pair.1)) }),
      ),
    )
    None -> #(judged(point, current), occurrence.judgment_counts(current))
  }
  let facts =
    facts_of(point, current, judging)
    |> list.append(count_facts(point, counts))
  let #(outcome, later) =
    policy.timeline(
      published,
      current.recommendation.by,
      facts,
      waited: waited_minutes(current, draft.now),
    )
  // A policy that would consult the same point twice asks its default.
  let #(outcome, later) = case outcome {
    policy.Consult(point:) ->
      case was_consulted(current, point) {
        True -> #(policy.Ask(policy.otherwise(published)), [])
        False -> #(outcome, [])
      }
    _ -> #(outcome, later)
  }
  let outcome =
    unjudged_never_proceeds(outcome, counts, policy.otherwise(published))
  // Every item denied, by the item policy now or by the delegates since: a
  // bundle is never empty, so the list still names them, and nothing can
  // proceed. A return rejects such a list at the bundle's wake-up; this is
  // the same rule where a consulted point's answer asks the policy first.
  let #(outcome, later) = case pre, every_item_rejected(point, current) {
    Some(Prejudged(standing: Error(Nil), ..)), _ | _, True -> #(
      policy.Deny(vocabulary.Reason(every_item_denied, None)),
      [],
    )
    _, False -> #(outcome, later)
  }
  let acted =
    act_on(point, draft, policy.version(published), outcome, later, pre)
  // The items the item policy hands over go to their delegate points once
  // the answer is recorded, unless it rejected the bundle.
  case pre {
    Some(pre) ->
      owe(
        acted,
        OwesHandOver(
          to: list.filter_map(pre.items, fn(pair) {
            case pair.1 {
              item_policy.HandTo(point:) -> Ok(#(pair.0, point))
              _ -> Error(Nil)
            }
          }),
        ),
      )
    None -> acted
  }
  |> Ok
}

/// The category of the denial a bundle gets when the item policy denied
/// every item: nothing is left to release.
pub const every_item_denied = "every_item_denied"

/// The pre-judgments of a bundle's commands, at its first answer.
type Prejudged(o) {
  Prejudged(
    items: List(#(String, item_policy.Answer)),
    version: Int,
    /// The list as it would be released, or `Error` when every item was
    /// denied.
    standing: Result(o, Nil),
  )
}

/// The item policy's pre-judgment of each command, when the desk reads an
/// item policy and the occurrence has none yet: only the first answer
/// pre-judges.
fn prejudge(
  ground: Ground(o, k),
  current: Occurrence(o),
) -> Result(Option(Prejudged(o)), Refusal) {
  // Only the first answer pre-judges.
  let already =
    list.any(current.entries, fn(entry) {
      case entry.event {
        entry.PolicyApplied(..) -> True
        _ -> False
      }
    })
  case ground.items, ground.point.after_correction, already {
    Some(read), AsksAgain(items: ops), False -> {
      use items <- result.try(read() |> result.map_error(NoPolicy))
      use Nil <- result.try(
        item_publishable(ground.point, items)
        |> result.map_error(Unpublishable),
      )
      let output = current.recommendation.output
      let answers =
        list.map(ops.names(output), fn(name) {
          #(
            name,
            item_policy.evaluate(
              items,
              current.recommendation.by,
              item_facts(ground.point, output, name),
            ),
          )
        })
      let denied =
        list.filter_map(answers, fn(pair) {
          case pair.1 {
            item_policy.PreDeny(_) -> Ok(pair.0)
            _ -> Error(Nil)
          }
        })
      Ok(
        Some(Prejudged(
          items: answers,
          version: item_policy.version(items),
          standing: ops.without(output, denied),
        )),
      )
    }
    _, _, _ -> Ok(None)
  }
}

/// The judgment counts as facts, on a bundle point.
fn count_facts(point: Point(o, k), counts: occurrence.JudgmentCounts) -> Facts {
  case point.after_correction {
    AsksAgain(_) ->
      list.map(
        [
          #(fact.pending(), counts.pending),
          #(fact.pre_approved(), counts.pre_approved),
          #(fact.approved_by_person(), counts.approved_by_person),
          #(fact.pre_denied(), counts.pre_denied),
          #(fact.denied_by_person(), counts.denied_by_person),
          #(fact.handed_over(), counts.handed_over),
          #(fact.overridden(), counts.overridden),
        ],
        fn(pair) {
          #(fact.name(pair.0), fact.wrap(pair.0, int.to_float(pair.1)))
        },
      )
    KeepsTheAnswer -> []
  }
}

/// While an item still needs a person, a proceeding answer asks `ask`
/// instead, as an unknown condition does (ADR 0078).
fn unjudged_never_proceeds(
  outcome: policy.Outcome,
  counts: occurrence.JudgmentCounts,
  ask: Eligible,
) -> policy.Outcome {
  case outcome, counts.pending > 0 {
    policy.Proceed(..), True -> policy.Ask(ask)
    _, _ -> outcome
  }
}

/// Act on one answer of the policy, the first or a later one: record it
/// with the version that gave it, then release or hold when it proceeds,
/// wait when it asks, and ask the consulted point when it consults. A
/// consulting answer drops the later steps: when the consulted point
/// answers, the policy is read again.
fn act_on(
  point: Point(o, k),
  draft: Draft(o),
  version: Int,
  outcome: policy.Outcome,
  later: List(policy.Step),
  pre: Option(Prejudged(o)),
) -> Draft(o) {
  let id = draft.occurrence.id
  let #(items, item_version, standing) = case pre {
    Some(pre) -> #(
      pre.items,
      Some(pre.version),
      option.from_result(pre.standing),
    )
    None -> #([], None, None)
  }
  let applied = fn(sampled, later) {
    add(
      draft,
      entry.PolicyApplied(
        version:,
        outcome:,
        sampled:,
        later:,
        items:,
        item_version:,
        standing:,
        deny_asks: None,
      ),
    )
  }
  case outcome {
    policy.Proceed(sample:, hold:) -> {
      let draft = applied(is_sampled(sample, id), [])
      // While an item is out nothing is accepted: no hold, no release.
      case draft.occurrence.status {
        occurrence.Accepted(..) -> accept(point, draft, hold)
        _ -> applied(False, [])
      }
    }
    policy.Ask(_) -> {
      let draft = applied(False, later)
      case draft.occurrence.status {
        // The approvals given so far already meet what it now asks.
        occurrence.Accepted(..) -> accept(point, draft, None)
        _ -> draft
      }
    }
    // The fold rejects it by the policy; nothing is released.
    policy.Deny(..) -> applied(False, [])
    // The consulted point may inform this occurrence in the same
    // transaction, so the entries are appended before it is asked.
    policy.Consult(point:) -> owe(applied(False, []), OwesConsult(point:))
  }
}

/// The facts the policy reads now: the facts of the recommendation it
/// judges (`judged`) and the answers consulted points gave about it. On a
/// bundle point whose list a verdict corrected, only the answers informed
/// after the last correction are read: an earlier answer describes a list
/// that no longer stands, so a rule that needs it finds it unknown and
/// consults or asks the default. On any other occurrence, every answer.
fn standing_facts(point: Point(o, k), current: Occurrence(o)) -> Facts {
  facts_of(point, current, judged(point, current))
}

/// The facts of `judging`, a recommendation the policy judges on this
/// occurrence, with the answers of consulted points that still describe it.
fn facts_of(
  point: Point(o, k),
  current: Occurrence(o),
  judging: vocabulary.Recommendation(o),
) -> Facts {
  let informed = case point.after_correction, last_correction(current) {
    AsksAgain(_), Some(corrected) ->
      list.flat_map(current.entries, fn(entry) {
        case entry.event {
          entry.Informed(facts:, ..) if entry.seq > corrected -> facts
          _ -> []
        }
      })
    AsksAgain(_), None | KeepsTheAnswer, _ -> current.informed
  }
  policy_facts(point, judging, informed:)
}

/// The recommendation the policy and a consulted point judge. On a bundle
/// point whose list a verdict corrected, it is the standing list with no
/// signals: the recommender's signals describe the list it recommended,
/// not the one that would be released. On any other occurrence, the
/// recommendation as it came.
fn judged(
  point: Point(o, k),
  current: Occurrence(o),
) -> vocabulary.Recommendation(o) {
  case point.after_correction, last_correction(current) {
    AsksAgain(_), Some(_) ->
      vocabulary.Recommendation(
        ..current.recommendation,
        output: occurrence.standing(current).0,
        signals: [],
      )
    // No person changed the list: it stands as recommended, without the
    // items the item policy pre-denied, and the signals still describe it.
    AsksAgain(_), None ->
      vocabulary.Recommendation(
        ..current.recommendation,
        output: occurrence.standing(current).0,
      )
    KeepsTheAnswer, _ -> current.recommendation
  }
}

/// The sequence number of the last act that changed the output while the
/// occurrence waited: a correcting verdict, or on a bundle an operator's
/// hand-over act or a delegate's return that left another list. `None`
/// when the recommended output stands, with or without the items an item
/// policy pre-denied.
fn last_correction(current: Occurrence(o)) -> Option(Int) {
  let #(last, _) =
    list.fold(
      current.entries,
      #(None, current.recommendation.output),
      fn(so_far, entry) {
        let #(last, stood) = so_far
        case entry.event {
          entry.Decided(verdict: Correct(output:, ..), ..) -> #(
            Some(entry.seq),
            output,
          )
          entry.PolicyApplied(standing: Some(list), ..) -> #(last, list)
          entry.HandedOver(standing:, ..) | entry.Returned(standing:, ..) ->
            case standing == stood {
              True -> so_far
              False -> #(Some(entry.seq), standing)
            }
          _ -> so_far
        }
      },
    )
  last
}

fn was_consulted(current: Occurrence(o), point: String) -> Bool {
  list.any(current.entries, fn(entry) {
    case entry.event {
      entry.PolicyApplied(outcome: policy.Consult(point: consulted), ..) ->
        consulted == point
      _ -> False
    }
  })
}

/// An accepted output is held when the point has a hold, and released
/// otherwise.
/// `policy_hold` is the hold of the `Proceed` that accepted it, which
/// takes the place of the point's `with_hold` for that acceptance.
fn accept(
  point: Point(o, k),
  draft: Draft(o),
  policy_hold: Option(Duration),
) -> Draft(o) {
  let hold = case policy_hold {
    Some(hold) -> Some(hold)
    None -> point.hold
  }
  case hold {
    Some(hold) -> add(draft, entry.Held(until: timestamp.add(draft.now, hold)))
    None -> release(draft)
  }
}

/// The release of an accepted or held output. A delegate occurrence's
/// release is the return to its bundle, recorded here: the command reaches
/// a gated tool once, with the bundle's list, so no guard, check or
/// executor runs for it (ADR 0078). Any other is owed: the gated tool
/// runs outside the rules, and what it said comes back through `ran`.
fn release(draft: Draft(o)) -> Draft(o) {
  let current = draft.occurrence
  case current.status {
    occurrence.Accepted(..) | occurrence.Held(..) ->
      case is_delegate(current) {
        True ->
          add(
            draft,
            entry.Released(
              key: release_key_of(current.id),
              tool: return_tool,
              relied: [],
            ),
          )
        False -> owe(draft, OwesRelease)
      }
    _ -> draft
  }
}

/// The idempotency key of a record's release: one per record, so a
/// provider or a host can tell a second performance of it.
fn release_key_of(id: Key) -> String {
  "release:" <> keys.to_string(id)
}

/// What the gated tool said about the owed release, recorded: `Ok` with
/// the evidence it relied on is the release; `Unsure` and `Contended`
/// record nothing, so it is tried again; a `Refuse` ends the occurrence
/// `Refused`.
fn ran(
  draft: Draft(o),
  tool: String,
  answer: Result(List(Ref), Stop),
) -> Result(Draft(o), Refusal) {
  let draft =
    Draft(..draft, owed: list.filter(draft.owed, fn(o) { o != OwesRelease }))
  let key = release_key_of(draft.occurrence.id)
  case answer {
    Ok(relied) -> Ok(add(draft, entry.Released(key:, tool:, relied:)))
    Error(Unsure(reason:)) -> Error(ToolUnsure(reason:))
    Error(vocabulary.Contended(detail:)) ->
      Error(StoreFailed(store.Contended(detail:)))
    Error(Refuse(reason:)) -> Ok(add(draft, entry.Refused(reason:)))
  }
}

/// Perform an owed release (`Release`): check the guard against the
/// current world, then the release check, and hand the executor the
/// released output, all in the caller's transaction and inside a
/// savepoint. It answers the tool's name and what it said.
fn perform_release(
  desk: Desk(o, k, tx),
  tx: tx,
  key: Key,
  release: ToRelease(o),
  by: Decider,
  parent: Option(Parent),
) -> Result(#(String, Result(List(Ref), Stop)), Refusal) {
  let tool = desk.tool(release.output)
  store.atomically(desk.port, tx, fn(tx) {
    use relied <- result.try(tool.guard(tx, release.subject))
    use checked <- result.try(desk.check(tx, release))
    // Built for this release attempt only, after the guard and the check
    // allowed it, and handed to the executor alone.
    let released =
      Released(
        occurrence: key,
        key: release.release_key,
        subject: release.subject,
        parent:,
        by:,
        output: release.output,
        context: release.context,
      )
    tool.execute(tx, released)
    |> result.replace(list.append(relied, checked))
  })
  |> result.map_error(StoreFailed)
  |> result.map(fn(answer) { #(tool.name, answer) })
}

/// Admitted by the eligibility, and not already an approver of the output
/// that stands: each validator gives one verdict per standing output.
fn is_eligible(
  eligible: Eligible,
  validator: Validator,
  current: Occurrence(o),
) -> Bool {
  occurrence.admits(current, eligible, validator.subject, validator.holds)
  && !list.contains(occurrence.standing(current).1, validator.subject)
}

fn allowed_verdict(
  point: Point(o, k),
  current: Occurrence(o),
  validator: Validator,
  verdict: Verdict(o),
) -> Result(Nil, Refusal) {
  case verdict, point.verdicts {
    Approve, _ -> Ok(Nil)
    Correct(..), ApproveOrReject -> Error(VerdictNotAllowed)
    Reject(reason:), _ | Correct(reason:, ..), _ ->
      reason_given(current, validator, reason)
  }
}

/// A reason names a category, and one on missing context comes with a note
/// of the validator's.
fn reason_given(
  current: Occurrence(o),
  validator: Validator,
  reason: Reason,
) -> Result(Nil, Refusal) {
  case string.trim(reason.category) {
    "" -> Error(ReasonRequired)
    category if category == missing_context ->
      check(
        list.any(occurrence.notes(current), fn(note) {
          note.0 == validator.subject
        }),
        NoteRequired,
      )
    _ -> Ok(Nil)
  }
}

fn is_sampled(sample: Sample, id: Key) -> Bool {
  policy.is_sampled(sample, keys.to_string(id))
}

fn check(holds: Bool, otherwise: Refusal) -> Result(Nil, Refusal) {
  case holds {
    True -> Ok(Nil)
    False -> Error(otherwise)
  }
}
