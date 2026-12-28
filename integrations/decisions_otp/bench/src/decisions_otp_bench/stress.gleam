//// The race and crash scenarios of conditions A and B, written once
//// against any store. `decisions_otp` runs them against its in-memory
//// store; a database adapter runs the very same scenarios against its
//// database by building a `Target` and calling `run`.
////
//// A race starts every process at a gate and releases them in shuffled
//// order (`race`). A crash is `process.kill` at a named point
//// (`KillPoint`). Every scenario ends with `decisions/testing.check`
//// (invariants I1 to I9) over the points it used.
////
//// | Scenario | What it shows |
//// | --- | --- |
//// | A1 | forty verdicts, eight wake-ups and a superseding event on one occurrence: one verdict stands, the tool runs at most once, every loser gets a typed refusal |
//// | A2 | sixteen validators drain a queue: each occurrence is decided once and nobody blocks |
//// | A3 | a withdrawal, a wake-up and the clock passing the hold race: each trial ends withdrawn with no send or released with one, and both endings occur |
//// | A4 | one occurrence released, one rejected, one withdrawn and one superseded, each by its own steps, then a random walk of eight processes over fifty occurrences, those four among them: the four keep their endings, every invariant holds, and every earlier record is a prefix of the later |
//// | held superseded | a held occurrence whose hold has ended, raced by its wake-up and a superseding event: each trial ends released (the wake-up came first) or superseded with nothing released, never both |
//// | admissions | eight transactions about one subject, each `happened` then `expect` of its own key, all open before any commits: the subject lock orders them, so exactly one key is left pending, every other key was superseded before it began, and the lock's id holds nothing |
//// | expect | a key expected with `decisions.expect`, raced by a slow model's recommendation and a superseding event: never a stale occurrence left waiting; the same sequence without `expect` leaves one, which is why the verb exists |
//// | one key | concurrent `recommend_once` on one key, for twenty keys: one occurrence and one effect each |
//// | clauses | a load of an absent or present id waits for the transaction that holds it (seen positively: the load returns after the holder is let go); uncommitted writes, wake-ups and notices are invisible, and a commit appears to a racing reader all at once; a process killed inside a transaction or a savepoint leaves nothing and releases its lock; concurrent `happened` and `decide` do not deadlock; wake-ups and notices survive a store restart, and so does every commit acknowledged while four processes commit through the restart; `now` is the wall clock at the moment of the call, so a transaction that stays open sees time move; `schedule` leaves alone a wake-up a delivery already took |
//// | B1 | a worker killed during the model, and after the commit before acknowledging: one occurrence per trigger |
//// | B2 | a process killed inside the verdict after the tool wrote: no write, the occurrence still waits, a second verdict succeeds once |
//// | B4 | the runtime killed with holds pending and started again after they ended: each released once |
//// | B5 | a random child of the runtime killed every 50 ms while occurrences move; the triggers arrive in waves paced by the kills, so at least five children die while work is in flight at any load: all settle |
//// | B6 | a record that no longer decodes is set aside at once; a settlement handler and a trigger that always fail are set aside after three attempts, the trigger's expectation abandoned with the reason; the jobs behind them are delivered |
//// | B7 | a model that raises and one that hangs: a typed failure within the deadline, on the record |
//// | own deadline | four keys expected with one deadline of their own, the store restarted before it: each expires once at the deadline, a late recommendation is recorded expired, a late failure writes nothing, a late verdict is refused |
//// | every notice | a record superseded before it began, one lapsed at its own deadline, two lapsed and recommended late (before and after their wake-up), and one rejected: the runtime hands each settlement notice to the point's follower exactly once, none dropped or set aside |
//// | S21a | holders of one number race their settles: one failed attempt per number, numbered without gap or repeat, a good output never lost |
//// | S21b | `Abandon` races the other outcomes (Recommend, Failed, GaveUp), every racer settling a holder of the first try: one ending, one notice; an abandon ends the key fresh or stale; a late output after it is kept and inert; trials in a set order make the recommendation, the abandon and the give-up each come first |
//// | S21c | wake-ups race late settles, attempts and abandons at `recommend_by`: one expiry, one notice, a late output after it inert |
//// | S21d | one job delivered to eight workers looping attempt and settle: at most one failed attempt per number, one recommendation, a single ending; with the goal as its tries, the last failure gives up |
//// | S21e | one job delivered to eight workers at once through `decisions.work` with `isolated.try`, every model started before any settles: one failed attempt per round, then one recommendation |
//// | queue order | a decision set's queue is the soonest due first, a deadline in the year 2300 before none at all; an occurrence set aside leaves the queue and `waiting`, and neither a later append nor a restart brings it back |
//// | a job moves once | a wake-up, a notice and a trigger, each received by two workers: of every pair of moves, late or while the first has not committed, one counts, and the job is where that one put it |
//// | scheduled again | a wake-up scheduled again keeps its version, its failures and its backoff; one scheduled again after it was delivered or cancelled is new work, which no late worker can move |
//// | one version each | wake-ups written together, removed and added again in one transaction, and again after a restart: no version is given twice |
//// | move and write | a move, and a cancel, a `schedule`, an `add_wake` or a `set_aside_occurrence` about its occurrence, each waiting for the other: both commit, and the wake-up is where that order puts it; setting a wake-up aside with its occurrence does not deadlock with a verb |
//// | no record | `set_aside_occurrence` sets aside the wake-ups of an occurrence that has no record |
//// | stored job | `move` writes the store's own job, whatever else the caller handed it |
//// | backoff | it doubles after each failure, at most 64 times, for `Failed` and `NotYet` alike |
//// | a job that is gone | another delivery takes a job from the runtime before it moves it: nothing is reported, counted, set aside or abandoned, whatever the handler answered |
////
//// A database adapter's test runs them like this:
////
//// ```gleam
//// import decisions_otp_bench/stress
////
//// pub fn stress_test() {
////   let assert Ok(Nil) = stress.run(fresh_target, stress.default_load())
//// }
//// ```

import decisions.{type Desk, type Ordinary, type Refusal, Gated}
import decisions/conformance.{type Adapter}
import decisions/ending
import decisions/entry
import decisions/fact.{type Key}
import decisions/model
import decisions/occurrence
import decisions/page
import decisions/policy.{type Policy, AnyoneHolding, Never, Proceed}
import decisions/store.{type Stored}
import decisions/testing
import decisions/tries as budget
import decisions/vocabulary.{
  type Recommender, type Subject, type Trigger, Approve, ApproveRejectOrCorrect,
  Correct, Manifest, Person, Reason, Recommendation, Ref, Reject, Right,
  RuleFired, Rules, Subject, Trigger, Validator,
}
import decisions/wire
import decisions_otp/backlog.{type Backlog, type Submitted}
import decisions_otp/isolated
import decisions_otp/runtime
import decisions_otp/store as memory
import decisions_otp/telemetry
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/pair
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp
import sinal

/// A store under test: what the scenarios need beyond the conformance
/// `Adapter`.
pub type Target(tx) {
  Target(
    /// The port, the inspection and the transaction function. The
    /// scenarios read and write only inside transactions.
    adapter: Adapter(tx),
    /// The store's backlog, for the scenarios that run the runtime.
    /// A job that failed once waits at most two seconds. The scenarios move
    /// the clock three minutes to pass the longest wait, 64 times the first.
    backlog: Backlog(tx),
    /// Add a row to an application table, in the caller's transaction. A
    /// gated tool writes its effects with it.
    add: fn(tx, String, String) -> Result(Nil, String),
    /// Every row of an application table, as values.
    rows: fn(tx, String) -> Result(List(String), String),
    /// The first occurrences of a decision set's queue, at most the given
    /// number, in queue order: the soonest due first, then by arrival.
    queue: fn(String, Int) -> Result(List(decisions.Key), String),
    /// Move the store's clock forward. Every process sees the move.
    advance: fn(Duration) -> Nil,
    /// Damage the first stored entry of an occurrence so that it no longer
    /// decodes, bypassing the port.
    poison: fn(decisions.Key) -> Result(Nil, String),
    /// Whether a transaction now waits for a lock that another holds. The
    /// scenarios about two transactions that meet ask it, so that one that
    /// ran them one after the other fails instead of showing nothing.
    blocked: fn() -> Bool,
    /// Stop the store and start it again over what it committed, as a
    /// database restarts. Returns the target over the restarted store.
    restart: fn() -> Result(Target(tx), String),
  )
}

/// How much work each scenario does. A slower store may run `light_load`.
pub type Load {
  Load(
    /// Trials of A1.
    a1_trials: Int,
    /// Occurrences A2 drains.
    a2_queue: Int,
    /// Trials of A3.
    a3_trials: Int,
    /// Verbs each of A4's eight processes performs.
    a4_steps: Int,
    /// Triggers B5 moves through the runtime.
    b5_triggers: Int,
    /// Held replies in B4.
    b4_holds: Int,
  )
}

/// The load of a full run.
pub fn default_load() -> Load {
  Load(
    a1_trials: 20,
    a2_queue: 200,
    a3_trials: 200,
    a4_steps: 200,
    b5_triggers: 500,
    b4_holds: 100,
  )
}

/// A quarter of the default load, for a store whose round trips are slow.
pub fn light_load() -> Load {
  Load(
    a1_trials: 12,
    a2_queue: 50,
    a3_trials: 50,
    a4_steps: 50,
    b5_triggers: 120,
    b4_holds: 25,
  )
}

/// One scenario.
pub type Scenario(tx) {
  Scenario(name: String, run: fn(Target(tx), Load) -> Result(Nil, String))
}

/// A scenario that did not pass, and what it saw.
pub type Failure {
  /// `fresh` could not build a target.
  SetupFailed(reason: String)
  /// The scenario ran and saw something the contract forbids.
  Failed(scenario: String, saw: String)
}

/// Where a scenario kills a process.
pub type KillPoint {
  /// A worker, while its model computes.
  DuringModel
  /// A worker, after its recommendation committed and before it
  /// acknowledged the trigger.
  AfterCommitBeforeAck
  /// A validator's process, inside the verdict's transaction, after the
  /// gated tool wrote.
  InsideVerdictAfterToolWrote
}

/// Kill the calling process at `point`. It does not return.
pub fn kill_here(at point: KillPoint) -> a {
  let _ = point
  process.kill(process.self())
  process.sleep_forever()
  panic as "a killed process ran on"
}

/// Every scenario, in the order `run` runs them.
pub fn scenarios() -> List(Scenario(tx)) {
  [
    Scenario("A1 forty verdicts, eight wake-ups and a superseding event", a1),
    Scenario("A2 sixteen validators drain a queue", a2),
    Scenario("A3 a withdrawal races the hold's end", a3),
    Scenario("A4 a random walk keeps every invariant", a4),
    Scenario(
      "a held occurrence superseded under a race releases nothing",
      held_superseded,
    ),
    Scenario("expect closes the superseding window", expect_closes_window),
    Scenario(
      "concurrent admissions about one subject leave one key pending",
      admissions,
    ),
    Scenario("recommend_once on one key from many processes", one_key),
    Scenario("a load of an absent id waits for the holder", absent_waits),
    Scenario("a load of a present id waits for the holder", present_waits),
    Scenario("uncommitted writes are invisible", uncommitted_invisible),
    Scenario("a process killed in a transaction leaves nothing", killed_in_tx),
    Scenario(
      "a process killed in a savepoint leaves nothing",
      killed_in_savepoint,
    ),
    Scenario("happened and decide do not deadlock", no_deadlock),
    Scenario("wake-ups and notices survive a store restart", survive_restart),
    Scenario("now is the wall clock at the moment of the call", wall_clock),
    Scenario("schedule leaves a delivered wake-up alone", delivered_alone),
    Scenario("B1 a worker killed during the model or after the commit", b1),
    Scenario("B2 a process killed inside the verdict", b2),
    Scenario("B4 the runtime restarts with holds pending", b4),
    Scenario("B5 chaos while occurrences move", b5),
    Scenario("B6 poison is set aside", b6),
    Scenario("B7 a model that raises or hangs", b7),
    Scenario(
      "an expected record expires at its own deadline through a restart",
      own_deadline,
    ),
    Scenario(
      "every settlement notice reaches the follower, begun or not",
      every_notice,
    ),
    Scenario("S21a holders of one number race their settles", s21_one_number),
    Scenario("S21b abandon races settle", s21_abandon_races_settle),
    Scenario(
      "S21c wake-ups race late settles at recommend_by",
      s21_wake_races_late_settle,
    ),
    Scenario(
      "S21d one job delivered to eight workers",
      s21_duplicated_deliveries,
    ),
    Scenario(
      "S21e one job delivered to eight workers through isolated.try",
      s21_shipped_helper,
    ),
    Scenario(
      "a queue keeps its order and leaves out what was set aside",
      queue_order,
    ),
    Scenario("a job moves once for each time it is received", moved_once),
    Scenario(
      "a wake-up scheduled again is the same wake-up",
      scheduled_again_is_the_same,
    ),
    Scenario(
      "a wake-up scheduled again after its end is another one",
      scheduled_after_its_end_is_another,
    ),
    Scenario("a move and a write to its occurrence meet", moves_meet_writes),
    Scenario(
      "a job set aside with its occurrence and a verb do not deadlock",
      setting_aside_does_not_deadlock,
    ),
    Scenario("a move writes the store's own job", moves_the_stored_job),
    Scenario("a backoff doubles after each failure", backoff_doubles),
    Scenario(
      "a runtime leaves alone a job that is gone",
      a_job_gone_is_left_alone,
    ),
    Scenario("a version is never given twice", versions_never_repeat),
    Scenario(
      "an occurrence without a record is set aside",
      set_aside_without_a_record,
    ),
  ]
}

/// Every scenario's name.
pub fn names() -> List(String) {
  list.map(scenarios(), fn(scenario: Scenario(Nil)) { scenario.name })
}

/// Run every scenario, each on a fresh target, and report every failure.
/// `fresh` builds a target; its adapter's `cleanup` runs after each
/// scenario.
pub fn run(
  fresh: fn() -> Result(Target(tx), String),
  load: Load,
) -> Result(Nil, List(Failure)) {
  let failures =
    list.filter_map(scenarios(), fn(scenario) {
      case run_scenario(scenario, fresh, load) {
        Ok(Nil) -> Error(Nil)
        Error(failure) -> Ok(failure)
      }
    })
  case failures {
    [] -> Ok(Nil)
    _ -> Error(failures)
  }
}

/// Run one scenario on a fresh target.
pub fn run_scenario(
  scenario: Scenario(tx),
  fresh: fn() -> Result(Target(tx), String),
  load: Load,
) -> Result(Nil, Failure) {
  use target <- result.try(fresh() |> result.map_error(SetupFailed))
  let outcome = scenario.run(target, load)
  target.adapter.cleanup()
  outcome |> result.map_error(Failed(scenario.name, _))
}

/// A target over a new process-safe in-memory store, started with
/// `config` and linked to the caller. Its `retry_backoff` is at most two
/// seconds, as `Target.backlog` asks.
pub fn in_memory(config: memory.Config) -> Result(Target(memory.Tx), String) {
  memory.start(config)
  |> result.replace_error("the store did not start")
  |> result.map(over_store(_, config))
}

/// A target over a running process-safe store.
pub fn over_store(s: memory.Store, config: memory.Config) -> Target(memory.Tx) {
  Target(
    adapter: conformance.Adapter(
      port: memory.port(),
      inspect: memory.inspection(),
      transaction: fn(body) { memory.transaction(s, body) },
      cleanup: fn() { memory.stop(s) },
    ),
    backlog: memory.backlog(s),
    add: fn(tx, table, row) { Ok(memory.add(tx, table, row)) },
    rows: fn(tx, table) {
      Ok(list.map(memory.rows(tx, table), fn(pair) { pair.1 }))
    },
    queue: fn(set, limit) { Ok(memory.queue_page(s, set, page.size(limit))) },
    advance: fn(by) { memory.advance(s, by) },
    poison: fn(id) { Ok(memory.tamper(s, id, 1, "{not json")) },
    blocked: fn() { memory.blocked(s) },
    restart: fn() {
      memory.restart(s, config)
      |> result.replace_error("the store did not restart")
      |> result.map(over_store(_, config))
    },
  )
}

// -- Races -------------------------------------------------------------------------------

/// Run `work` on each item in a process of its own, linked to the caller.
/// Every process waits at a gate until all are ready, then the gates open
/// in shuffled order, so no process is given a head start. The results
/// come back in the items' order.
pub fn race(items: List(a), work: fn(a) -> b) -> List(b) {
  let ready = process.new_subject()
  let reply = process.new_subject()
  let count = list.length(items)
  list.index_map(items, fn(item, index) {
    process.spawn(fn() {
      let gate = process.new_subject()
      process.send(ready, gate)
      let assert Ok(Nil) = process.receive(gate, 60_000)
      process.send(reply, #(index, work(item)))
    })
  })
  let gates = list.map(list.repeat(Nil, count), fn(_) { receive(ready) })
  list.each(list.shuffle(gates), process.send(_, Nil))
  list.map(list.repeat(Nil, count), fn(_) { receive(reply) })
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  |> list.map(fn(pair) { pair.1 })
}

fn receive(subject: process.Subject(a)) -> a {
  case process.receive(subject, 60_000) {
    Ok(value) -> value
    Error(Nil) -> panic as "a racing process did not answer within a minute"
  }
}

// -- Lab ----------------------------------------------------------------------------------

/// What a verb's transaction came to.
type Said {
  Refused(Refusal)
  StoreSaid(String)
  /// `decide` answered `VerdictRefused`, which no tool or policy here asks for.
  VerdictWasRefused
}

/// Require that a verdict which committed stands.
fn stands(
  answer: Result(decisions.VerdictAnswer(String), Said),
) -> Result(Nil, Said) {
  case answer {
    Ok(decisions.VerdictStands(_)) -> Ok(Nil)
    Ok(decisions.VerdictRefused(..)) -> Error(VerdictWasRefused)
    Error(said) -> Error(said)
  }
}

/// Run `body` in one transaction of the target and return what it
/// returned, or why it did not commit.
fn within(
  target: Target(tx),
  body: fn(tx) -> Result(a, Refusal),
) -> Result(a, Said) {
  let box = process.new_subject()
  let committed =
    target.adapter.transaction(fn(tx) {
      let outcome = body(tx)
      process.send(box, outcome)
      case outcome {
        Ok(_) -> Ok("")
        Error(refusal) -> Error(decisions.describe(refusal))
      }
    })
  case committed, process.receive(box, 0) {
    Ok(_), Ok(Ok(value)) -> Ok(value)
    Error(_), Ok(Error(refusal)) -> Error(Refused(refusal))
    Error(reason), _ -> Error(StoreSaid(reason))
    Ok(_), _ -> Error(StoreSaid("the transaction committed without an answer"))
  }
}

/// Admit each key's trigger with `runtime.submit`, about `about`, in one
/// transaction: its expectation and its job.
fn submit_all(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  keys: List(#(String, String)),
  about about: Subject,
) -> Result(Nil, String) {
  transaction(target, fn(tx) {
    list.try_each(keys, fn(pair) {
      let #(key, payload) = pair
      runtime.submit(
        target.backlog,
        tx,
        desk,
        key: to_key(key),
        expectation: expectation_for(key, about:),
        payload:,
      )
      |> result.map_error(decisions.describe)
      |> result.replace(Nil)
    })
  })
}

/// Run `body` in one transaction of the target, roll it back when it
/// fails, and return what it returned. Every read of the scenarios runs in
/// one too: the port has no value that stands for "no transaction".
pub fn transaction(
  target: Target(tx),
  body: fn(tx) -> Result(a, String),
) -> Result(a, String) {
  let box = process.new_subject()
  use _ <- result.try(
    target.adapter.transaction(fn(tx) {
      use value <- result.map(body(tx))
      process.send(box, value)
      ""
    }),
  )
  process.receive(box, 0)
  |> result.replace_error("the transaction committed without an answer")
}

/// `decisions.expect` with the expectation the scenarios write.
fn expect_for_a_day(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  about about: Subject,
) -> Result(Nil, Refusal) {
  decisions.expect(
    desk,
    tx,
    key: to_key(key),
    expectation: expectation_for(key, about:),
  )
  |> result.replace(Nil)
}

/// `decisions.expect` with one deadline that ends the expectation and
/// bounds the decision, as a deadline of the occurrence's own.
fn expect_by(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  about subject: Subject,
  by deadline: timestamp.Timestamp,
) -> Result(Nil, Refusal) {
  decisions.expect(
    desk,
    tx,
    key: to_key(key),
    expectation: expectation_due(
      key,
      about: subject,
      by: decisions.At(deadline),
      tries: budget.plenty,
    )
      |> decisions.decided_by(at: deadline),
  )
  |> result.replace(Nil)
}

/// The key's next try, failed: `attempt`, then `settle` with the failure.
/// A key that is not open answers its standing, and nothing is written.
fn fail_next(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  failure failure: model.Failure,
) -> Result(decisions.Standing(o), Refusal) {
  case decisions.attempt(desk, tx, key: to_key(key)) {
    Ok(decisions.Open(try)) ->
      decisions.settle(desk, tx, attempt: try, with: decisions.Failed(failure))
    other -> other
  }
}

/// The occurrence a scenario's recommendation made, or what stood instead.
fn made(
  standing: decisions.Standing(String),
) -> Result(occurrence.Occurrence(String), String) {
  case standing {
    decisions.Recommended(known) -> Ok(known)
    other -> Error("nothing was recommended: " <> string.inspect(other))
  }
}

fn said(said: Said) -> String {
  case said {
    Refused(refusal) -> "refused: " <> decisions.describe(refusal)
    StoreSaid(reason) -> "the store said: " <> reason
    VerdictWasRefused -> "a verdict was refused"
  }
}

fn unique(target: Target(tx), prefix: String) -> String {
  case transaction(target, fn(tx) { Ok(target.adapter.port.new_id(tx)) }) {
    Ok(id) -> prefix <> "-" <> id
    Error(reason) -> panic as { "no new id: " <> reason }
  }
}

@internal
pub fn score() -> Key(Float) {
  fact.number("score")
}

@internal
pub const ana = Subject(kind: "person", id: "ana")

const clinica = Subject(kind: "company", id: "clinica-x")

@internal
pub fn point(
  name: String,
  hold: Option(Duration),
) -> decisions.Point(String, decisions.Ordinary) {
  let point =
    decisions.point(name, wire.text())
    |> decisions.allowing(ApproveRejectOrCorrect)
    |> decisions.superseded_by("superseded")
    |> decisions.signal(score())
  case hold {
    Some(hold) -> decisions.with_hold(point, hold)
    None -> point
  }
}

@internal
pub fn asking(set: String) -> Policy {
  well_formed(version: 1, rules: [], otherwise: AnyoneHolding(set))
}

@internal
pub fn proceeding() -> Policy {
  well_formed(
    version: 1,
    rules: [policy.When(policy.Always, Proceed(Never, hold: None))],
    otherwise: policy.AnyoneHolding("nobody"),
  )
}

/// A desk whose gated tool adds `key=output` to the table named after
/// the point.
fn desk(
  target: Target(tx),
  point: decisions.Point(String, decisions.Ordinary),
  policy: Policy,
) -> Desk(String, Ordinary, tx) {
  desk_adding(target, point, policy, row: fn(released) {
    decisions.release_key(released) <> "=" <> decisions.output(released)
  })
}

/// A desk whose gated tool adds `row` to the table named after the point.
@internal
pub fn desk_adding(
  target: Target(tx),
  point: decisions.Point(String, decisions.Ordinary),
  policy: Policy,
  row row: fn(decisions.Released(String)) -> String,
) -> Desk(String, Ordinary, tx) {
  let table = decisions.name(point)
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: table, guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
        target.add(tx, table, row(released))
        |> result.map_error(vocabulary.Refuse)
      })
    },
    under: fn(_) { Ok(policy) },
    over: target.adapter.port,
  )
}

fn effects(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
) -> Result(List(String), String) {
  transaction(target, target.rows(_, decisions.name(decisions.point_of(desk))))
}

fn audit(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
) -> testing.Audit(tx) {
  testing.audit(desk, effects: fn(tx) {
    target.rows(tx, decisions.name(decisions.point_of(desk)))
    |> result.map(list.length)
  })
}

fn invariants(
  target: Target(tx),
  desks: List(Desk(String, Ordinary, tx)),
) -> Result(Nil, String) {
  use tx <- transaction(target)
  testing.check(tx, target.adapter.inspect, list.map(desks, audit(target, _)))
  |> result.replace(Nil)
  |> result.map_error(fn(violations) {
    "invariants broken: " <> string.inspect(violations)
  })
}

fn recommend(
  desk: Desk(String, Ordinary, tx),
  tx: tx,
  key: String,
  about about: Subject,
  output output: String,
  by by: Recommender,
  score value: Float,
) -> Result(decisions.Standing(String), Refusal) {
  let proposal = proposal_for(key, output:, by:, score: value)
  // An expected key is recommended by settling its try; any other key
  // with `recommend_once`, which expects it too.
  case decisions.attempt(desk, tx, key: to_key(key)) {
    Error(decisions.NotExpected) ->
      decisions.recommend_once(
        desk,
        tx,
        key: to_key(key),
        trigger: trigger_for(key),
        about:,
        proposal:,
      )
      |> result.map(fn(once) {
        case once {
          decisions.OnceRecommended(known) -> decisions.Recommended(known)
          decisions.OnceEnded(cause) -> decisions.Ended(cause)
        }
      })
    Ok(decisions.Open(try)) ->
      decisions.settle(
        desk,
        tx,
        attempt: try,
        with: decisions.Recommend(proposal),
      )
    other -> other
  }
}

/// The proposal the scenarios recommend under `key`.
fn proposal_for(
  key: String,
  output output: String,
  by by: Recommender,
  score value: Float,
) -> decisions.Proposal(String) {
  decisions.proposal(
    context: Manifest(refs: [Ref("input", key, "1")], renderer: "stress-1"),
    recommending: Recommendation(
      output:,
      by:,
      explanation: RuleFired("stress"),
      signals: [fact.set(score(), value)],
      reads: vocabulary.no_reads,
    ),
  )
}

/// The proposal of a recommender by rules, with a middling score.
fn proposal_by_rules(
  key: String,
  output output: String,
) -> decisions.Proposal(String) {
  proposal_for(key, output:, by: Rules("rules", "1"), score: 0.5)
}

fn trigger_for(key: String) -> Trigger {
  Trigger(kind: "stress", id: key)
}

/// The expectation the scenarios write for `key`: due within a day, and
/// nothing is decided by it.
fn expectation_for(key: String, about about: Subject) -> decisions.Expectation {
  expectation_due(
    key,
    about:,
    by: decisions.Within(duration.hours(24)),
    tries: budget.plenty,
  )
}

fn expectation_due(
  key: String,
  about about: Subject,
  by recommend_by: decisions.Deadline,
  tries tries: decisions.Tries,
) -> decisions.Expectation {
  decisions.expectation(
    trigger: trigger_for(key),
    about:,
    recommend_by:,
    tries:,
  )
}

/// The key's next try, taken now: a model that answers after the
/// expectation ended settles it later.
fn take_try(
  desk: Desk(String, Ordinary, tx),
  tx: tx,
  key: String,
) -> Result(decisions.Attempt, Refusal) {
  case decisions.attempt(desk, tx, key: to_key(key)) {
    Ok(decisions.Open(try)) -> Ok(try)
    Ok(_) -> Error(decisions.NotAwaiting)
    Error(refusal) -> Error(refusal)
  }
}

/// Settle a held try with a recommendation, as `recommend` builds one.
fn recommend_held(
  desk: Desk(String, Ordinary, tx),
  tx: tx,
  try: decisions.Attempt,
  key: String,
  output output: String,
) -> Result(decisions.Standing(String), Refusal) {
  decisions.settle(
    desk,
    tx,
    attempt: try,
    with: decisions.Recommend(proposal_by_rules(key, output:)),
  )
}

/// A key the scenarios made: never empty, short and without U+0000.
@internal
pub fn to_key(text: String) -> decisions.Key {
  let assert Ok(key) = decisions.key(text) as "a scenario's key is a key"
  key
}

@internal
pub fn open_and_decide(
  desk: Desk(String, Ordinary, tx),
  tx: tx,
  id: String,
  validator: vocabulary.Validator,
  verdict: vocabulary.Verdict(String),
) -> Result(decisions.VerdictAnswer(String), Refusal) {
  use card <- result.try(
    decisions.open(
      desk,
      tx,
      occurrence: to_key(id),
      by: validator,
      latest: fn(ref) { ref.revision },
    ),
  )
  decisions.decide(desk, tx, card, verdict)
}

fn read(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  id: String,
) -> Result(occurrence.Occurrence(String), String) {
  use tx <- transaction(target)
  decisions.read(desk, tx, occurrence: to_key(id))
  |> result.map_error(decisions.describe)
}

@internal
pub fn expect(holds: Bool, otherwise: String) -> Result(Nil, String) {
  case holds {
    True -> Ok(Nil)
    False -> Error(otherwise)
  }
}

@internal
pub fn numbers(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..numbers(from + 1, to)]
  }
}

/// Whether `condition` came to hold within `ms`, asked again after each
/// sleep of `every` milliseconds.
@internal
pub fn wait_until(
  condition: fn() -> Bool,
  within ms: Int,
  every step: Int,
) -> Bool {
  case condition(), ms <= 0 {
    True, _ -> True
    False, True -> False
    False, False -> {
      process.sleep(step)
      wait_until(condition, within: ms - step, every: step)
    }
  }
}

/// The heap limit of the scenarios' isolated models: far above what they
/// use.
fn stress_heap() -> isolated.HeapLimit {
  let assert Ok(heap) = isolated.heap_limit(megabytes: 256)
  heap
}

fn store_text(result: Result(a, store.StoreError)) -> Result(a, String) {
  result.map_error(result, store.describe)
}

fn load_entries(
  target: Target(tx),
  id: String,
) -> Result(List(Stored), String) {
  use tx <- transaction(target)
  target.adapter.port.load(tx, to_key(id)) |> store_text
}

fn status_of(target: Target(tx), id: String) -> Result(String, String) {
  use head <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.head(tx, to_key(id)) |> store_text
    }),
  )
  case head {
    Some(head) -> Ok(store.status_name(head.status))
    None -> Ok("absent")
  }
}

// -- A1 -----------------------------------------------------------------------------------

fn a1(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "refund"), None), asking("finance"))
  use stood_endings <- result.try(
    list.try_map(numbers(1, load.a1_trials), fn(trial) {
      let key = unique(target, "refund-" <> int.to_string(trial))
      // The verdict is chosen per trial, before the race: every decider
      // of a trial gives it, so the race only decides who takes the lock,
      // and the trials alternate between a release and a rejection.
      let #(verdict, verdict_ends) = case trial % 2 {
        0 -> #(Approve, "released")
        _ -> #(Reject(Reason("not_due", None)), "rejected")
      }
      use _ <- result.try(
        within(target, recommend(
          desk,
          _,
          key,
          about: ana,
          output: "80.00",
          by: Rules("refund-rules", "1"),
          score: 0.5,
        ))
        |> result.map_error(said),
      )
      let results =
        race(numbers(1, 49), fn(n) {
          case n {
            _ if n <= 40 -> {
              let validator =
                Validator(subject: "v" <> int.to_string(n), holds: ["finance"])
              within(target, open_and_decide(desk, _, key, validator, verdict))
              |> stands
            }
            _ if n <= 48 ->
              within(target, decisions.wake(desk, _, occurrence: to_key(key)))
              |> result.replace(Nil)
            _ ->
              within(target, decisions.happened(
                desk,
                _,
                "superseded",
                about: ana,
              ))
              |> result.replace(Nil)
          }
        })
      use final <- result.try(read(target, desk, key))
      // A verdict or the superseding event ends it, whoever wins.
      use Nil <- result.try(expect(
        occurrence.is_settled(final.status),
        key
          <> " still waits after the race: "
          <> occurrence.status_name(final.status),
      ))
      let verdicts = occurrence.verdicts(final)
      use rows <- result.try(effects(target, desk))
      let sent =
        list.count(rows, fn(row) { string.starts_with(row, decisions_key(key)) })
      let deciders = list.take(results, 40)
      use Nil <- result.try(expect(
        !list.contains(deciders, Error(VerdictWasRefused)),
        said(VerdictWasRefused) <> " on " <> key,
      ))
      let stood = list.count(deciders, result.is_ok)
      use Nil <- result.try(expect(
        list.length(verdicts) <= 1,
        "several verdicts stood on " <> key,
      ))
      use Nil <- result.try(expect(
        sent
          == case final.status {
          occurrence.Released(..) -> 1
          _ -> 0
        },
        int.to_string(sent)
          <> " effects for an occurrence ended "
          <> occurrence.status_name(final.status),
      ))
      use Nil <- result.try(expect(
        stood == list.length(verdicts),
        int.to_string(stood) <> " verdicts returned Ok",
      ))
      use Nil <- result.try(expect(
        stood == 0 || occurrence.status_name(final.status) == verdict_ends,
        "a trial whose verdict ends "
          <> verdict_ends
          <> " ended "
          <> occurrence.status_name(final.status),
      ))
      use Nil <- result.try(
        list.try_each(results, fn(outcome) {
          case outcome {
            Ok(Nil) -> Ok(Nil)
            Error(Refused(decisions.AlreadyDecided(_)))
            | Error(Refused(decisions.NotAwaiting)) -> Ok(Nil)
            Error(other) -> Error("a loser was told " <> said(other))
          }
        }),
      )
      Ok(case stood {
        0 -> None
        _ -> Some(occurrence.status_name(final.status))
      })
    }),
  )
  // The race is not vacuous: among the trials where a verdict stood, one
  // ended released and one rejected, so a lock nobody can take fails.
  let stood_endings = option.values(stood_endings)
  use Nil <- result.try(expect(
    list.contains(stood_endings, "released")
      && list.contains(stood_endings, "rejected"),
    "no released and rejected trial among those where a verdict stood: "
      <> string.inspect(stood_endings),
  ))
  invariants(target, [desk])
}

/// The prefix of the effect row a release of `key` writes.
fn decisions_key(key: String) -> String {
  "release:" <> key <> "="
}

// -- A2 -----------------------------------------------------------------------------------

fn a2(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "classify"), None), asking("support"))
  let keys =
    list.map(numbers(1, load.a2_queue), fn(n) {
      unique(target, "post-" <> int.to_string(n))
    })
  use Nil <- result.try(
    within(target, fn(tx) {
      list.try_each(keys, fn(key) {
        recommend(
          desk,
          tx,
          key,
          about: clinica,
          output: "ok",
          by: Rules("rules", "1"),
          score: 0.5,
        )
        |> result.replace(Nil)
      })
    })
    |> result.map_error(said),
  )
  let decided =
    race(numbers(1, 16), fn(n) {
      let validator =
        Validator(subject: "v" <> int.to_string(n), holds: ["support"])
      list.shuffle(keys)
      |> list.try_fold(0, fn(done, key) {
        case within(target, open_and_decide(desk, _, key, validator, Approve)) {
          Ok(decisions.VerdictStands(_)) -> Ok(done + 1)
          Ok(decisions.VerdictRefused(..)) -> Error("a verdict was refused")
          Error(Refused(decisions.AlreadyDecided(_)))
          | Error(Refused(decisions.NotAwaiting)) -> Ok(done)
          Error(other) -> Error(said(other))
        }
      })
    })
  use counts <- result.try(result.all(decided))
  use rows <- result.try(effects(target, desk))
  use waiting <- result.try(
    transaction(target, fn(tx) {
      target.adapter.port.waiting(
        tx,
        decisions.name(decisions.point_of(desk)),
        clinica,
      )
      |> store_text
    }),
  )
  use Nil <- result.try(expect(
    int.sum(counts) == load.a2_queue,
    int.to_string(int.sum(counts)) <> " decided",
  ))
  use Nil <- result.try(expect(
    list.length(rows) == load.a2_queue,
    int.to_string(list.length(rows)) <> " effects",
  ))
  use Nil <- result.try(expect(waiting == [], "occurrences still wait"))
  invariants(target, [desk])
}

// -- A3 -----------------------------------------------------------------------------------

/// A held reply; one process withdraws, one delivers the wake-up, and one
/// moves the clock past the hold, all at once. Then one more wake-up, as
/// the sweeper would deliver. With the clock deciding, a withdrawal before
/// the hold ended wins, and a wake-up after it releases.
fn a3(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(
      target,
      point(unique(target, "reply"), Some(duration.minutes(2))),
      proceeding(),
    )
  use endings <- result.try(
    list.try_map(numbers(1, load.a3_trials), fn(trial) {
      let key = unique(target, "reply-" <> int.to_string(trial))
      use held <- result.try(
        within(target, recommend(
          desk,
          _,
          key,
          about: ana,
          output: "Olá, Ana.",
          by: Person("bia"),
          score: 1.0,
        ))
        |> result.map_error(said)
        |> result.try(made),
      )
      use Nil <- result.try(case held.status {
        occurrence.Held(..) -> Ok(Nil)
        other -> Error("expected held, found " <> occurrence.status_name(other))
      })
      let _ =
        race([0, 1, 2], fn(n) {
          case n {
            0 ->
              within(target, decisions.withdraw(
                desk,
                _,
                occurrence: to_key(key),
                by: "bia",
              ))
              |> result.replace(Nil)
            1 ->
              within(target, decisions.wake(desk, _, occurrence: to_key(key)))
              |> result.replace(Nil)
            // The clock passes the hold while the occurrence is locked, so
            // the three are ordered by the lock, as equals.
            _ ->
              within(target, fn(tx) {
                use _ <- result.try(decisions.read(
                  desk,
                  tx,
                  occurrence: to_key(key),
                ))
                Ok(target.advance(duration.minutes(3)))
              })
          }
        })
      let _ = within(target, decisions.wake(desk, _, occurrence: to_key(key)))
      use final <- result.try(read(target, desk, key))
      use rows <- result.try(effects(target, desk))
      let sent =
        list.count(rows, fn(row) { string.starts_with(row, decisions_key(key)) })
      case final.status, sent {
        occurrence.Withdrawn(_), 0 -> Ok("withdrawn")
        occurrence.Released(..), 1 -> Ok("released")
        other, _ ->
          Error(
            key
            <> " ended "
            <> occurrence.status_name(other)
            <> " with "
            <> int.to_string(sent)
            <> " sends",
          )
      }
    }),
  )
  use Nil <- result.try(expect(
    list.contains(endings, "withdrawn") && list.contains(endings, "released"),
    "every trial ended " <> string.join(list.unique(endings), ", "),
  ))
  invariants(target, [desk])
}

// -- A4 -----------------------------------------------------------------------------------

fn a4(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(
      target,
      point(unique(target, "walk"), Some(duration.minutes(1))),
      asking("finance"),
    )
  let prefix = unique(target, "walk")
  let numbered = fn(number) { prefix <> "-" <> int.to_string(number) }
  let key = fn() { numbered(int.random(50)) }
  // How far a random walk gets is chance, so each ending it is meant to
  // cover is reached first, on keys the walk then meets again.
  let endings = [
    #(numbered(0), "released"),
    #(numbered(1), "rejected"),
    #(numbered(2), "withdrawn"),
    #(numbered(3), "expired"),
  ]
  use Nil <- result.try(
    list.try_each(endings, fn(pair) { end_as(target, desk, pair.0, pair.1) }),
  )
  use ended <- result.try(
    list.try_map(endings, fn(pair) { load_snapshot(target, pair.0) }),
  )
  let who = fn() {
    Validator(subject: "v" <> int.to_string(int.random(6)), holds: ["finance"])
  }
  let walked =
    race(numbers(1, 8), fn(_) {
      list.try_fold(numbers(1, load.a4_steps), [], fn(snapshots, step) {
        let id = key()
        let outcome = case int.random(9) {
          0 | 1 ->
            within(target, recommend(
              desk,
              _,
              id,
              about: case int.random(2) {
                0 -> ana
                _ -> clinica
              },
              output: "draft",
              by: Rules("rules", "1"),
              score: 0.5,
            ))
            |> result.replace(Nil)
          2 | 3 ->
            within(target, open_and_decide(desk, _, id, who(), Approve))
            |> stands
          4 ->
            within(
              target,
              open_and_decide(desk, _, id, who(), case int.random(2) {
                0 -> Reject(Reason("no", None))
                _ -> Correct("edited", Reason("tone", None))
              }),
            )
            |> stands
          5 ->
            within(target, decisions.withdraw(
              desk,
              _,
              occurrence: to_key(id),
              by: "v" <> int.to_string(int.random(6)),
            ))
            |> result.replace(Nil)
          6 -> {
            target.advance(duration.seconds(20))
            within(target, decisions.wake(desk, _, occurrence: to_key(id)))
            |> result.replace(Nil)
          }
          7 ->
            within(target, decisions.happened(desk, _, "superseded", about: ana))
            |> result.replace(Nil)
          _ ->
            within(target, decisions.assess(
              desk,
              _,
              occurrence: to_key(id),
              finding: vocabulary.Assessment(
                finding: Right,
                evidence: Ref("audit", id, "1"),
                source: "audit",
                known_at: target.backlog.now(),
              ),
            ))
            |> result.replace(Nil)
        }
        case outcome {
          Error(StoreSaid(_) as failed) | Error(VerdictWasRefused as failed) ->
            Error(said(failed))
          _ ->
            case step % 20 {
              0 ->
                load_snapshot(target, id)
                |> result.map(fn(s) { [s, ..snapshots] })
              _ -> Ok(snapshots)
            }
        }
      })
    })
  use snapshots <- result.try(result.all(walked) |> result.map(list.flatten))
  use Nil <- result.try(
    list.try_each(list.append(ended, snapshots), fn(snapshot) {
      use now <- result.try(load_entries(target, snapshot.0))
      expect(
        list.take(now, list.length(snapshot.1)) == snapshot.1,
        "I7: the record of "
          <> snapshot.0
          <> " is not an extension of what it was",
      )
    }),
  )
  use Nil <- result.try(
    list.try_each(endings, fn(pair) { stands_as(target, pair.0, pair.1) }),
  )
  invariants(target, [desk])
}

/// Take a new occurrence under `id` to the ending `status`, by the verbs
/// that lead there.
fn end_as(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  id: String,
  status: String,
) -> Result(Nil, String) {
  let key = to_key(id)
  let judge = Validator(subject: "judge", holds: ["finance"])
  let ran = fn(outcome) {
    use why <- result.map_error(outcome)
    "no occurrence ends " <> status <> ": " <> said(why)
  }
  let run = fn(verb: fn(tx) -> Result(Nil, Refusal)) {
    ran(within(target, verb))
  }
  let decide = fn(verdict) {
    within(target, open_and_decide(desk, _, id, judge, verdict))
    |> stands
    |> ran
  }
  use Nil <- result.try(
    run(fn(tx) {
      recommend(
        desk,
        tx,
        id,
        about: ana,
        output: "draft",
        by: Rules("rules", "1"),
        score: 0.5,
      )
      |> result.replace(Nil)
    }),
  )
  use Nil <- result.try(case status {
    // An approved draft is held for a minute, and its wake-up releases it.
    "released" -> {
      use Nil <- result.try(decide(Approve))
      target.advance(duration.minutes(1))
      use tx <- run
      decisions.wake(desk, tx, occurrence: key) |> result.replace(Nil)
    }
    "rejected" -> decide(Reject(Reason("no", None)))
    "withdrawn" -> {
      use Nil <- result.try(decide(Approve))
      use tx <- run
      decisions.withdraw(desk, tx, occurrence: key, by: judge.subject)
      |> result.replace(Nil)
    }
    "expired" -> {
      use tx <- run
      decisions.happened(desk, tx, "superseded", about: ana)
      |> result.replace(Nil)
    }
    _ -> Error("no steps lead to " <> status)
  })
  stands_as(target, id, status)
}

/// The occurrence under `id` ended as `status`, and still is.
fn stands_as(
  target: Target(tx),
  id: String,
  status: String,
) -> Result(Nil, String) {
  use found <- result.try(status_of(target, id))
  expect(found == status, id <> " is " <> found <> " where it ended " <> status)
}

fn load_snapshot(
  target: Target(tx),
  id: String,
) -> Result(#(String, List(Stored)), String) {
  load_entries(target, id) |> result.map(fn(entries) { #(id, entries) })
}

// -- Superseding -----------------------------------------------------------------------

/// A held reply whose hold has ended; its wake-up and a superseding
/// event about its subject race. Either the wake-up came first and the
/// reply was released, once, or the event came first and the reply
/// expired superseded, with nothing released and no wake-up left.
fn held_superseded(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(
      target,
      point(unique(target, "held"), Some(duration.minutes(2))),
      proceeding(),
    )
  use _endings <- result.try(
    list.try_map(numbers(1, load.a3_trials), fn(trial) {
      let key = unique(target, "held-" <> int.to_string(trial))
      let about = Subject("person", key)
      use held <- result.try(
        within(target, recommend(
          desk,
          _,
          key,
          about:,
          output: "Olá",
          by: Person("bia"),
          score: 1.0,
        ))
        |> result.map_error(said)
        |> result.try(made),
      )
      use Nil <- result.try(case held.status {
        occurrence.Held(..) -> Ok(Nil)
        other -> Error("expected held, found " <> occurrence.status_name(other))
      })
      target.advance(duration.minutes(3))
      let raced =
        race([0, 1], fn(n) {
          case n {
            0 ->
              within(target, decisions.wake(desk, _, occurrence: to_key(key)))
              |> result.replace(Nil)
            _ ->
              within(target, decisions.happened(desk, _, "superseded", about:))
              |> result.replace(Nil)
          }
        })
      use Nil <- result.try(
        list.try_each(raced, fn(outcome) {
          case outcome {
            Error(StoreSaid(reason)) -> Error("the store said " <> reason)
            _ -> Ok(Nil)
          }
        }),
      )
      // What the sweeper would deliver after the race.
      let _ = within(target, decisions.wake(desk, _, occurrence: to_key(key)))
      use final <- result.try(read(target, desk, key))
      use rows <- result.try(effects(target, desk))
      let sent =
        list.count(rows, fn(row) { string.starts_with(row, decisions_key(key)) })
      case final.status, sent {
        occurrence.Released(..), 1 -> Ok("released")
        occurrence.Expired(ending.Superseded(_)), 0 -> Ok("superseded")
        other, _ ->
          Error(
            key
            <> " ended "
            <> occurrence.status_name(other)
            <> " with "
            <> int.to_string(sent)
            <> " sends",
          )
      }
    }),
  )
  invariants(target, [desk])
}

/// A trigger's key is expected; a slow model's recommendation and a
/// superseding event about the subject race. With `expect`, whichever
/// comes first, nothing stale is left waiting: the recommendation came
/// first and the event expired it, or the event came first and the late
/// recommendation answered `Ended(Superseded)`, recording nothing. Then the same
/// sequence without `expect`, the event first: the late recommendation
/// waits although a newer event superseded its subject. That is the
/// window `expect` closes.
fn expect_closes_window(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "expected"), None), asking("finance"))
  let name = decisions.name(decisions.point_of(desk))
  use Nil <- result.try(
    list.try_each(numbers(1, int.max(4, load.a1_trials)), fn(trial) {
      let key = unique(target, "expected-" <> int.to_string(trial))
      let about = Subject("person", key)
      use Nil <- result.try(
        within(target, expect_for_a_day(desk, _, key:, about:))
        |> result.map_error(said),
      )
      let raced =
        race([0, 1], fn(n) {
          case n {
            0 -> {
              // The slow model.
              process.sleep(int.random(4))
              within(target, recommend(
                desk,
                _,
                key,
                about:,
                output: "late",
                by: Rules("rules", "1"),
                score: 0.5,
              ))
              |> result.try(fn(standing) {
                case standing {
                  decisions.Recommended(_)
                  | decisions.Ended(ending.Superseded(_)) -> Ok(Nil)
                  other ->
                    Error(StoreSaid("the model got " <> string.inspect(other)))
                }
              })
            }
            _ ->
              within(target, decisions.happened(desk, _, "superseded", about:))
              |> result.replace(Nil)
          }
        })
      use Nil <- result.try(
        list.try_each(raced, fn(outcome) {
          case outcome {
            Ok(Nil) -> Ok(Nil)
            Error(other) -> Error("a racer was told " <> said(other))
          }
        }),
      )
      use waiting <- result.try(
        transaction(target, fn(tx) {
          target.adapter.port.waiting(tx, name, about)
          |> store_text
        }),
      )
      expect(
        waiting == [],
        "with expect, a stale occurrence waits: " <> string.inspect(waiting),
      )
    }),
  )
  // Without `expect`: the event first, then the slow model's answer.
  let key = unique(target, "unexpected")
  let about = Subject("person", key)
  use _ <- result.try(
    within(target, decisions.happened(desk, _, "superseded", about:))
    |> result.map_error(said),
  )
  use _ <- result.try(
    within(target, recommend(
      desk,
      _,
      key,
      about:,
      output: "stale",
      by: Rules("rules", "1"),
      score: 0.5,
    ))
    |> result.map_error(said),
  )
  use waiting <- result.try(
    transaction(target, fn(tx) {
      target.adapter.port.waiting(tx, name, about)
      |> store_text
    }),
  )
  use Nil <- result.try(expect(
    waiting == [key],
    "without expect, the window should leave the late occurrence waiting; found "
      <> string.inspect(waiting),
  ))
  invariants(target, [desk])
}

/// Eight admissions about one subject of one point, each one transaction
/// of `happened` then `expect` of its own key. Every transaction is open
/// before any of them goes on (a barrier inside the transactions), so
/// they meet at the subject lock `happened` takes. Afterwards exactly one
/// key is pending; every other key was reported in a later admission's
/// `not_begun`, and its late recommendation answers `Ended(Superseded)`.
/// An admission refused as `Contended` is tried again;
/// any other failure fails the scenario. The lock's id holds no entries
/// and is in neither `waiting` nor the heads.
fn admissions(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "admitted"), None), asking("finance"))
  let name = decisions.name(decisions.point_of(desk))
  let about = Subject("person", unique(target, "admitted"))
  let keys =
    list.map(numbers(1, 8), fn(n) {
      unique(target, "admit-" <> int.to_string(n))
    })
  // The barrier: each admission opens its transaction and reports in; a
  // releaser lets them all go only once every one has reported in, so all
  // the transactions are open before any of them commits.
  let ready = process.new_subject()
  process.spawn(fn() {
    let arrived = process.new_subject()
    process.send(ready, arrived)
    let gates =
      list.filter_map(keys, fn(_) { process.receive(arrived, 60_000) })
    list.each(gates, process.send(_, Nil))
  })
  use arrived <- result.try(
    process.receive(ready, 5000) |> result.replace_error("no releaser"),
  )
  let admitted =
    race(keys, fn(key) { admit(target, desk, about, key, Some(arrived), 0) })
  use not_begun <- result.try(result.all(admitted) |> result.map(list.flatten))
  use statuses <- result.try(
    list.try_map(keys, fn(key) {
      status_of(target, key) |> result.map(fn(status) { #(key, status) })
    }),
  )
  let pending =
    list.filter_map(statuses, fn(pair) {
      case pair.1 == "pending" {
        True -> Ok(pair.0)
        False -> Error(Nil)
      }
    })
  use Nil <- result.try(expect(
    list.length(pending) == 1,
    "pending after the admissions: " <> string.inspect(statuses),
  ))
  let superseded = list.filter(keys, fn(key) { !list.contains(pending, key) })
  use Nil <- result.try(expect(
    list.all(superseded, list.contains(not_begun, _)),
    "keys superseded but never reported in not_begun: "
      <> string.inspect(
      list.filter(superseded, fn(key) { !list.contains(not_begun, key) }),
    ),
  ))
  use Nil <- result.try(
    list.try_each(superseded, fn(key) {
      case
        within(target, recommend(
          desk,
          _,
          key,
          about:,
          output: "late",
          by: Rules("rules", "1"),
          score: 0.5,
        ))
      {
        Ok(decisions.Ended(ending.Superseded(_))) -> Ok(Nil)
        other ->
          Error(key <> ": a late recommendation gave " <> string.inspect(other))
      }
    }),
  )
  let lock = decisions.subject_lock(point: name, subject: about)
  use held <- result.try(load_entries(target, decisions.key_to_string(lock)))
  use head <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.head(tx, lock) |> store_text
    }),
  )
  use waiting <- result.try(
    transaction(target, fn(tx) {
      target.adapter.port.waiting(tx, name, about)
      |> store_text
    }),
  )
  use ids <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.occurrences(tx, name)
      |> store_text
    }),
  )
  use Nil <- result.try(expect(
    held == []
      && head == None
      && !list.contains(waiting, decisions.key_to_string(lock))
      && !list.contains(ids, decisions.key_to_string(lock)),
    "the subject lock's id is visible: "
      <> string.inspect(#(held, head, waiting, ids)),
  ))
  invariants(target, [desk])
}

/// One admission: open the transaction, meet the barrier on the first
/// try, then `happened` and `expect`. Returns the keys `happened`
/// reported as superseded before they began. `Contended` is tried again,
/// at most 20 times.
fn admit(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  about: Subject,
  key: String,
  barrier: Option(process.Subject(process.Subject(Nil))),
  tries: Int,
) -> Result(List(String), String) {
  let attempt =
    within(target, fn(tx) {
      case barrier {
        Some(arrived) -> {
          let go = process.new_subject()
          process.send(arrived, go)
          let _ = process.receive(go, 60_000)
          Nil
        }
        None -> Nil
      }
      use done <- result.try(decisions.happened(desk, tx, "superseded", about:))
      use Nil <- result.try(expect_for_a_day(desk, tx, key:, about:))
      Ok(list.map(done.not_begun, decisions.key_to_string))
    })
  case attempt {
    Ok(not_begun) -> Ok(not_begun)
    Error(Refused(decisions.StoreFailed(store.Contended(_)))) if tries < 20 ->
      admit(target, desk, about, key, None, tries + 1)
    Error(other) -> Error(key <> ": an admission failed: " <> said(other))
  }
}

// -- One key --------------------------------------------------------------------------------

fn one_key(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let desk = desk(target, point(unique(target, "auto"), None), proceeding())
  let keys = list.map(numbers(1, 20), fn(_) { unique(target, "trigger") })
  use Nil <- result.try(
    list.try_each(keys, fn(key) {
      let results =
        race(numbers(1, 32), fn(_) {
          within(target, recommend(
            desk,
            _,
            key,
            about: ana,
            output: "done",
            by: Rules("rules", "1"),
            score: 1.0,
          ))
          |> result.map_error(said)
          |> result.try(made)
          |> result.map(fn(found) { found.id })
        })
      use ids <- result.try(result.all(results))
      expect(
        list.unique(ids) == [to_key(key)],
        "the deliveries saw " <> string.inspect(list.unique(ids)),
      )
    }),
  )
  use rows <- result.try(effects(target, desk))
  use found <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.occurrences(
        tx,
        decisions.name(decisions.point_of(desk)),
      )
      |> store_text
    }),
  )
  use Nil <- result.try(expect(
    list.sort(found, string.compare) == list.sort(keys, string.compare),
    "the store holds " <> string.inspect(found),
  ))
  // One effect for each key, not two for one key and none for another.
  use Nil <- result.try(
    list.try_each(keys, fn(key) {
      let sent =
        list.count(rows, fn(row) { string.starts_with(row, decisions_key(key)) })
      expect(sent == 1, key <> ": " <> int.to_string(sent) <> " effects")
    }),
  )
  use Nil <- result.try(expect(
    list.length(rows) == list.length(keys),
    int.to_string(list.length(rows)) <> " effects",
  ))
  invariants(target, [desk])
}

// -- The contract's multi-process clauses ------------------------------------------------------

/// What the second transaction of `wall_clock` reports.
type Clocked {
  Waiting
  Locked(at: timestamp.Timestamp)
}

type Step {
  Holding
  Trying
  Loaded(entries: Int, at: Int)
  Ended(Result(Nil, String))
}

/// A transaction in another process that runs `body`, says it holds, and
/// waits for `go` before it ends with what `body` returned.
fn holder(
  target: Target(tx),
  steps: process.Subject(Step),
  body: fn(tx) -> Result(Nil, String),
) -> #(Pid, process.Subject(Nil)) {
  let gate = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let go = process.new_subject()
      process.send(gate, go)
      let ended =
        transaction(target, fn(tx) {
          use Nil <- result.try(body(tx))
          process.send(steps, Holding)
          let _ = process.receive(go, 60_000)
          Ok(Nil)
        })
      process.send(steps, Ended(ended))
    })
  let assert Ok(go) = process.receive(gate, 5000)
  #(pid, go)
}

fn waits(target: Target(tx), existing: Bool) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "lock"), None), asking("finance"))
  let name = decisions.name(decisions.point_of(desk))
  let id = unique(target, "lock")
  let first = stored_entry(1, "recommended")
  use Nil <- result.try(
    transaction(target, fn(tx) {
      case existing {
        True -> append(target, tx, id, name, [first])
        False -> Ok(Nil)
      }
    }),
  )
  let steps = process.new_subject()
  let #(_, go) =
    holder(target, steps, fn(tx) {
      use found <- result.try(
        target.adapter.port.load(tx, to_key(id)) |> store_text,
      )
      append(target, tx, id, name, [
        stored_entry(list.length(found) + 1, "opened"),
      ])
    })
  use Nil <- result.try(case process.receive(steps, 5000) {
    Ok(Holding) -> Ok(Nil)
    other ->
      Error("the first transaction did not hold: " <> string.inspect(other))
  })
  let second = process.new_subject()
  process.spawn_unlinked(fn() {
    let loaded =
      transaction(target, fn(tx) {
        process.send(second, Trying)
        use found <- result.try(
          target.adapter.port.load(tx, to_key(id)) |> store_text,
        )
        process.send(second, Loaded(list.length(found), at: monotonic_us()))
        Ok(Nil)
      })
    process.send(second, Ended(loaded))
  })
  // Seen positively: the second transaction asked for the id, and its load
  // returned only after the first was let go.
  use Nil <- result.try(expect(
    process.receive(second, 5000) == Ok(Trying),
    "the second transaction did not start",
  ))
  process.sleep(50)
  let released_at = monotonic_us()
  process.send(go, Nil)
  let expected = case existing {
    True -> 2
    False -> 1
  }
  use Nil <- result.try(case process.receive(second, 5000) {
    Ok(Loaded(n, at:)) if n == expected && at >= released_at -> Ok(Nil)
    Ok(Loaded(_, at:)) if at < released_at ->
      Error("a second transaction loaded the id while the first held it")
    other ->
      Error(
        "after the first committed, the second saw " <> string.inspect(other),
      )
  })
  expect(
    process.receive(steps, 5000) == Ok(Ended(Ok(Nil))),
    "the first transaction did not commit",
  )
}

fn absent_waits(target: Target(tx), _load: Load) -> Result(Nil, String) {
  waits(target, False)
}

fn present_waits(target: Target(tx), _load: Load) -> Result(Nil, String) {
  waits(target, True)
}

fn stored_entry(seq: Int, kind: String) -> Stored {
  store.Stored(
    seq:,
    at: wire.from_milliseconds(1_800_000_000_000 + seq * 1000),
    kind:,
    // Every record begins with its expectation, so its first entry holds a
    // trigger; a store may refuse one that does not.
    event: "{\"seq\":"
      <> int.to_string(seq)
      <> ",\"trigger\":{\"kind\":\"stress\",\"id\":\"t\"}}",
  )
}

fn head(target: Target(tx), name: String, status: store.Status) -> store.Head {
  store.Head(
    point: name,
    subject: ana,
    status:,
    awaiting: [],
    due: None,
    arrived: target.backlog.now(),
    approved: [],
    may_not_decide: [],
    review_pending: False,
    failures: None,
  )
}

fn append(
  target: Target(tx),
  tx: tx,
  id: String,
  name: String,
  entries: List(Stored),
) -> Result(Nil, String) {
  target.adapter.port.append(
    tx,
    to_key(id),
    head(target, name, store.Recommended),
    entries,
  )
  |> store_text
}

/// Everything one transaction writes about `id`: entries, a head, a
/// wake-up, a settlement notice and an application row.
fn write_everything(
  target: Target(tx),
  tx: tx,
  id: String,
  name: String,
) -> Result(Nil, String) {
  let port = target.adapter.port
  use Nil <- result.try(
    append(target, tx, id, name, [stored_entry(1, "recommended")]),
  )
  use Nil <- result.try(
    port.schedule(tx, name, to_key(id), [target.backlog.now()]) |> store_text,
  )
  use Nil <- result.try(port.settled(tx, name, to_key(id)) |> store_text)
  use Nil <- result.try(target.add(tx, name, id))
  target.add(tx, name, id <> "-second")
}

/// Whether anything of `id` is visible to another transaction.
fn traces(
  target: Target(tx),
  id: String,
  name: String,
) -> Result(List(String), String) {
  use handle <- transaction(target)
  let inspect = target.adapter.inspect
  use head <- result.try(inspect.head(handle, to_key(id)) |> store_text)
  use wakes <- result.try(inspect.wakes(handle) |> store_text)
  use notices <- result.try(inspect.notices(handle) |> store_text)
  use waiting <- result.try(
    target.adapter.port.waiting(handle, name, ana) |> store_text,
  )
  use rows <- result.try(target.rows(handle, name))
  Ok(
    list.flatten([
      case head {
        Some(_) -> ["head"]
        None -> []
      },
      case list.any(wakes, fn(wake) { wake.occurrence == id }) {
        True -> ["wake-up"]
        False -> []
      },
      case list.any(notices, fn(notice) { notice.occurrence == id }) {
        True -> ["notice"]
        False -> []
      },
      case list.contains(waiting, id) {
        True -> ["waiting"]
        False -> []
      },
      case rows {
        [] -> []
        _ -> ["row"]
      },
    ]),
  )
}

fn uncommitted_invisible(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let name = unique(target, "hidden")
  let id = unique(target, "hidden")
  let steps = process.new_subject()
  let #(_, go) = holder(target, steps, write_everything(target, _, id, name))
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Holding),
    "the writer did not hold",
  ))
  use seen <- result.try(traces(target, id, name))
  use Nil <- result.try(expect(
    seen == [],
    "uncommitted, another transaction saw: " <> string.join(seen, ", "),
  ))
  // A reader races the commit: one read of a table the commit writes two
  // rows to sees none of them or both, never one.
  let observed = process.new_subject()
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let stop = process.new_subject()
    process.send(ready, stop)
    observe_rows(target, name, stop, observed, [])
  })
  use stop <- result.try(
    process.receive(ready, 5000)
    |> result.replace_error("the reader did not start"),
  )
  process.sleep(5)
  process.send(go, Nil)
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Ended(Ok(Nil))),
    "the writer did not commit",
  ))
  process.send(stop, Nil)
  use counts <- result.try(
    process.receive(observed, 5000)
    |> result.replace_error("the reader did not report"),
  )
  use Nil <- result.try(expect(
    list.all(counts, fn(count) { count == 0 || count == 2 }),
    "a reader saw a commit in part: " <> string.inspect(list.unique(counts)),
  ))
  use Nil <- result.try(expect(
    list.contains(counts, 2),
    "the reader never saw the commit",
  ))
  use seen <- result.try(traces(target, id, name))
  expect(
    list.length(seen) == 5,
    "committed, another transaction saw only: " <> string.join(seen, ", "),
  )
}

fn observe_rows(
  target: Target(tx),
  table: String,
  stop: process.Subject(Nil),
  observed: process.Subject(List(Int)),
  counts: List(Int),
) -> Nil {
  let count =
    transaction(target, target.rows(_, table))
    |> result.map(list.length)
    |> result.unwrap(-1)
  case process.receive(stop, 0) {
    // Told to stop after the commit: one more read, which certainly
    // started after it.
    Ok(Nil) -> {
      let last =
        transaction(target, target.rows(_, table))
        |> result.map(list.length)
        |> result.unwrap(-1)
      process.send(observed, [last, count, ..counts])
    }
    Error(Nil) -> observe_rows(target, table, stop, observed, [count, ..counts])
  }
}

/// A process opens a transaction, runs `body`, which calls `hold` where
/// the process is to be killed, and is killed there.
fn killed(
  target: Target(tx),
  body: fn(tx, String, String, fn() -> Nil) -> Result(Nil, String),
) -> Result(Nil, String) {
  let name = unique(target, "killed")
  let id = unique(target, "killed")
  let steps = process.new_subject()
  let hold = fn() {
    process.send(steps, Holding)
    process.sleep_forever()
  }
  let pid =
    process.spawn_unlinked(fn() {
      transaction(target, fn(tx) { body(tx, id, name, hold) })
    })
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Holding),
    "the victim did not hold",
  ))
  kill_and_wait(pid)
  use seen <- result.try(traces(target, id, name))
  use Nil <- result.try(expect(
    seen == [],
    "after the kill, the store kept: " <> string.join(seen, ", "),
  ))
  // The lock died with the process: a load returns at once.
  let loaded = process.new_subject()
  process.spawn_unlinked(fn() { process.send(loaded, load_entries(target, id)) })
  case process.receive(loaded, 2000) {
    Ok(Ok([])) -> Ok(Nil)
    Ok(other) ->
      Error("a load after the kill returned " <> string.inspect(other))
    Error(Nil) -> Error("the killed process's lock was not released")
  }
}

fn killed_in_tx(target: Target(tx), _load: Load) -> Result(Nil, String) {
  killed(target, fn(tx, id, name, hold) {
    use Nil <- result.try(write_everything(target, tx, id, name))
    Ok(hold())
  })
}

fn killed_in_savepoint(target: Target(tx), _load: Load) -> Result(Nil, String) {
  killed(target, fn(tx, id, name, hold) {
    target.adapter.port.atomically(tx, fn(tx) {
      case write_everything(target, tx, id, name) {
        Ok(Nil) -> Ok(hold()) |> result.replace([])
        Error(reason) -> Error(vocabulary.Unsure(reason))
      }
    })
    |> store_text
    |> result.try(fn(inner) {
      result.replace(inner, Nil) |> result.map_error(stop_text)
    })
  })
}

fn no_deadlock(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "busy"), None), asking("finance"))
  let keys =
    list.map(numbers(1, 40), fn(n) {
      unique(target, "busy-" <> int.to_string(n))
    })
  use Nil <- result.try(
    within(target, fn(tx) {
      list.try_each(keys, fn(key) {
        recommend(
          desk,
          tx,
          key,
          about: ana,
          output: "x",
          by: Rules("rules", "1"),
          score: 0.5,
        )
        |> result.replace(Nil)
      })
    })
    |> result.map_error(said),
  )
  let results =
    race(numbers(1, 30), fn(n) {
      case n % 6 {
        0 ->
          within(target, decisions.happened(desk, _, "superseded", about: ana))
          |> result.replace(Nil)
        1 ->
          within(target, recommend(
            desk,
            _,
            unique(target, "late"),
            about: ana,
            output: "y",
            by: Rules("rules", "1"),
            score: 0.5,
          ))
          |> result.replace(Nil)
        _ -> {
          let assert [key, ..] = list.shuffle(keys)
          within(target, open_and_decide(
            desk,
            _,
            key,
            Validator("v" <> int.to_string(n), ["finance"]),
            Approve,
          ))
          |> stands
        }
      }
    })
  use Nil <- result.try(
    list.try_each(results, fn(outcome) {
      case outcome {
        Error(StoreSaid(_) as failed) | Error(VerdictWasRefused as failed) ->
          Error(said(failed))
        Error(Refused(decisions.StoreFailed(error))) ->
          Error("a verb failed: " <> store.describe(error))
        _ -> Ok(Nil)
      }
    }),
  )
  invariants(target, [desk])
}

fn survive_restart(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let held =
    desk(
      target,
      point(unique(target, "kept"), Some(duration.minutes(2))),
      proceeding(),
    )
  let settled =
    desk(target, point(unique(target, "noticed"), None), proceeding())
  use Nil <- result.try(
    within(target, fn(tx) {
      use _ <- result.try(recommend(
        held,
        tx,
        unique(target, "kept"),
        about: ana,
        output: "a",
        by: Person("bia"),
        score: 1.0,
      ))
      recommend(
        settled,
        tx,
        unique(target, "noticed"),
        about: ana,
        output: "b",
        by: Rules("rules", "1"),
        score: 1.0,
      )
      |> result.replace(Nil)
    })
    |> result.map_error(said),
  )
  use wakes <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.wakes(tx) |> store_text
    }),
  )
  use notices <- result.try(target.backlog.undelivered(1000) |> store_text)
  // Commits in flight: four processes commit rows and report each commit
  // acknowledged, while the store restarts under them.
  let table = unique(target, "in-flight")
  let acked = process.new_subject()
  let writers =
    list.map(numbers(1, 4), fn(n) {
      process.spawn_unlinked(fn() { write_rows(target, table, n, 0, acked) })
    })
  // Restart once a commit has been acknowledged, so commits are in flight.
  use first_ack <- result.try(
    process.receive(acked, 10_000)
    |> result.replace_error("no commit was acknowledged before the restart"),
  )
  use again <- result.try(target.restart())
  list.each(writers, process.kill)
  let acknowledged = drain(acked, [first_ack])
  use kept <- result.try(transaction(again, fn(tx) { again.rows(tx, table) }))
  use Nil <- result.try(expect(
    acknowledged != [],
    "no commit was acknowledged before the restart",
  ))
  use Nil <- result.try(expect(
    list.all(acknowledged, list.contains(kept, _)),
    int.to_string(
      list.count(acknowledged, fn(key) { !list.contains(kept, key) }),
    )
      <> " acknowledged commits were lost in the restart",
  ))
  use wakes_after <- result.try(
    transaction(again, fn(tx) { again.adapter.inspect.wakes(tx) |> store_text }),
  )
  use notices_after <- result.try(again.backlog.undelivered(1000) |> store_text)
  use Nil <- result.try(expect(
    wakes != [] && wakes_after == wakes,
    "wake-ups before and after: " <> string.inspect(#(wakes, wakes_after)),
  ))
  use Nil <- result.try(expect(
    notices != [] && notices_after == notices,
    "notices before and after: " <> string.inspect(#(notices, notices_after)),
  ))
  let result =
    invariants(again, [
      rebuilt(again, held, proceeding()),
      rebuilt(again, settled, proceeding()),
    ])
  again.adapter.cleanup()
  result
}

/// A transaction that stays open sees the clock move, and so does one
/// that waited for a lock: `now` is read at the moment of the call.
fn wall_clock(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let port = target.adapter.port
  let id = unique(target, "clock")
  let readings = process.new_subject()
  let steps = process.new_subject()
  let #(_, go) =
    holder(target, steps, fn(tx) {
      use _ <- result.try(port.load(tx, to_key(id)) |> store_text)
      use first <- result.try(port.now(tx) |> store_text)
      process.sleep(30)
      use second <- result.try(port.now(tx) |> store_text)
      process.send(readings, #(first, second))
      Ok(Nil)
    })
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Holding),
    "the first transaction did not hold",
  ))
  use #(first, second) <- result.try(
    process.receive(readings, 0) |> result.replace_error("no readings"),
  )
  use Nil <- result.try(expect(
    elapsed(first, second) >= 20,
    "an open transaction read the clock 30 ms apart and saw "
      <> int.to_string(elapsed(first, second))
      <> " ms pass",
  ))
  // A second transaction starts now, waits for the lock, and reads the
  // clock after it got the lock: later than when it started.
  let waited = process.new_subject()
  process.spawn_unlinked(fn() {
    let _ =
      transaction(target, fn(tx) {
        process.send(waited, Waiting)
        use _ <- result.try(port.load(tx, to_key(id)) |> store_text)
        use now <- result.try(port.now(tx) |> store_text)
        process.send(waited, Locked(now))
        Ok(Nil)
      })
  })
  use Nil <- result.try(expect(
    process.receive(waited, 5000) == Ok(Waiting),
    "the second transaction did not start",
  ))
  // The holder is let go at `released` on the store's clock; the second
  // transaction got the lock after that, so `now` read then is later.
  process.sleep(20)
  let released = target.backlog.now()
  process.send(go, Nil)
  use locked <- result.try(case process.receive(waited, 5000) {
    Ok(Locked(at)) -> Ok(at)
    _ -> Error("the second transaction did not get the lock")
  })
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Ended(Ok(Nil))),
    "the first transaction did not commit",
  ))
  expect(
    timestamp.compare(locked, released) != order.Lt,
    "a transaction that got its lock after "
      <> string.inspect(released)
      <> " read the clock as "
      <> string.inspect(locked),
  )
}

fn elapsed(from: timestamp.Timestamp, to: timestamp.Timestamp) -> Int {
  timestamp.difference(from, to) |> duration.to_milliseconds
}

/// A delivery takes a wake-up and holds its transaction open while
/// another transaction schedules the occurrence's wake-ups again: the
/// delivered one stays delivered, and only the new ones are pending.
fn delivered_alone(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let port = target.adapter.port
  let name = unique(target, "delivered")
  let id = unique(target, "delivered")
  let at = fn(seconds) {
    timestamp.add(target.backlog.now(), duration.seconds(seconds))
    |> wire.milliseconds
    |> wire.from_milliseconds
  }
  let first = at(-1)
  let later = at(60)
  let latest = at(120)
  use Nil <- result.try(
    transaction(target, fn(tx) {
      port.schedule(tx, name, to_key(id), [first]) |> store_text
    }),
  )
  let wake = store.Wake(point: name, occurrence: id, at: first)
  use received <- result.try(due_wake(target, wake))
  let steps = process.new_subject()
  let #(_, go) =
    holder(target, steps, fn(tx) {
      use taken <- result.try(
        target.backlog.move(tx, received, backlog.Remove) |> store_text,
      )
      expect(taken, "the delivery did not find the wake-up")
    })
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Holding),
    "the delivery did not hold",
  ))
  let scheduled = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      scheduled,
      transaction(target, fn(tx) {
        port.schedule(tx, name, to_key(id), [first, later]) |> store_text
      }),
    )
  })
  process.sleep(30)
  process.send(go, Nil)
  use Nil <- result.try(expect(
    process.receive(steps, 5000) == Ok(Ended(Ok(Nil))),
    "the delivery did not commit",
  ))
  use Nil <- result.try(
    process.receive(scheduled, 5000)
    |> result.replace_error("schedule did not return")
    |> result.flatten,
  )
  let pending = fn() {
    transaction(target, fn(tx) {
      target.adapter.inspect.wakes(tx) |> store_text
    })
    |> result.map(fn(wakes) {
      list.filter_map(wakes, fn(wake) {
        case wake.occurrence == id {
          True -> Ok(wake.at)
          False -> Error(Nil)
        }
      })
      |> list.sort(timestamp.compare)
    })
  }
  use now <- result.try(pending())
  use Nil <- result.try(expect(
    now == [first, later],
    "after the schedule, pending: " <> string.inspect(now),
  ))
  // A wake-up delivered and committed is not brought back by a schedule
  // that replaces the others.
  use received <- result.try(due_wake(target, wake))
  use taken <- result.try(
    transaction(target, fn(tx) {
      target.backlog.move(tx, received, backlog.Remove)
      |> store_text
      |> result.try(expect(_, "the wake-up was gone"))
    })
    |> result.replace(True),
  )
  use Nil <- result.try(
    transaction(target, fn(tx) {
      port.schedule(tx, name, to_key(id), [later, latest])
      |> store_text
    }),
  )
  use now <- result.try(pending())
  use Nil <- result.try(expect(
    taken && now == [later, latest],
    "after the second schedule, pending: " <> string.inspect(now),
  ))
  use again <- result.try(
    transaction(target, fn(tx) {
      target.backlog.move(tx, received, backlog.Remove)
      |> store_text
      |> result.try(fn(found) {
        expect(!found, "a delivered wake-up came back")
      })
    })
    |> result.replace(True),
  )
  expect(again, "")
}

fn write_rows(
  target: Target(tx),
  table: String,
  writer: Int,
  n: Int,
  acked: process.Subject(String),
) -> Nil {
  let key = int.to_string(writer) <> "-" <> int.to_string(n)
  case transaction(target, fn(tx) { target.add(tx, table, key) }) {
    Ok(Nil) -> process.send(acked, key)
    Error(_) -> Nil
  }
  write_rows(target, table, writer, n + 1, acked)
}

/// Every message waiting on `subject`, newest first, then `so_far`.
fn drain(subject: process.Subject(a), so_far: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> drain(subject, [value, ..so_far])
    Error(Nil) -> so_far
  }
}

/// The same point over the restarted target, under `policy`.
fn rebuilt(
  target: Target(tx),
  old: Desk(String, Ordinary, tx),
  policy: Policy,
) -> Desk(String, Ordinary, tx) {
  desk(target, decisions.point_of(old), policy)
}

// -- The runtime ---------------------------------------------------------------------------

/// Start the runtime in a process of its own, so that killing the runtime
/// does not take the caller with it. Returns the supervisor.
@internal
pub fn start_runtime(config: runtime.Config(tx)) -> Result(Pid, String) {
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    case runtime.start(config) {
      Ok(started) -> {
        process.send(reply, Ok(started.pid))
        process.sleep_forever()
      }
      Error(error) -> process.send(reply, Error(string.inspect(error)))
    }
  })
  process.receive(reply, 5000)
  |> result.unwrap(Error("the runtime did not start"))
}

/// Kill the runtime and wait until the supervisor and every child are
/// gone, so that nothing of it acts after this returns.
fn stop_runtime(supervisor: Pid) -> Nil {
  let children = list.map(runtime.children(supervisor), fn(pair) { pair.1 })
  list.each([supervisor, ..children], kill_and_wait)
}

/// Kill `pid` and wait until it is gone.
fn kill_and_wait(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  Nil
}

fn quick(config: runtime.Config(tx)) -> runtime.Config(tx) {
  runtime.Config(..config, poll: duration.milliseconds(5))
}

fn nothing(
  _submitted: Submitted,
) -> Result(runtime.Delivered, decisions.HandlerFailure) {
  Ok(runtime.Done)
}

/// Count one more attempt at `key`, in a transaction of its own, and
/// return how many there have been.
fn attempt(target: Target(tx), key: String) -> Int {
  let _ = transaction(target, fn(tx) { target.add(tx, "attempts", key) })
  transaction(target, target.rows(_, "attempts"))
  |> result.unwrap([])
  |> list.count(fn(row) { row == key })
}

fn b1(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let desk = desk(target, point(unique(target, "auto"), None), proceeding())
  let keys =
    list.map(numbers(1, 20), fn(n) { unique(target, "t-" <> int.to_string(n)) })
  let assert [_, _, _, _, _, _, in_model, _, after_commit, ..] = keys
  let work = fn(submitted: Submitted) {
    let key = decisions.key_to_string(submitted.key)
    let nth = attempt(target, key)
    let worked =
      decisions.work(
        desk,
        in: within_attempted(target, _),
        key: submitted.key,
        try: fn(_) {
          // The model: slow enough to be killed in.
          process.sleep(3)
          case submitted.payload, nth {
            "dies_in_model", 1 -> kill_here(at: DuringModel)
            _, _ -> Nil
          }
          decisions.Recommend(proposal_for(
            key,
            output: "done",
            by: Rules("rules", "1"),
            score: 1.0,
          ))
        },
      )
    case submitted.payload, nth {
      "dies_after_commit", 1 -> kill_here(at: AfterCommitBeforeAck)
      _, _ -> Nil
    }
    runtime.handled(worked)
  }
  use Nil <- result.try(submit_all(
    target,
    desk,
    list.map(keys, fn(key) {
      #(key, case key {
        _ if key == in_model -> "dies_in_model"
        _ if key == after_commit -> "dies_after_commit"
        _ -> "ordinary"
      })
    }),
    about: ana,
  ))
  let config =
    runtime.config(
      target.backlog,
      points: [runtime.point(desk, settled: runtime.nothing_follows)],
      work:,
    )
    |> quick
  // A worker reports each trigger it finished.
  let worked = process.new_subject()
  let attachment =
    sinal.observe(telemetry.trigger_worked(), fn(_, about) {
      process.send(worked, about.occurrence)
    })
  use tree <- result.try(start_runtime(runtime.Config(..config, workers: 4)))
  let name = decisions.name(decisions.point_of(desk))
  let done = all_worked(worked, keys, 20_000)
  stop_runtime(tree)
  let _ = sinal.detach(attachment)
  use Nil <- result.try(expect(done, "the triggers were not all worked"))
  use ids <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.occurrences(tx, name)
      |> store_text
    }),
  )
  use rows <- result.try(effects(target, desk))
  use aside <- result.try(target.backlog.aside() |> store_text)
  use Nil <- result.try(expect(
    list.sort(ids, string.compare) == list.sort(keys, string.compare),
    "the occurrences are " <> string.inspect(ids),
  ))
  use Nil <- result.try(expect(
    list.length(rows) == 20,
    int.to_string(list.length(rows)) <> " effects",
  ))
  use Nil <- result.try(expect(
    aside == [],
    "set aside: " <> string.inspect(aside),
  ))
  invariants(target, [desk])
}

/// Wait until every key was reported worked.
fn all_worked(
  worked: process.Subject(String),
  keys: List(String),
  ms: Int,
) -> Bool {
  case keys, ms <= 0 {
    [], _ -> True
    _, True -> False
    _, False -> {
      let started = monotonic_ms()
      case process.receive(worked, ms) {
        Ok(key) ->
          all_worked(
            worked,
            list.filter(keys, fn(k) { k != key }),
            ms - { monotonic_ms() - started },
          )
        Error(Nil) -> False
      }
    }
  }
}

fn b2(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let point = point(unique(target, "invoice"), None)
  let sound = desk(target, point, asking("finance"))
  let table = decisions.name(point)
  let lethal =
    decisions.desk(
      point,
      drives: fn(_) {
        Gated(
          name: table,
          guard: fn(_, _) { Ok([]) },
          execute: fn(tx, released) {
            let _ = target.add(tx, table, decisions.release_key(released))
            kill_here(at: InsideVerdictAfterToolWrote)
          },
        )
      },
      under: fn(_) { Ok(asking("finance")) },
      over: target.adapter.port,
    )
  let key = unique(target, "invoice")
  use _ <- result.try(
    within(target, recommend(
      sound,
      _,
      key,
      about: clinica,
      output: "800.00",
      by: Rules("rules", "1"),
      score: 0.5,
    ))
    |> result.map_error(said),
  )
  use before <- result.try(load_entries(target, key))
  let bia = Validator("bia", ["finance"])
  let victim =
    process.spawn_unlinked(fn() {
      within(target, open_and_decide(lethal, _, key, bia, Approve))
    })
  let monitor = process.monitor(victim)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  use rows <- result.try(effects(target, sound))
  use after <- result.try(load_entries(target, key))
  use status <- result.try(status_of(target, key))
  use Nil <- result.try(expect(
    rows == [],
    "the killed verdict left " <> string.inspect(rows),
  ))
  use Nil <- result.try(expect(
    after == before,
    "the killed verdict changed the record",
  ))
  use Nil <- result.try(expect(
    status == "awaiting",
    "the occurrence is " <> status,
  ))
  use Nil <- result.try(
    case within(target, open_and_decide(sound, _, key, bia, Approve)) {
      Ok(decisions.VerdictStands(occurrence.Occurrence(
        status: occurrence.Released(..),
        ..,
      ))) -> Ok(Nil)
      Ok(other) -> Error("the second verdict ended " <> string.inspect(other))
      Error(failure) -> Error(said(failure))
    },
  )
  use rows <- result.try(effects(target, sound))
  use Nil <- result.try(expect(
    list.length(rows) == 1,
    int.to_string(list.length(rows)) <> " invoices",
  ))
  invariants(target, [sound])
}

fn b4(target: Target(tx), load: Load) -> Result(Nil, String) {
  let replies =
    desk(
      target,
      point(unique(target, "reply"), Some(duration.minutes(2))),
      proceeding(),
    )
  let refunds =
    desk(target, point(unique(target, "refund"), None), asking("finance"))
  let config =
    runtime.config(
      target.backlog,
      points: [
        runtime.point(replies, settled: runtime.nothing_follows),
        runtime.point(refunds, settled: runtime.nothing_follows),
      ],
      work: nothing,
    )
    |> quick
  use first <- result.try(start_runtime(config))
  use Nil <- result.try(
    within(target, fn(tx) {
      use Nil <- result.try(
        list.try_each(numbers(1, load.b4_holds), fn(n) {
          recommend(
            replies,
            tx,
            unique(target, "reply-" <> int.to_string(n)),
            about: ana,
            output: "Olá",
            by: Person("bia"),
            score: 1.0,
          )
          |> result.replace(Nil)
        }),
      )
      list.try_each(numbers(1, 50), fn(n) {
        recommend(
          refunds,
          tx,
          unique(target, "refund-" <> int.to_string(n)),
          about: clinica,
          output: "80.00",
          by: Rules("rules", "1"),
          score: 0.5,
        )
        |> result.replace(Nil)
      })
    })
    |> result.map_error(said),
  )
  // The node stops. Time passes with nobody to deliver anything.
  stop_runtime(first)
  target.advance(duration.minutes(3))
  process.sleep(20)
  use rows <- result.try(effects(target, replies))
  use Nil <- result.try(expect(rows == [], "replies were sent with no runtime"))
  use second <- result.try(start_runtime(config))
  let all_sent =
    wait_until(
      fn() {
        case effects(target, replies), target.backlog.undelivered(10) {
          Ok(rows), Ok([]) -> list.length(rows) == load.b4_holds
          _, _ -> False
        }
      },
      within: 20_000,
      every: 5,
    )
  stop_runtime(second)
  use rows <- result.try(effects(target, replies))
  use waiting <- result.try(
    transaction(target, fn(tx) {
      target.adapter.port.waiting(
        tx,
        decisions.name(decisions.point_of(refunds)),
        clinica,
      )
      |> store_text
    }),
  )
  use Nil <- result.try(expect(
    all_sent,
    int.to_string(list.length(rows)) <> " replies sent after the restart",
  ))
  use Nil <- result.try(expect(
    list.length(list.unique(rows)) == load.b4_holds,
    "a reply was sent twice",
  ))
  use Nil <- result.try(expect(
    list.length(waiting) == 50,
    int.to_string(list.length(waiting)) <> " refunds wait",
  ))
  invariants(target, [replies, refunds])
}

/// Four keys expected with one deadline of their own (`expect`): one
/// whose model keeps failing, one recommended and waiting for a verdict,
/// one whose model answers after the deadline but before any wake-up is
/// delivered, and one whose model answers only after its wake-up expired
/// it. The store restarts before the deadline, time passes it, and the
/// runtime started over the restarted store expires what is still pending.
/// Both late recommendations are recorded expired, each record has one
/// settlement notice, a failure of a try held from before the deadline
/// writes nothing and answers how the key ended, and a verdict is refused.
fn own_deadline(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let replies =
    desk(target, point(unique(target, "own-deadline"), None), asking("finance"))
  let failing = unique(target, "failing")
  let waiting = unique(target, "waiting")
  let late = unique(target, "late")
  let late_first = unique(target, "late-first")
  let deadline =
    timestamp.add(target.backlog.now(), duration.minutes(1))
    |> wire.milliseconds
    |> wire.from_milliseconds
  let expect_own = fn(desk, tx, key) {
    expect_by(desk, tx, key:, about: ana, by: deadline)
  }
  let fail = fn(desk, tx, key) {
    fail_next(
      desk,
      tx,
      key:,
      failure: model.failure(model.Raised("the provider is down")),
    )
  }
  use Nil <- result.try(
    within(target, fn(tx) {
      use Nil <- result.try(expect_own(replies, tx, failing))
      use Nil <- result.try(expect_own(replies, tx, waiting))
      use Nil <- result.try(expect_own(replies, tx, late))
      use Nil <- result.try(expect_own(replies, tx, late_first))
      use _ <- result.try(fail(replies, tx, failing))
      recommend(
        replies,
        tx,
        waiting,
        about: ana,
        output: "Olá",
        by: Rules("rules", "1"),
        score: 0.5,
      )
      |> result.replace(Nil)
    })
    |> result.map_error(said),
  )
  // The failing key's next try and the two late keys' tries are taken
  // before the deadline; their models answer after it.
  use failing_try <- result.try(
    within(target, take_try(replies, _, failing)) |> result.map_error(said),
  )
  use late_try <- result.try(
    within(target, take_try(replies, _, late)) |> result.map_error(said),
  )
  use late_first_try <- result.try(
    within(target, take_try(replies, _, late_first)) |> result.map_error(said),
  )
  use again <- result.try(target.restart())
  let replies = rebuilt(again, replies, asking("finance"))
  again.advance(duration.minutes(2))
  // Past the deadline, before any runtime delivers a wake-up.
  use first <- result.try(
    within(again, recommend_held(
      replies,
      _,
      late_first_try,
      late_first,
      output: "tarde",
    ))
    |> result.map_error(said)
    |> result.try(made),
  )
  use Nil <- result.try(expect(
    first.status == occurrence.Expired(ending.DeadlinePassed)
      && first.policy_version == None
      && kinds(first) == ["expected", "expired", "recommended"],
    "the recommendation before the wake-up is " <> string.inspect(first.status),
  ))
  let config =
    runtime.config(
      again.backlog,
      points: [runtime.point(replies, settled: runtime.nothing_follows)],
      work: nothing,
    )
    |> quick
  use supervisor <- result.try(start_runtime(config))
  let status = fn(id) {
    transaction(again, fn(tx) {
      again.adapter.inspect.head(tx, to_key(id)) |> store_text
    })
    |> result.map(
      option.map(_, fn(head: store.Head) { store.status_name(head.status) }),
    )
  }
  let expired =
    wait_until(
      fn() {
        list.all([failing, waiting, late, late_first], fn(id) {
          status(id) == Ok(Some("expired"))
        })
      },
      within: 20_000,
      every: 5,
    )
  stop_runtime(supervisor)
  use Nil <- result.try(expect(
    expired,
    "after the deadline: "
      <> string.inspect(list.map([failing, waiting, late, late_first], status)),
  ))
  use known <- result.try(read(again, replies, waiting))
  use Nil <- result.try(expect(
    known.status == occurrence.Expired(ending.DeadlinePassed)
      && known.valid_until == Some(deadline),
    "the waiting occurrence ended " <> string.inspect(known.status),
  ))
  use Nil <- result.try(
    case
      within(again, open_and_decide(
        replies,
        _,
        waiting,
        vocabulary.Validator(subject: "bia", holds: ["finance"]),
        vocabulary.Approve,
      ))
    {
      Error(Refused(decisions.NotAwaiting)) -> Ok(Nil)
      other -> Error("a verdict after the deadline: " <> string.inspect(other))
    },
  )
  let history = fn() {
    transaction(again, fn(tx) {
      again.adapter.port.load(tx, to_key(failing)) |> store_text
    })
  }
  use before <- result.try(history())
  use Nil <- result.try(
    case
      within(again, decisions.settle(
        replies,
        _,
        attempt: failing_try,
        with: decisions.Failed(model.failure(model.Raised("still down"))),
      ))
    {
      Ok(decisions.Ended(ending.DeadlinePassed)) -> Ok(Nil)
      other -> Error("a failure after the deadline: " <> string.inspect(other))
    },
  )
  use after <- result.try(history())
  use Nil <- result.try(expect(
    after == before && list.length(after) == 3,
    "the late failure wrote: " <> string.inspect(after),
  ))
  use recorded <- result.try(
    within(again, recommend_held(replies, _, late_try, late, output: "tarde"))
    |> result.map_error(said)
    |> result.try(made),
  )
  use Nil <- result.try(expect(
    recorded.status == occurrence.Expired(ending.DeadlinePassed)
      && recorded.policy_version == None
      && kinds(recorded) == ["expected", "expired", "recommended"],
    "the late recommendation is " <> string.inspect(recorded.status),
  ))
  use rows <- result.try(effects(again, replies))
  use Nil <- result.try(expect(rows == [], "something was released"))
  use notices <- result.try(
    transaction(again, fn(tx) {
      again.adapter.inspect.notices(tx) |> store_text
    }),
  )
  let noticed = fn(id) {
    list.count(notices, fn(notice: store.Notice) { notice.occurrence == id })
  }
  use Nil <- result.try(expect(
    list.all([failing, waiting, late, late_first], fn(id) { noticed(id) == 1 }),
    "settlement notices: "
      <> string.inspect(
      list.map([failing, waiting, late, late_first], fn(id) {
        #(id, noticed(id))
      }),
    ),
  ))
  let result = invariants(again, [replies])
  again.adapter.cleanup()
  result
}

fn kinds(known: occurrence.Occurrence(o)) -> List(String) {
  list.map(known.entries, fn(e) { entry.kind(e.event) })
}

/// Five records about five subjects end four ways; the runtime delivers
/// their settlement notices. The follower writes one row per call in the
/// delivery's transaction, with no de-duplication, so a notice dropped or
/// delivered twice shows.
fn every_notice(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "notices"), None), asking("finance"))
  let table = unique(target, "followed")
  let key = fn(name) { unique(target, name) }
  let #(superseded, lapsed, late, woken, rejected) = #(
    key("superseded"),
    key("lapsed"),
    key("late"),
    key("woken"),
    key("rejected"),
  )
  let about = fn(id) { Subject("person", id) }
  let deadline =
    timestamp.add(target.backlog.now(), duration.minutes(1))
    |> wire.milliseconds
    |> wire.from_milliseconds
  let expect_by = fn(tx, id) {
    expect_by(desk, tx, key: id, about: about(id), by: deadline)
  }
  use Nil <- result.try(
    within(target, fn(tx) {
      use Nil <- result.try(expect_for_a_day(
        desk,
        tx,
        key: superseded,
        about: about(superseded),
      ))
      use _ <- result.try(decisions.happened(
        desk,
        tx,
        "superseded",
        about: about(superseded),
      ))
      use Nil <- result.try(expect_by(tx, lapsed))
      use Nil <- result.try(expect_by(tx, late))
      use Nil <- result.try(expect_by(tx, woken))
      use _ <- result.try(recommend(
        desk,
        tx,
        rejected,
        about: about(rejected),
        output: "no",
        by: Rules("rules", "1"),
        score: 0.5,
      ))
      open_and_decide(
        desk,
        tx,
        rejected,
        Validator(subject: "bia", holds: ["finance"]),
        Reject(Reason("no", None)),
      )
    })
    |> stands
    |> result.map_error(said),
  )
  use late_try <- result.try(
    within(target, take_try(desk, _, late)) |> result.map_error(said),
  )
  use woken_try <- result.try(
    within(target, take_try(desk, _, woken)) |> result.map_error(said),
  )
  // Past the deadline, the late key is recommended before any wake-up; the
  // woken key is expired by its wake-up first, which admits its notice
  // while it has not begun, and recommended after: its notice is read at
  // delivery, as begun.
  target.advance(duration.minutes(2))
  use _ <- result.try(
    within(target, decisions.wake(desk, _, occurrence: to_key(woken)))
    |> result.map_error(said),
  )
  use _ <- result.try(
    within(target, recommend_held(desk, _, woken_try, woken, output: "tarde"))
    |> result.map_error(said),
  )
  use _ <- result.try(
    within(target, recommend_held(desk, _, late_try, late, output: "tarde"))
    |> result.map_error(said),
  )
  let follow = fn(tx, record: decisions.Record(String)) {
    target.add(tx, table, handed(record))
    |> result.map_error(decisions.ApplicationFailed)
  }
  let config =
    runtime.config(
      target.backlog,
      points: [runtime.point(desk, settled: follow)],
      work: nothing,
    )
    |> quick
  use supervisor <- result.try(start_runtime(config))
  let rows = fn() {
    transaction(target, target.rows(_, table)) |> result.unwrap([])
  }
  let keys = [superseded, lapsed, late, woken, rejected]
  let settled =
    wait_until(
      fn() {
        list.length(rows()) >= list.length(keys)
        || {
          // The head first: a lapse and its notice commit together, so
          // an empty backlog read after it holds no notice of the lapse.
          status_of(target, lapsed) == Ok("expired")
          && target.backlog.undelivered(100) == Ok([])
        }
      },
      within: 20_000,
      every: 5,
    )
  // Let a delivery in flight finish before counting.
  process.sleep(50)
  stop_runtime(supervisor)
  let followed = rows()
  use undelivered <- result.try(target.backlog.undelivered(100) |> store_text)
  use aside <- result.try(target.backlog.aside() |> store_text)
  use Nil <- result.try(expect(
    settled,
    "the runtime did not settle its notices",
  ))
  let wanted = [
    superseded <> " not begun, superseded",
    lapsed <> " not begun, deadline passed",
    late <> " begun, expired, deadline passed",
    woken <> " begun, expired, deadline passed",
    rejected <> " begun, rejected",
  ]
  use Nil <- result.try(expect(
    list.sort(followed, string.compare) == list.sort(wanted, string.compare),
    "the follower was handed "
      <> string.inspect(followed)
      <> " where "
      <> string.inspect(wanted)
      <> " was due",
  ))
  use Nil <- result.try(expect(
    undelivered == [] && aside == [],
    "notices left: " <> string.inspect(#(undelivered, aside)),
  ))
  use notices <- result.try(
    transaction(target, fn(tx) {
      target.adapter.inspect.notices(tx) |> store_text
    }),
  )
  use Nil <- result.try(expect(
    list.all(keys, fn(id) {
      list.count(notices, fn(notice: store.Notice) { notice.occurrence == id })
      == 1
    }),
    "settlement notices: " <> string.inspect(notices),
  ))
  invariants(target, [desk])
}

/// What a follower was handed, as one line: the key, whether the record
/// had begun, and how it ended.
fn handed(record: decisions.Record(String)) -> String {
  let cause = fn(cause) {
    case cause {
      ending.Superseded(_) -> "superseded"
      ending.DeadlinePassed -> "deadline passed"
      ending.Recalled -> "recalled"
      ending.Abandoned(_) -> "abandoned"
      ending.GaveUp(_) -> "gave up"
    }
  }
  case record {
    decisions.NotBegun(pending) ->
      decisions.key_to_string(pending.id)
      <> " not begun, "
      <> option.map(pending.ended, cause) |> option.unwrap("not ended")
    decisions.Begun(known) ->
      decisions.key_to_string(known.id)
      <> " begun, "
      <> occurrence.status_name(known.status)
      <> case known.status {
        occurrence.Expired(ended) -> ", " <> cause(ended)
        _ -> ""
      }
  }
}

/// The key of a record handed to a follower.
fn key_of(record: decisions.Record(o)) -> String {
  case record {
    decisions.Begun(known) -> decisions.key_to_string(known.id)
    decisions.NotBegun(pending) -> decisions.key_to_string(pending.id)
  }
}

fn b5(target: Target(tx), load: Load) -> Result(Nil, String) {
  let automatic =
    desk(target, point(unique(target, "auto"), None), proceeding())
  let held =
    desk(
      target,
      point(unique(target, "held"), Some(duration.milliseconds(30))),
      proceeding(),
    )
  let asked =
    desk(target, point(unique(target, "asked"), None), asking("support"))
  let slow =
    model.new(fn(_, _) {
      process.sleep(2 + int.random(8))
      Ok(Recommendation(
        output: "done",
        by: Rules("rules", "1"),
        explanation: RuleFired("stress"),
        signals: [fact.set(score(), 1.0)],
        reads: vocabulary.no_reads,
      ))
    })
    |> isolated.model(within: duration.seconds(2), heap: stress_heap())
  let work = fn(submitted: Submitted) {
    let chosen = case submitted.payload {
      "auto" -> automatic
      "held" -> held
      _ -> asked
    }
    decisions.work(
      chosen,
      in: within_attempted(target, _),
      key: submitted.key,
      try: isolated.try(
        source: "stress",
        context: Manifest(refs: [], renderer: "stress-1"),
        sources: model.recorded(context: [], reads: []),
        model: slow,
      ),
    )
    |> runtime.handled
  }
  // What follows a settlement: one row per occurrence, written in the
  // delivery's own transaction.
  let follow = fn(tx, record: decisions.Record(String)) {
    let id = key_of(record)
    {
      use rows <- result.try(target.rows(tx, "followed"))
      case list.contains(rows, id) {
        True -> Ok(Nil)
        False -> target.add(tx, "followed", id)
      }
    }
    |> result.map_error(decisions.ApplicationFailed)
  }
  let triggers = load.b5_triggers
  let prefix = unique(target, "c")
  let submit = fn(batch: List(Int)) {
    transaction(target, fn(tx) {
      list.try_each(batch, fn(n) {
        let key = prefix <> "-" <> int.to_string(n)
        let #(chosen, payload) = case n % 3 {
          0 -> #(automatic, "auto")
          1 -> #(held, "held")
          _ -> #(asked, "ask")
        }
        // The trigger is expected with its job, so the worker settles a try.
        runtime.submit(
          target.backlog,
          tx,
          chosen,
          key: to_key(key),
          expectation: expectation_for(key, about: ana),
          payload:,
        )
        |> result.map_error(decisions.describe)
        |> result.replace(Nil)
      })
    })
  }
  let config =
    runtime.Config(
      ..runtime.config(
        target.backlog,
        points: [
          runtime.point(automatic, settled: follow),
          runtime.point(held, settled: follow),
          runtime.point(asked, settled: follow),
        ],
        work:,
      ),
      workers: 8,
    )
    |> quick
  use tree <- result.try(start_runtime(config))
  let asked_name = decisions.name(decisions.point_of(asked))
  let validators =
    list.map(numbers(1, 4), fn(n) {
      process.spawn_unlinked(fn() {
        validate(
          target,
          asked,
          asked_name,
          Validator("v" <> int.to_string(n), ["support"]),
        )
      })
    })
  // Time passes, so holds end.
  let clock = process.spawn_unlinked(fn() { tick(target) })
  let kills = process.new_subject()
  let chaos = process.spawn_unlinked(fn() { kill_one(tree, kills) })
  // The triggers arrive in six waves, and each wave after the first waits
  // for a kill, so at least five children die while occurrences move,
  // however fast the store is.
  let waves =
    list.sized_chunk(numbers(1, triggers), int.max(1, { triggers + 5 } / 6))
  use killed_while_feeding <- result.try(
    list.index_map(waves, fn(wave, index) { #(index, wave) })
    |> list.try_fold(0, fn(killed, pair) {
      let #(index, wave) = pair
      use killed <- result.try(case index {
        0 -> Ok(killed)
        _ -> await_kill(kills) |> result.replace(killed + 1)
      })
      submit(wave) |> result.replace(killed)
    }),
  )
  // A load too small for six waves still waits for five kills.
  use killed_while_feeding <- result.try(
    list.try_fold(
      numbers(killed_while_feeding + 1, 5),
      killed_while_feeding,
      fn(killed, _) { await_kill(kills) |> result.replace(killed + 1) },
    ),
  )
  let settled =
    wait_until(
      fn() {
        case transaction(target, target.rows(_, "followed")) {
          Ok(rows) -> list.length(rows) == triggers
          Error(_) -> False
        }
      },
      within: 60_000,
      every: 5,
    )
  process.kill(chaos)
  list.each(validators, process.kill)
  process.kill(clock)
  process.sleep(20)
  stop_runtime(tree)
  let killed = killed_while_feeding + list.length(drain(kills, []))
  use followed <- result.try(
    transaction(target, fn(tx) { target.rows(tx, "followed") }),
  )
  use aside <- result.try(target.backlog.aside() |> store_text)
  use auto_rows <- result.try(effects(target, automatic))
  use held_rows <- result.try(effects(target, held))
  use asked_rows <- result.try(effects(target, asked))
  use Nil <- result.try(expect(
    settled,
    int.to_string(list.length(followed))
      <> " of "
      <> int.to_string(triggers)
      <> " settled",
  ))
  use Nil <- result.try(expect(
    killed >= 5,
    "only " <> int.to_string(killed) <> " children were killed",
  ))
  use Nil <- result.try(expect(
    aside == [],
    "set aside: " <> string.inspect(aside),
  ))
  use Nil <- result.try(expect(
    list.length(auto_rows) == triggers / 3
      && list.length(held_rows) == { triggers + 2 } / 3
      && list.length(asked_rows) == { triggers + 1 } / 3,
    "effects "
      <> string.inspect(#(
      list.length(auto_rows),
      list.length(held_rows),
      list.length(asked_rows),
    )),
  ))
  invariants(target, [automatic, held, asked])
}

fn await_kill(kills: process.Subject(Nil)) -> Result(Nil, String) {
  process.receive(kills, 10_000)
  |> result.replace_error("no child of the runtime was killed within 10 s")
}

fn within_attempted(
  target: Target(tx),
  body: fn(tx) -> Result(a, Refusal),
) -> Result(a, Refusal) {
  case within(target, body) {
    Ok(value) -> Ok(value)
    Error(Refused(refusal)) -> Error(refusal)
    Error(failed) ->
      Error(decisions.StoreFailed(store.Unavailable(said(failed))))
  }
}

fn validate(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  name: String,
  validator: vocabulary.Validator,
) -> Nil {
  case
    transaction(target, fn(tx) {
      target.adapter.port.waiting(tx, name, ana) |> store_text
    })
  {
    Ok([_, ..] as waiting) -> {
      let assert [id, ..] = list.shuffle(waiting)
      let answer =
        within(target, open_and_decide(desk, _, id, validator, Approve))
      assert stands(answer) != Error(VerdictWasRefused)
    }
    _ -> process.sleep(3)
  }
  validate(target, desk, name, validator)
}

fn tick(target: Target(tx)) -> Nil {
  process.sleep(10)
  target.advance(duration.milliseconds(30))
  tick(target)
}

fn kill_one(tree: Pid, kills: process.Subject(Nil)) -> Nil {
  process.sleep(50)
  case list.shuffle(runtime.children(tree)) {
    [#(_, child), ..] -> {
      process.kill(child)
      process.send(kills, Nil)
    }
    [] -> Nil
  }
  kill_one(tree, kills)
}

fn b6(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let healthy =
    desk(
      target,
      point(unique(target, "reply"), Some(duration.minutes(1))),
      proceeding(),
    )
  let poisoned_point = unique(target, "poisoned")
  let poisoned =
    desk(target, point(poisoned_point, Some(duration.minutes(1))), proceeding())
  let failing =
    desk(target, point(unique(target, "failing"), None), proceeding())
  let keys = [unique(target, "a"), unique(target, "b")]
  let bad = unique(target, "bad")
  let doomed = unique(target, "doomed")
  use Nil <- result.try(
    within(target, fn(tx) {
      use Nil <- result.try(
        list.try_each(keys, fn(key) {
          recommend(
            healthy,
            tx,
            key,
            about: ana,
            output: "Olá",
            by: Person("bia"),
            score: 1.0,
          )
          |> result.replace(Nil)
        }),
      )
      use _ <- result.try(recommend(
        poisoned,
        tx,
        bad,
        about: ana,
        output: "Olá",
        by: Person("bia"),
        score: 1.0,
      ))
      recommend(
        failing,
        tx,
        unique(target, "f"),
        about: ana,
        output: "x",
        by: Rules("rules", "1"),
        score: 1.0,
      )
      |> result.replace(Nil)
    })
    |> result.map_error(said),
  )
  use Nil <- result.try(
    transaction(target, fn(tx) {
      runtime.submit(
        target.backlog,
        tx,
        healthy,
        key: to_key(doomed),
        expectation: expectation_for(doomed, about: ana),
        payload: "",
      )
      |> result.map_error(decisions.describe)
      |> result.replace(Nil)
    }),
  )
  use Nil <- result.try(target.poison(to_key(bad)))
  // The bad record is visible as what it is: a typed refusal, not a crash.
  use Nil <- result.try(
    transaction(target, fn(tx) {
      case decisions.read(poisoned, tx, occurrence: to_key(bad)) {
        Error(decisions.Unreadable(_)) -> Ok(Nil)
        other -> Error("the poisoned record read as " <> string.inspect(other))
      }
    }),
  )
  target.advance(duration.minutes(2))
  // Three attempts, set here so the scenario does not depend on the
  // runtime's default.
  let config =
    runtime.Config(
      ..runtime.config(
        target.backlog,
        points: [
          runtime.point(healthy, settled: runtime.nothing_follows),
          runtime.point(poisoned, settled: runtime.nothing_follows),
          runtime.point(failing, settled: fn(_, _) {
            Error(decisions.ApplicationFailed("what follows always fails"))
          }),
        ],
        work: fn(_) {
          Error(decisions.ApplicationFailed("this trigger always fails"))
        },
      ),
      attempts: 3,
    )
    |> quick
  use tree <- result.try(start_runtime(config))
  let done =
    wait_until(
      fn() {
        case effects(target, healthy), target.backlog.aside() {
          Ok(rows), Ok(aside) ->
            list.length(rows) == 2 && list.length(aside) == 3
          _, _ -> False
        }
      },
      within: 20_000,
      every: 5,
    )
  stop_runtime(tree)
  use aside <- result.try(target.backlog.aside() |> store_text)
  use Nil <- result.try(expect(done, "set aside: " <> string.inspect(aside)))
  let doomed_key = to_key(doomed)
  let kinds =
    list.map(aside, fn(entry) {
      case entry.job {
        backlog.WakeJob(wake) if wake.occurrence == bad -> "poisoned wake-up"
        backlog.NoticeJob(_) -> "failing notice"
        backlog.TriggerJob(submitted) if submitted.key == doomed_key ->
          "failing trigger"
        _ -> "something else"
      }
    })
    |> list.sort(string.compare)
  use Nil <- result.try(expect(
    kinds == ["failing notice", "failing trigger", "poisoned wake-up"],
    "set aside: " <> string.inspect(kinds),
  ))
  // A record that does not decode is set aside at once; a handler that
  // keeps failing, after three attempts.
  let attempts =
    list.map(aside, fn(entry) {
      case entry.job {
        backlog.WakeJob(_) -> #("wake-up", entry.attempts)
        backlog.NoticeJob(_) -> #("notice", entry.attempts)
        backlog.TriggerJob(_) -> #("trigger", entry.attempts)
      }
    })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  use Nil <- result.try(expect(
    attempts == [#("notice", 3), #("trigger", 3), #("wake-up", 0)],
    "attempts: " <> string.inspect(attempts),
  ))
  // The record that does not decode is set aside with its wake-up: it no
  // longer waits, so no supersession and no queue meets it again.
  use still <- result.try(
    transaction(target, fn(tx) {
      target.adapter.port.waiting(tx, poisoned_point, ana) |> store_text
    }),
  )
  use Nil <- result.try(expect(
    !list.contains(still, bad),
    "the poisoned record still waits: " <> string.inspect(still),
  ))
  // The trigger set aside abandoned its key's expectation, with the
  // reason, in the transaction that set it aside.
  use doomed_record <- result.try(
    within(target, decisions.read_record(healthy, _, key: to_key(doomed)))
    |> result.map_error(said),
  )
  use Nil <- result.try(case doomed_record {
    decisions.NotBegun(occurrence.Pending(
      ended: Some(ending.Abandoned("set aside: " <> _)),
      ..,
    )) -> Ok(Nil)
    other -> Error("the doomed trigger's key is " <> handed(other))
  })
  invariants(target, [healthy])
}

fn b7(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let desk = desk(target, point(unique(target, "modelled"), None), proceeding())
  let key = unique(target, "modelled")
  let raises = model.new(fn(_, _) { panic as "the model raised" })
  let hangs =
    model.new(fn(_, _) {
      process.sleep_forever()
      Error(model.failure(model.Declined("unreachable")))
    })
  let sound =
    model.new(fn(_, _) {
      Ok(Recommendation(
        "ok",
        Rules("r", "1"),
        RuleFired("r"),
        [fact.set(score(), 1.0)],
        vocabulary.no_reads,
      ))
    })
  // A failure is settled as a try of the key's expectation.
  use Nil <- result.try(
    within(target, expect_for_a_day(desk, _, key:, about: ana))
    |> result.map_error(said),
  )
  let run = fn(chosen, ms) {
    decisions.work(
      desk,
      in: within_attempted(target, _),
      key: to_key(key),
      try: isolated.try(
        source: "stress",
        context: Manifest(refs: [], renderer: "stress-1"),
        sources: model.recorded(context: [], reads: []),
        model: isolated.model(
          chosen,
          within: duration.milliseconds(ms),
          heap: stress_heap(),
        ),
      ),
    )
  }
  // The last failure on the record, as the next try sees it.
  let last_failure = fn() {
    within(target, decisions.read_record(desk, _, key: to_key(key)))
    |> result.map_error(said)
    |> result.try(fn(record) {
      case record {
        decisions.NotBegun(pending) ->
          list.last(pending.attempts)
          |> result.map(fn(attempt) { attempt.failure.cause })
          |> result.replace_error("no failed attempt on the record")
        decisions.Begun(_) -> Error("the record began")
      }
    })
  }
  use Nil <- result.try(case run(raises, 1000) {
    Ok(decisions.Tried(standing: decisions.Open(next), ..)) ->
      case decisions.attempt_number(next), last_failure() {
        2, Ok(model.Raised(_)) -> Ok(Nil)
        number, cause ->
          Error(
            "a model that raises left try "
            <> int.to_string(number)
            <> " after "
            <> string.inspect(cause),
          )
      }
    other -> Error("a model that raises gave " <> string.inspect(other))
  })
  let started = monotonic_ms()
  let hung = run(hangs, 50)
  let took = monotonic_ms() - started
  use Nil <- result.try(case hung {
    Ok(decisions.Tried(standing: decisions.Open(next), ..)) ->
      case decisions.attempt_number(next), last_failure() {
        3, Ok(model.Deadline(_)) -> Ok(Nil)
        number, cause ->
          Error(
            "a model that hangs left try "
            <> int.to_string(number)
            <> " after "
            <> string.inspect(cause),
          )
      }
    other -> Error("a model that hangs gave " <> string.inspect(other))
  })
  use Nil <- result.try(expect(
    took >= 50,
    "the deadline of 50 ms took " <> int.to_string(took) <> " ms",
  ))
  // The caller is alive, and a sound model recommends under the same key
  // with both failed attempts kept at the start of the record.
  use Nil <- result.try(case run(sound, 1000) {
    Ok(decisions.Made(occurrence: known, ..)) ->
      expect(
        list.length(known.attempts) == 2,
        int.to_string(list.length(known.attempts)) <> " attempts on the record",
      )
    other -> Error("a sound model gave " <> string.inspect(other))
  })
  invariants(target, [desk])
}

@external(erlang, "decisions_otp_ffi", "monotonic_us")
fn monotonic_us() -> Int

fn monotonic_ms() -> Int {
  monotonic_us() / 1000
}

/// A policy this module writes as a literal, which is well formed.
@internal
pub fn well_formed(
  version version: Int,
  rules rules: List(policy.Rule),
  otherwise otherwise: policy.Eligible,
) -> Policy {
  let assert Ok(made) = policy.new(version:, rules:, otherwise:)
  made
}

fn stop_text(stop: vocabulary.Stop) -> String {
  case stop {
    vocabulary.Refuse(reason:) | vocabulary.Unsure(reason:) -> reason
    vocabulary.Contended(detail:) -> detail
  }
}

// -- S21: expectations under real races ------------------------------------------
//
// Every failure a scenario settles is marked with the worker and the number
// of the Attempt it settles ("w3 #2"), so the record itself shows which
// holder wrote each `attempt_failed`: the i-th must carry "#i".

fn ex_failure(worker: Int, number: Int) -> model.Failure {
  model.failure(model.Raised(
    "w" <> int.to_string(worker) <> " #" <> int.to_string(number),
  ))
}

fn ex_expect(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
  by: decisions.Deadline,
  tries: decisions.Tries,
) -> Result(decisions.Standing(String), String) {
  within(target, decisions.expect(
    desk,
    _,
    key: to_key(key),
    expectation: expectation_due(key, about: ana, by:, tries:),
  ))
  |> result.map_error(said)
}

/// Expect `key` with plenty of tries and return its attempt 1.
fn ex_first_attempt(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
  by: decisions.Deadline,
) -> Result(decisions.Attempt, String) {
  use first <- result.try(ex_expect(target, desk, key, by, budget.plenty))
  ex_open(Ok(first), 1)
}

fn ex_attempt(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
) -> Result(decisions.Standing(String), Said) {
  within(target, decisions.attempt(desk, _, key: to_key(key)))
}

fn ex_settle(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  attempt: decisions.Attempt,
  outcome: decisions.Outcome(String),
) -> Result(decisions.Standing(String), Said) {
  within(target, decisions.settle(desk, _, attempt:, with: outcome))
}

fn ex_open(
  standing: Result(decisions.Standing(String), a),
  number: Int,
) -> Result(decisions.Attempt, String) {
  case standing {
    Ok(decisions.Open(attempt)) ->
      case decisions.attempt_number(attempt) == number {
        True -> Ok(attempt)
        False ->
          Error(
            "expected attempt "
            <> int.to_string(number)
            <> ", got "
            <> int.to_string(decisions.attempt_number(attempt)),
          )
      }
    other -> Error("expected Open, got " <> string.inspect(other))
  }
}

/// How a record under a key ended, as the audit read it.
type Fate {
  StillOpen
  RecommendedOnTime
  /// Recommended after the expectation ended (after a lapse, an abandon
  /// or a give-up); the occurrence starts `Expired(cause)`.
  RecommendedLate(ending.ExpiryCause)
  EndedFirst(ending.ExpiryCause)
}

type Audited {
  Audited(
    fate: Fate,
    failed: Int,
    /// Who wrote each `attempt_failed`, in order ("w3 #2").
    marks: List(String),
    output: Option(String),
    occurrence_status: Option(String),
    /// The id of the one recommended occurrence, if any.
    id: Option(decisions.Key),
  )
}

fn fate_cause(fate: Fate) -> Option(ending.ExpiryCause) {
  case fate {
    RecommendedLate(cause) | EndedFirst(cause) -> Some(cause)
    StillOpen | RecommendedOnTime -> None
  }
}

fn fate_name(fate: Fate) -> String {
  let cause = fn(cause) {
    case cause {
      ending.DeadlinePassed -> "deadline"
      ending.Abandoned(_) -> "abandoned"
      ending.GaveUp(_) -> "gave_up"
      ending.Superseded(_) -> "superseded"
      ending.Recalled -> "recalled"
    }
  }
  case fate {
    StillOpen -> "open"
    RecommendedOnTime -> "recommended_on_time"
    RecommendedLate(c) -> "late_after_" <> cause(c)
    EndedFirst(c) -> "ended_" <> cause(c)
  }
}

/// Read a key's record through the port and check what S21 claims of any
/// record under the settle rules: every entry decodes and the record folds;
/// the i-th `attempt_failed` was written by a holder of Attempt i; at most
/// one ending, the last entry before the recommendation; only a lapse, an
/// abandon or a give-up is followed by anything, and then only by the
/// late recommendation, whose occurrence starts `Expired(that cause)`; at
/// most one `recommended` entry; at most one settlement notice, and
/// exactly one once the record ended or its occurrence started expired; a
/// wake-up is pending exactly while the record is open with a deadline.
fn ex_audit(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
) -> Result(Audited, String) {
  use stored <- result.try(load_entries(target, key))
  use entries <- result.try(
    list.try_map(stored, entry.from_stored(_, wire.text()))
    |> result.map_error(fn(reason) { key <> " does not decode: " <> reason }),
  )
  use record <- result.try(
    transaction(target, fn(tx) {
      decisions.read_record(desk, tx, key: to_key(key))
      |> result.map_error(fn(refusal) {
        key <> " does not fold: " <> decisions.describe(refusal)
      })
    }),
  )
  use #(notices, wakes) <- result.try(
    transaction(target, fn(tx) {
      use notices <- result.try(
        target.adapter.inspect.notices(tx) |> store_text,
      )
      use wakes <- result.try(target.adapter.inspect.wakes(tx) |> store_text)
      Ok(#(notices, wakes))
    }),
  )
  let noticed =
    list.count(notices, fn(notice: store.Notice) { notice.occurrence == key })
  let waking =
    list.count(wakes, fn(wake: store.Wake) { wake.occurrence == key })
  let marks =
    list.filter_map(entries, fn(e: entry.Entry(String)) {
      case e.event {
        entry.AttemptFailed(failure:, ..) ->
          case failure.cause {
            model.Raised(reason) -> Ok(reason)
            other -> Ok(string.inspect(other))
          }
        _ -> Error(Nil)
      }
    })
  use Nil <- result.try(
    list.index_map(marks, fn(mark, index) { #(mark, index + 1) })
    |> list.try_each(fn(pair) {
      expect(
        string.ends_with(pair.0, " #" <> int.to_string(pair.1)),
        key
          <> ": attempt_failed number "
          <> int.to_string(pair.1)
          <> " was written by "
          <> pair.0
          <> "; all: "
          <> string.inspect(marks),
      )
    }),
  )
  let kinds =
    list.map(entries, fn(e: entry.Entry(String)) { entry.kind(e.event) })
  let #(before, after) =
    list.split_while(entries, fn(e: entry.Entry(String)) {
      entry.kind(e.event) != "recommended"
    })
  let causes =
    list.filter_map(before, fn(e: entry.Entry(String)) {
      case e.event {
        entry.Expired(cause) -> Ok(cause)
        _ -> Error(Nil)
      }
    })
  let last_kind =
    list.last(before)
    |> result.map(fn(e: entry.Entry(String)) { entry.kind(e.event) })
  let late_allowed = fn(cause) {
    case cause {
      ending.DeadlinePassed | ending.Abandoned(_) | ending.GaveUp(_) -> True
      ending.Superseded(_) | ending.Recalled -> False
    }
  }
  use ended <- result.try(case causes, after {
    [], _ -> Ok(None)
    [cause], [] if last_kind == Ok("expired") -> Ok(Some(cause))
    [cause], [_, ..] if last_kind == Ok("expired") ->
      case late_allowed(cause) {
        True -> Ok(Some(cause))
        False -> Error(key <> ": recommended after " <> string.inspect(cause))
      }
    _, _ -> Error(key <> ": endings out of place: " <> string.inspect(kinds))
  })
  use Nil <- result.try(expect(
    list.count(kinds, fn(kind) { kind == "recommended" }) <= 1,
    key <> ": two recommendations: " <> string.inspect(kinds),
  ))
  use #(fate, output, status, id) <- result.try(case record, ended {
    decisions.NotBegun(_), None -> Ok(#(StillOpen, None, None, None))
    decisions.NotBegun(_), Some(cause) ->
      Ok(#(EndedFirst(cause), None, None, None))
    decisions.Begun(known), None ->
      Ok(#(
        RecommendedOnTime,
        Some(known.recommendation.output),
        Some(occurrence.status_name(known.status)),
        Some(known.id),
      ))
    decisions.Begun(known), Some(cause) ->
      case known.status == occurrence.Expired(cause) {
        True ->
          Ok(#(
            RecommendedLate(cause),
            Some(known.recommendation.output),
            Some(occurrence.status_name(known.status)),
            Some(known.id),
          ))
        False ->
          Error(
            key
            <> ": recommended after "
            <> string.inspect(cause)
            <> " but its status is "
            <> occurrence.status_name(known.status),
          )
      }
  })
  let notice_due = case fate {
    EndedFirst(_) | RecommendedLate(_) -> True
    StillOpen | RecommendedOnTime -> False
  }
  use Nil <- result.try(expect(
    noticed
      == case notice_due {
      True -> 1
      False -> 0
    },
    key
      <> ": "
      <> int.to_string(noticed)
      <> " settlement notices for "
      <> string.inspect(kinds),
  ))
  use Nil <- result.try(expect(
    { fate == StillOpen } == { waking == 1 } && waking <= 1,
    key
      <> ": "
      <> int.to_string(waking)
      <> " wake-ups pending for "
      <> string.inspect(kinds),
  ))
  Ok(Audited(
    fate:,
    failed: list.length(marks),
    marks:,
    output:,
    occurrence_status: status,
    id:,
  ))
}

/// What a racer does with the attempt it holds: settle it with an outcome,
/// or ask for the key's next attempt.
type Move {
  Settles(decisions.Outcome(String))
  Attempts
}

/// One racer's move and the standing it was answered.
type Answer =
  #(Move, Result(decisions.Standing(String), String))

fn ex_move(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
  attempt: decisions.Attempt,
  move: Move,
) -> Answer {
  let answer = case move {
    Settles(outcome) -> ex_settle(target, desk, attempt, outcome)
    Attempts -> ex_attempt(target, desk, key)
  }
  #(move, result.map_error(answer, said))
}

fn move_name(move: Move) -> String {
  case move {
    Settles(decisions.Recommend(_)) -> "recommend"
    Settles(decisions.Failed(_)) -> "failed"
    Settles(decisions.GaveUp(_)) -> "gave up"
    Settles(decisions.Abandon(_)) -> "abandon"
    Attempts -> "attempt"
  }
}

/// Settle with the recommendation of `output`.
fn recommends(key: String, output: String) -> Move {
  Settles(decisions.Recommend(proposal_by_rules(key, output:)))
}

/// The tally's `B2`: a recommendation that was settled and is not the one on
/// the record (lost to a give-up or an abandon before it). always 0.
fn ex_b2(answers: List(Answer), audited: Audited) -> Int {
  list.count(answers, fn(answer) {
    case answer {
      #(Settles(decisions.Recommend(_)), Ok(decisions.Recommended(known))) ->
        !the_records(known, audited)
      #(Settles(decisions.Recommend(_)), _) -> True
      _ -> False
    }
  })
}

/// Whether a verb answered the recommendation the record holds: its id,
/// which is the key and so the same for every recommendation of it, and
/// its output, which tells one holder's recommendation from another's.
/// Not the whole occurrence, whose later entries may differ.
fn the_records(known: occurrence.Occurrence(String), audited: Audited) -> Bool {
  Some(known.id) == audited.id
  && Some(known.recommendation.output) == audited.output
}

/// The tally's `B3`: a give-up or an abandon that left the key open (a stale
/// one dropped). a give-up or an abandon always ends an open key.
fn ex_b3(answers: List(Answer)) -> Int {
  list.count(answers, fn(answer) {
    case answer {
      #(Settles(decisions.GaveUp(_)), Ok(decisions.Open(_)))
      | #(Settles(decisions.Abandon(_)), Ok(decisions.Open(_))) -> True
      _ -> False
    }
  })
}

/// Every other answer agrees with the one ending the record holds: the
/// recommended occurrence is the record's, an ending is the record's, and
/// only a failure or an attempt answers Open.
fn ex_agrees(
  key: String,
  audited: Audited,
  answer: Answer,
) -> Result(Nil, String) {
  let #(move, standing) = answer
  let wrong = fn() {
    Error(
      key
      <> ": "
      <> move_name(move)
      <> " answered "
      <> string.inspect(standing)
      <> " but the record ended "
      <> string.inspect(audited),
    )
  }
  case move, standing {
    // Counted by ex_b2 and ex_b3.
    Settles(decisions.Recommend(_)), _
    | Settles(decisions.GaveUp(_)), Ok(decisions.Open(_))
    | Settles(decisions.Abandon(_)), Ok(decisions.Open(_))
    -> Ok(Nil)
    _, Error(_) -> wrong()
    _, Ok(decisions.Recommended(known)) ->
      case the_records(known, audited) {
        True -> Ok(Nil)
        False -> wrong()
      }
    _, Ok(decisions.Ended(cause)) ->
      case Some(cause) == fate_cause(audited.fate) {
        True -> Ok(Nil)
        False -> wrong()
      }
    Settles(decisions.Failed(_)), Ok(decisions.Open(_))
    | Attempts, Ok(decisions.Open(_))
    -> Ok(Nil)
  }
}

/// Counts of what the trials came to, printed as one `TALLY` line per
/// run so that repeated runs can be summed; B2 and B3 are always present.
fn ex_tally(name: String, tags: List(List(String))) -> Dict(String, Int) {
  let counts =
    list.fold(
      list.flatten(tags),
      dict.from_list([#("B2", 0), #("B3", 0)]),
      fn(counts, tag) {
        dict.upsert(counts, tag, fn(n) { option.unwrap(n, 0) + 1 })
      },
    )
  let line =
    dict.to_list(counts)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.map(fn(pair) { pair.0 <> "=" <> int.to_string(pair.1) })
    |> string.join(" ")
  io.println(
    "TALLY "
    <> name
    <> " trials="
    <> int.to_string(list.length(tags))
    <> " "
    <> line,
  )
  counts
}

fn ex_no_breaks(
  name: String,
  counts: Dict(String, Int),
) -> Result(Nil, String) {
  let b2 = dict.get(counts, "B2") |> result.unwrap(0)
  let b3 = dict.get(counts, "B3") |> result.unwrap(0)
  expect(
    b2 == 0 && b3 == 0,
    name
      <> ": B2 (a settled recommendation not on the record) = "
      <> int.to_string(b2)
      <> ", B3 (a give-up or an abandon that left the key open) = "
      <> int.to_string(b3),
  )
}

/// S21a: N holders of one number all fail it; then N holders of the next
/// number mix failures and recommendations.
fn s21_one_number(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "s21-number"), None), asking("finance"))
  let racers = 16
  let rounds = 4
  let trials = int.max(2, load.a1_trials / 4)
  use tags <- result.try(
    list.try_map(numbers(1, trials), fn(_trial) {
      let key = unique(target, "number")
      use _ <- result.try(ex_first_attempt(
        target,
        desk,
        key,
        decisions.Within(duration.minutes(30)),
      ))
      use Nil <- result.try(
        list.try_each(numbers(1, rounds), fn(round) {
          let held =
            race(numbers(1, racers), fn(_) { ex_attempt(target, desk, key) })
          use held <- result.try(list.try_map(held, ex_open(_, round)))
          let settled =
            race(list.index_map(held, fn(a, i) { #(i + 1, a) }), fn(pair) {
              ex_settle(
                target,
                desk,
                pair.1,
                decisions.Failed(ex_failure(pair.0, round)),
              )
            })
          use _ <- result.try(list.try_map(settled, ex_open(_, round + 1)))
          use audited <- result.try(ex_audit(target, desk, key))
          expect(
            audited.failed == round && audited.fate == StillOpen,
            key
              <> " after round "
              <> int.to_string(round)
              <> ": "
              <> string.inspect(audited),
          )
        }),
      )
      let number = rounds + 1
      let held =
        race(numbers(1, racers), fn(_) { ex_attempt(target, desk, key) })
      use held <- result.try(list.try_map(held, ex_open(_, number)))
      let jobs = list.index_map(held, fn(a, i) { #(i + 1, a) })
      let answers =
        race(jobs, fn(pair) {
          let #(racer, attempt) = pair
          ex_move(target, desk, key, attempt, case racer % 2 {
            0 -> recommends(key, "out-" <> int.to_string(racer))
            _ -> Settles(decisions.Failed(ex_failure(racer, number)))
          })
        })
      use audited <- result.try(ex_audit(target, desk, key))
      use Nil <- result.try(list.try_each(answers, ex_agrees(key, audited, _)))
      let offered =
        list.filter_map(jobs, fn(pair) {
          case pair.0 % 2 {
            0 -> Ok("out-" <> int.to_string(pair.0))
            _ -> Error(Nil)
          }
        })
      use Nil <- result.try(expect(
        audited.fate == RecommendedOnTime
          && { audited.failed == rounds || audited.failed == number }
          && case audited.output {
          Some(output) -> list.contains(offered, output)
          None -> False
        },
        key <> " after the mixed round: " <> string.inspect(audited),
      ))
      Ok(
        list.flatten([
          [fate_name(audited.fate)],
          case audited.failed == number {
            True -> ["failure_of_5_before_the_recommendation"]
            False -> []
          },
          list.repeat("B2", ex_b2(answers, audited)),
        ]),
      )
    }),
  )
  use Nil <- result.try(ex_no_breaks("S21a", ex_tally("S21a", tags)))
  invariants(target, [desk])
}

/// S21b: settle(Abandon) races settle(Recommend | Failed | GaveUp) and
/// attempt, all holders of attempt 1, as a set-aside job's abandon races
/// a worker still holding the try. whoever wins, the recommendation is on
/// the record (on time, or late after the abandon or the give-up); a
/// give-up or an abandon ends the key whether it is fresh or stale. Which
/// racer takes the key's lock first is up to the scheduler, so the
/// shuffled trials check what holds whatever the order, and three trials
/// in a set order make each order happen: the recommendation first, the
/// abandon first and the give-up first.
fn s21_abandon_races_settle(
  target: Target(tx),
  load: Load,
) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "s21-abandon"), None), asking("finance"))
  let trials = int.max(4, load.a3_trials / 4)
  let recommend = fn(key, i) { recommends(key, "out-" <> int.to_string(i)) }
  let abandon = fn(i) {
    Settles(decisions.Abandon("reason " <> int.to_string(i)))
  }
  let give_up = fn(i) { Settles(decisions.GaveUp(ex_failure(100 + i, 1))) }
  use Nil <- result.try(
    list.try_each(
      [
        #(fn(key) { [recommend(key, 1), abandon(1)] }, "recommended_on_time"),
        #(fn(key) { [abandon(1), recommend(key, 1)] }, "late_after_abandoned"),
        #(fn(key) { [give_up(1), recommend(key, 1)] }, "late_after_gave_up"),
      ],
      fn(trial) {
        let #(moves, fate) = trial
        let key = unique(target, "abandon-in-order")
        let order = moves(key)
        use attempt <- result.try(ex_first_attempt(
          target,
          desk,
          key,
          decisions.Within(duration.minutes(30)),
        ))
        let answers = list.map(order, ex_move(target, desk, key, attempt, _))
        use audited <- result.try(ex_audit(target, desk, key))
        use Nil <- result.try(
          list.try_each(answers, ex_agrees(key, audited, _)),
        )
        expect(
          fate_name(audited.fate) == fate,
          key
            <> " in the order "
            <> string.inspect(
            list.map(order, fn(move) { #(move_name(move), 1) }),
          )
            <> ", not "
            <> fate
            <> ": "
            <> string.inspect(audited),
        )
      },
    ),
  )
  use tags <- result.try(
    list.try_map(numbers(1, trials), fn(_trial) {
      let key = unique(target, "abandon")
      use attempt <- result.try(ex_first_attempt(
        target,
        desk,
        key,
        decisions.Within(duration.minutes(30)),
      ))
      let racers =
        list.flatten([
          list.map(numbers(1, 4), abandon),
          list.map(numbers(1, 4), recommend(key, _)),
          list.map(numbers(1, 4), fn(i) {
            Settles(decisions.Failed(ex_failure(i, 1)))
          }),
          list.map(numbers(1, 2), give_up),
          list.repeat(Attempts, 2),
        ])
      let answers = race(racers, ex_move(target, desk, key, attempt, _))
      use audited <- result.try(ex_audit(target, desk, key))
      use Nil <- result.try(expect(
        audited.failed <= 1,
        key <> ": " <> string.inspect(audited),
      ))
      use Nil <- result.try(list.try_each(answers, ex_agrees(key, audited, _)))
      let gave_up_by_racer =
        list.any(audited.marks, string.starts_with(_, "w10"))
      Ok(
        list.flatten([
          [fate_name(audited.fate)],
          // The give-up's Attempt 1 was stale: a failure of 1 came first, and
          // the give-up still ended the key.
          case fate_cause(audited.fate), gave_up_by_racer {
            Some(ending.GaveUp(_)), False -> ["stale_gave_up_ended_the_key"]
            Some(ending.GaveUp(_)), True -> ["fresh_gave_up_ended_the_key"]
            // An abandon after a failure of 1 settles a stale try, and
            // still ends the key.
            Some(ending.Abandoned(_)), _ ->
              case audited.failed {
                0 -> ["fresh_abandon_ended_the_key"]
                _ -> ["stale_abandon_ended_the_key"]
              }
            _, _ -> []
          },
          list.repeat("B2", ex_b2(answers, audited)),
          list.repeat("B3", ex_b3(answers)),
        ]),
      )
    }),
  )
  use Nil <- result.try(ex_no_breaks("S21b", ex_tally("S21b", tags)))
  invariants(target, [desk])
}

/// One racer of S21c.
type AtDeadline {
  Moves(Move)
  /// Delivers the wake-up.
  Wakes
  /// Moves the clock past recommend_by.
  Advances
}

/// S21c: at recommend_by, wake-ups race late settles, attempts and
/// abandons. On even trials the clock passes recommend_by before the
/// race; on odd ones a racer moves it during the race.
fn s21_wake_races_late_settle(
  target: Target(tx),
  load: Load,
) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "s21-wake"), None), asking("finance"))
  let trials = int.max(4, load.a3_trials / 4)
  use tags <- result.try(
    list.try_map(numbers(1, trials), fn(trial) {
      let key = unique(target, "wake")
      let deadline =
        timestamp.add(target.backlog.now(), duration.minutes(1))
        |> wire.milliseconds
        |> wire.from_milliseconds
      use attempt <- result.try(ex_first_attempt(
        target,
        desk,
        key,
        decisions.At(deadline),
      ))
      let before = trial % 2 == 0
      case before {
        True -> target.advance(duration.minutes(1))
        False -> Nil
      }
      let racers =
        list.flatten([
          list.repeat(Wakes, 4),
          list.map(numbers(1, 4), fn(i) {
            Moves(recommends(key, "out-" <> int.to_string(i)))
          }),
          list.map(numbers(1, 4), fn(i) {
            Moves(Settles(decisions.Failed(ex_failure(i, 1))))
          }),
          list.repeat(Moves(Attempts), 2),
          list.repeat(Moves(Settles(decisions.Abandon("reason"))), 2),
          case before {
            True -> []
            False -> [Advances]
          },
        ])
      let raced =
        race(racers, fn(racer) {
          case racer {
            Wakes ->
              Error(
                within(target, decisions.wake(desk, _, occurrence: to_key(key)))
                |> result.map(fn(_) { Nil })
                |> result.map_error(said),
              )
            Advances -> {
              // After a moment, so that settles land on both sides of it.
              process.sleep(int.random(4))
              target.advance(duration.minutes(1))
              Error(Ok(Nil))
            }
            Moves(move) -> Ok(ex_move(target, desk, key, attempt, move))
          }
        })
      use Nil <- result.try(
        list.try_each(raced, fn(one) {
          case one {
            Error(Error(reason)) -> Error(key <> ": wake failed: " <> reason)
            _ -> Ok(Nil)
          }
        }),
      )
      let answers = result.values(raced)
      // Deliver what is still due, as a runtime would.
      use _ <- result.try(
        within(target, decisions.wake(desk, _, occurrence: to_key(key)))
        |> result.map_error(said),
      )
      use audited <- result.try(ex_audit(target, desk, key))
      use Nil <- result.try(list.try_each(answers, ex_agrees(key, audited, _)))
      use Nil <- result.try(case before {
        // The deadline passed before anything: one expiry, no failure
        // recorded, the late recommendation recorded expired after it.
        True ->
          expect(
            audited.failed == 0
              && audited.fate == RecommendedLate(ending.DeadlinePassed),
            key <> " (lapsed before the race): " <> string.inspect(audited),
          )
        False ->
          expect(
            audited.failed <= 1
              && case audited.fate {
              RecommendedOnTime -> audited.occurrence_status == Some("awaiting")
              RecommendedLate(ending.DeadlinePassed)
              | RecommendedLate(ending.Abandoned(_)) ->
                audited.occurrence_status == Some("expired")
              _ -> False
            },
            key <> " (clock moved in the race): " <> string.inspect(audited),
          )
      })
      Ok(
        list.flatten([
          [
            case before {
              True -> "lapsed_first:"
              False -> "clock_in_race:"
            }
            <> fate_name(audited.fate),
          ],
          list.repeat("B2", ex_b2(answers, audited)),
        ]),
      )
    }),
  )
  use Nil <- result.try(ex_no_breaks("S21c", ex_tally("S21c", tags)))
  invariants(target, [desk])
}

/// One delivery of a job: attempt, run the model, settle, and again while
/// the answer is Open. A delivery is lost now and then between attempt and
/// settle, as a worker killed while its model runs. At number `goal` it
/// recommends; below it, or always when the expectation's tries give up
/// (`give_up`), it fails. Returns every settle's answer.
fn ex_deliver(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
  worker: Int,
  goal: Int,
  give_up: Bool,
  steps: Int,
  answers: List(Answer),
) -> Result(List(Answer), String) {
  use <- bool.guard(
    steps > 400,
    Error("w" <> int.to_string(worker) <> " never finished"),
  )
  case ex_attempt(target, desk, key) {
    Ok(decisions.Open(attempt)) -> {
      let number = decisions.attempt_number(attempt)
      process.sleep(int.random(3))
      case int.random(8) == 0 {
        True ->
          ex_deliver(
            target,
            desk,
            key,
            worker,
            goal,
            give_up,
            steps + 1,
            answers,
          )
        False -> {
          let move = case number >= goal, give_up {
            True, False -> recommends(key, "w" <> int.to_string(worker))
            _, True | False, _ ->
              Settles(decisions.Failed(ex_failure(worker, number)))
          }
          let answer = ex_move(target, desk, key, attempt, move)
          let answers = [answer, ..answers]
          case answer.1 {
            Ok(decisions.Open(_)) ->
              ex_deliver(
                target,
                desk,
                key,
                worker,
                goal,
                give_up,
                steps + 1,
                answers,
              )
            Ok(_) -> Ok(answers)
            Error(reason) -> Error(reason)
          }
        }
      }
    }
    Ok(_) -> Ok(answers)
    Error(said_) -> Error(said(said_))
  }
}

/// The quitter of S21d: takes an attempt, lets the others run on for a
/// moment (so its Attempt is often stale by then), and gives up with it.
fn ex_quit(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  key: String,
) -> Result(List(Answer), String) {
  case ex_attempt(target, desk, key) {
    Ok(decisions.Open(attempt)) -> {
      process.sleep(int.random(12))
      let number = decisions.attempt_number(attempt)
      let move = Settles(decisions.GaveUp(ex_failure(0, number)))
      Ok([ex_move(target, desk, key, attempt, move)])
    }
    Ok(_) -> Ok([])
    Error(said_) -> Error(said(said_))
  }
}

/// S21d: the same job delivered to eight workers at once, each looping
/// attempt -> settle until the key is no longer open. A third of the
/// trials are expected with the goal as their tries, and every worker only
/// fails, so the expectation gives up at its last try; a third have a quitter that gives up with
/// an Attempt it took early (often stale), racing the others' failures and
/// recommendation; a third recommend at the goal.
fn s21_duplicated_deliveries(
  target: Target(tx),
  load: Load,
) -> Result(Nil, String) {
  let desk =
    desk(
      target,
      point(unique(target, "s21-deliveries"), None),
      asking("finance"),
    )
  let workers = 8
  let goal = 6
  use goal_tries <- result.try(
    decisions.tries(goal) |> result.replace_error("S21d: the goal is no try"),
  )
  use tags <- result.try(
    list.try_map(numbers(1, load.a1_trials), fn(trial) {
      let key = unique(target, "job")
      let variant = trial % 3
      use _ <- result.try(
        ex_expect(
          target,
          desk,
          key,
          decisions.Within(duration.minutes(30)),
          case variant {
            0 -> goal_tries
            _ -> budget.plenty
          },
        ),
      )
      let finished =
        race(numbers(1, workers), fn(worker) {
          case variant, worker {
            1, 1 -> ex_quit(target, desk, key)
            _, _ ->
              ex_deliver(target, desk, key, worker, goal, variant == 0, 0, [])
          }
        })
      use answers <- result.try(result.all(finished))
      let answers = list.flatten(answers)
      use audited <- result.try(ex_audit(target, desk, key))
      use Nil <- result.try(list.try_each(answers, ex_agrees(key, audited, _)))
      use Nil <- result.try(case variant {
        0 ->
          expect(
            audited.failed == goal
              && case audited.fate {
              EndedFirst(ending.GaveUp(_)) -> True
              _ -> False
            },
            key <> " (tries run out at the goal): " <> string.inspect(audited),
          )
        1 ->
          expect(
            case audited.fate {
              RecommendedOnTime -> audited.failed == goal - 1
              EndedFirst(ending.GaveUp(_))
              | RecommendedLate(ending.GaveUp(_)) -> audited.failed <= goal
              _ -> False
            },
            key <> " (a quitter): " <> string.inspect(audited),
          )
        _ ->
          expect(
            audited.failed == goal - 1 && audited.fate == RecommendedOnTime,
            key <> " (recommend at the goal): " <> string.inspect(audited),
          )
      })
      let quitter_wrote = list.any(audited.marks, string.starts_with(_, "w0 "))
      Ok(
        list.flatten([
          [
            case variant {
              0 -> "tries_run_out:"
              1 -> "quitter:"
              _ -> "recommend_at_goal:"
            }
            <> fate_name(audited.fate),
          ],
          case variant, fate_cause(audited.fate), quitter_wrote {
            1, Some(ending.GaveUp(_)), False -> [
              "quitter:stale_gave_up_ended_the_key",
            ]
            1, Some(ending.GaveUp(_)), True -> [
              "quitter:fresh_gave_up_ended_the_key",
            ]
            _, _, _ -> []
          },
          list.repeat("B2", ex_b2(answers, audited)),
          list.repeat("B3", ex_b3(answers)),
        ]),
      )
    }),
  )
  use Nil <- result.try(ex_no_breaks("S21d", ex_tally("S21d", tags)))
  invariants(target, [desk])
}

/// Up to `count` subjects from `ready`, stopping at the first wait of ten
/// seconds that brings none.
fn gather(
  ready: process.Subject(process.Subject(Bool)),
  count: Int,
  gates: List(process.Subject(Bool)),
) -> List(process.Subject(Bool)) {
  case count {
    0 -> gates
    _ ->
      case process.receive(ready, 10_000) {
        Ok(gate) -> gather(ready, count - 1, [gate, ..gates])
        Error(Nil) -> gates
      }
  }
}

/// S21e: one job delivered to eight workers at once through the shipped
/// path, `decisions.work` with `isolated.try`, for three rounds whose models all fail,
/// then a round whose models all answer. Every model starts only once all
/// eight have taken their try, so each round's workers hold one number:
/// one failed attempt per round, then one recommendation.
fn s21_shipped_helper(target: Target(tx), load: Load) -> Result(Nil, String) {
  let desk =
    desk(target, point(unique(target, "s21-helper"), None), asking("finance"))
  let workers = 8
  let rounds = 3
  let trials = int.max(2, load.a1_trials / 8)
  use Nil <- result.try(
    list.try_each(numbers(1, trials), fn(_trial) {
      let key = unique(target, "helper")
      use _ <- result.try(ex_expect(
        target,
        desk,
        key,
        decisions.Within(duration.minutes(30)),
        budget.plenty,
      ))
      use Nil <- result.try(
        list.try_each(numbers(1, rounds + 1), fn(round) {
          // A gate: each model sends its own subject and waits on it; the
          // gate lets them all go once every worker's model has started,
          // and reports how many had. A gate that gave up waiting holds
          // every model back and fails the scenario below, outside the
          // models, so a broken barrier is never taken for a model failure.
          let handoff = process.new_subject()
          let started = process.new_subject()
          process.spawn(fn() {
            let ready = process.new_subject()
            process.send(handoff, ready)
            let gates = gather(ready, workers, [])
            let all = list.length(gates) == workers
            list.each(gates, process.send(_, all))
            process.send(started, list.length(gates))
          })
          let assert Ok(ready) = process.receive(handoff, 5000)
          let answers =
            race(numbers(1, workers), fn(worker) {
              let model =
                model.new(fn(_, _) {
                  let gate = process.new_subject()
                  process.send(ready, gate)
                  let released = process.receive(gate, 60_000) == Ok(True)
                  case released && round > rounds {
                    True ->
                      Ok(Recommendation(
                        output: "out-" <> int.to_string(worker),
                        by: Rules("rules", "1"),
                        explanation: RuleFired("stress"),
                        signals: [fact.set(score(), 0.5)],
                        reads: vocabulary.no_reads,
                      ))
                    False -> Error(ex_failure(worker, round))
                  }
                })
              decisions.work(
                desk,
                in: within_attempted(target, _),
                key: to_key(key),
                try: isolated.try(
                  source: "stress",
                  context: Manifest(
                    refs: [Ref("input", key, "1")],
                    renderer: "stress-1",
                  ),
                  sources: model.recorded(context: [], reads: []),
                  model:,
                ),
              )
            })
          use count <- result.try(
            process.receive(started, 5000)
            |> result.replace_error(
              key <> ": the model-start gate never reported",
            ),
          )
          use Nil <- result.try(expect(
            count == workers,
            key
              <> " round "
              <> int.to_string(round)
              <> ": only "
              <> int.to_string(count)
              <> " of "
              <> int.to_string(workers)
              <> " models started before the gate gave up",
          ))
          use answers <- result.try(
            list.try_map(answers, fn(answer) {
              answer |> result.map_error(decisions.describe)
            }),
          )
          use audited <- result.try(ex_audit(target, desk, key))
          case round > rounds {
            False ->
              expect(
                audited.failed == round
                  && audited.fate == StillOpen
                  && list.all(answers, fn(answer) {
                  // Every model started before any settled: each
                  // delivery took the round's try.
                  case answer {
                    decisions.Tried(standing: decisions.Open(_), ..) -> True
                    _ -> False
                  }
                }),
                key
                  <> " after failing round "
                  <> int.to_string(round)
                  <> ": "
                  <> string.inspect(audited),
              )
            True ->
              expect(
                audited.failed == rounds
                  && audited.fate == RecommendedOnTime
                  // One delivery wrote the recommendation; the others,
                  // holding the same try, found it.
                  && list.count(answers, fn(answer) {
                  case answer {
                    decisions.Made(..) -> True
                    _ -> False
                  }
                })
                  == 1
                  && list.all(answers, fn(answer) {
                  case answer {
                    decisions.Made(..) -> True
                    decisions.Tried(standing: decisions.Recommended(_), ..) ->
                      True
                    _ -> False
                  }
                }),
                key <> " after the answering round: " <> string.inspect(audited),
              )
          }
        }),
      )
      Ok(Nil)
    }),
  )
  invariants(target, [desk])
}

// -- The queue ---------------------------------------------------------------------

/// What a store promises of a decision set's queue beyond the port: its
/// order, and that an occurrence set aside stays out of it.
fn queue_order(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let set = unique(target, "queue")
  let name = unique(target, "queued")
  // Built again over the restarted store.
  let asks = fn(target) { desk(target, point(name, None), asking(set)) }
  let undated = unique(target, "undated")
  let far = unique(target, "far")
  let near = unique(target, "near")
  use now <- result.try(
    transaction(target, fn(tx) { target.adapter.port.now(tx) |> store_text }),
  )
  let tomorrow = timestamp.add(now, duration.hours(24))
  // 2300-01-01T00:00:00Z
  let in_2300 = timestamp.from_unix_seconds(10_413_792_000)
  // The latest due arrives first, so arrival order cannot pass for this.
  use Nil <- result.try(
    [#(undated, None), #(far, Some(in_2300)), #(near, Some(tomorrow))]
    |> list.try_each(fn(card) {
      let #(key, deadline) = card
      let proposal = proposal_by_rules(key, output: "80.00")
      let proposal = case deadline {
        Some(at) -> decisions.valid_until(proposal, at:)
        None -> proposal
      }
      within(target, decisions.recommend_once(
        asks(target),
        _,
        key: to_key(key),
        trigger: trigger_for(key),
        about: ana,
        proposal:,
      ))
      |> result.map_error(said)
      |> result.replace(Nil)
    }),
  )
  use Nil <- result.try(queued_as(
    target,
    set,
    [near, far, undated],
    "with every card waiting",
  ))
  use Nil <- result.try(
    transaction(target, fn(tx) {
      target.backlog.set_aside_occurrence(tx, undated, "set aside by a test")
      |> store_text
    }),
  )
  let left_out = fn(target: Target(tx), when) {
    use Nil <- result.try(queued_as(target, set, [near, far], when))
    use waiting <- result.try(
      transaction(target, fn(tx) {
        target.adapter.port.waiting(tx, name, ana) |> store_text
      }),
    )
    expect(
      list.sort(waiting, string.compare)
        == list.sort([near, far], string.compare),
      when <> ", waiting returned " <> string.inspect(waiting),
    )
  }
  use Nil <- result.try(left_out(target, "once one was set aside"))
  // Somebody who already had its link opens the card, which appends.
  let open = fn(target: Target(tx), validator) {
    use before <- result.try(load_entries(target, undated))
    use _ <- result.try(
      within(
        target,
        decisions.open(
          asks(target),
          _,
          occurrence: to_key(undated),
          by: Validator(validator, [set]),
          latest: fn(ref) { ref.revision },
        ),
      )
      |> result.map_error(said),
    )
    use after <- result.try(load_entries(target, undated))
    expect(
      list.length(after) > list.length(before),
      "opening the card appended nothing, so it shows nothing here",
    )
  }
  use Nil <- result.try(open(target, "bia"))
  use Nil <- result.try(left_out(target, "after a later append"))
  use again <- result.try(target.restart())
  let after_restart = {
    use Nil <- result.try(open(again, "felipe"))
    use Nil <- result.try(left_out(again, "after a restart and an append"))
    invariants(again, [asks(again)])
  }
  again.adapter.cleanup()
  after_restart
}

fn queued_as(
  target: Target(tx),
  set: String,
  wanted: List(String),
  when: String,
) -> Result(Nil, String) {
  use page <- result.try(target.queue(set, 10))
  use first <- result.try(target.queue(set, 2))
  let wanted = list.map(wanted, to_key)
  expect(
    page == wanted && first == list.take(wanted, 2),
    when
      <> ", the queue was "
      <> string.inspect(page)
      <> " and its first two "
      <> string.inspect(first)
      <> ", not "
      <> string.inspect(wanted),
  )
}

// -- Moving a job ------------------------------------------------------------------

/// Every way a job can move.
fn moves() -> List(backlog.Next) {
  [
    backlog.Remove,
    backlog.Failed,
    backlog.NotYet(after_failures: 1),
    backlog.FailedForGood(reason: "spent"),
    backlog.SetAside(reason: "hopeless"),
  ]
}

fn moved(
  target: Target(tx),
  received: backlog.Received(backlog.Job),
  next: backlog.Next,
) -> Result(Bool, String) {
  use tx <- transaction(target)
  target.backlog.move(tx, received, next) |> store_text
}

/// Replace a record's wake-ups as a verb does: `load` takes the
/// occurrence's lock, and then `schedule` writes.
fn reschedule(
  target: Target(tx),
  tx: tx,
  point: String,
  id: String,
  at: List(timestamp.Timestamp),
) -> Result(Nil, String) {
  let port = target.adapter.port
  use _ <- result.try(port.load(tx, to_key(id)) |> store_text)
  port.schedule(tx, point, to_key(id), at) |> store_text
}

/// Two transactions that meet. The first runs `hold`, and goes on with
/// `then` and commits only once the second, which runs `against`, waits for
/// a lock of its own accord. The meeting is an error when the second never
/// waited, so a scenario that uses it cannot pass without the overlap.
fn meet(
  target: Target(tx),
  hold hold: fn(tx) -> Result(a, String),
  then then: fn(tx) -> Result(Nil, String),
  against against: fn(tx) -> Result(b, String),
) -> Result(#(Result(a, String), Result(b, String)), String) {
  let held = process.new_subject()
  let first = process.new_subject()
  let second = process.new_subject()
  process.spawn_unlinked(fn() {
    let go = process.new_subject()
    process.send(
      first,
      transaction(target, fn(tx) {
        use value <- result.try(hold(tx))
        process.send(held, go)
        let _ = process.receive(go, 10_000)
        then(tx) |> result.replace(value)
      }),
    )
  })
  use go <- result.try(
    process.receive(held, 5000)
    |> result.replace_error("the first transaction did not hold"),
  )
  process.spawn_unlinked(fn() {
    process.send(second, transaction(target, against))
  })
  let met = wait_until(target.blocked, within: 3000, every: 1)
  process.send(go, Nil)
  let ended = process.receive(first, 20_000)
  let against = process.receive(second, 20_000)
  case met, ended, against {
    True, Ok(ended), Ok(against) -> Ok(#(ended, against))
    False, _, _ -> Error("the second transaction never waited for the first")
    _, _, _ -> Error("a transaction did not end")
  }
}

/// The jobs about `id` that a worker would receive once every backoff has
/// passed.
fn received(
  target: Target(tx),
  id: String,
) -> Result(List(backlog.Received(backlog.Job)), String) {
  target.advance(duration.minutes(3))
  received_now(target, id)
}

fn received_now(
  target: Target(tx),
  id: String,
) -> Result(List(backlog.Received(backlog.Job)), String) {
  let jobs = target.backlog
  use wakes <- result.try(jobs.due(jobs.now(), 10_000) |> store_text)
  use notices <- result.try(jobs.undelivered(10_000) |> store_text)
  use triggers <- result.map(claim_all(target, []))
  list.each(triggers, fn(found) { jobs.release(found.job) })
  list.flatten([
    list.map(wakes, backlog.as_job(_, backlog.WakeJob)),
    list.map(notices, backlog.as_job(_, backlog.NoticeJob)),
    list.map(triggers, backlog.as_job(_, backlog.TriggerJob)),
  ])
  |> list.filter(fn(found) { backlog.about(found.job).1 == id })
}

fn claim_all(
  target: Target(tx),
  so_far: List(backlog.Received(Submitted)),
) -> Result(List(backlog.Received(Submitted)), String) {
  use claimed <- result.try(target.backlog.claim_trigger() |> store_text)
  case claimed {
    Some(found) -> claim_all(target, [found, ..so_far])
    None -> Ok(so_far)
  }
}

fn due_wake(
  target: Target(tx),
  wake: store.Wake,
) -> Result(backlog.Received(backlog.Job), String) {
  use found <- result.try(wake_at(target, wake, now_ms(target)))
  option.to_result(found, "the wake-up is not due")
}

fn now_ms(target: Target(tx)) -> Int {
  wire.milliseconds(target.backlog.now())
}

/// The wake-up as a worker would receive it at `at`, when it is due then.
fn wake_at(
  target: Target(tx),
  wake: store.Wake,
  at: Int,
) -> Result(Option(backlog.Received(backlog.Job)), String) {
  target.backlog.due(wire.from_milliseconds(at), 10_000)
  |> store_text
  |> result.map(fn(found) {
    list.find(found, fn(found) { found.job == wake })
    |> result.map(backlog.as_job(_, backlog.WakeJob))
    |> option.from_result
  })
}

/// The first millisecond at which a worker would receive the wake-up, which
/// is due within a day.
fn due_from(target: Target(tx), wake: store.Wake) -> Result(Int, String) {
  let from = wire.milliseconds(wake.at) - 1
  first_due(target, wake, after: from, by: now_ms(target) + 86_400_000)
}

fn first_due(
  target: Target(tx),
  wake: store.Wake,
  after low: Int,
  by high: Int,
) -> Result(Int, String) {
  case high - low <= 1 {
    True -> Ok(high)
    False -> {
      let middle = low + { high - low } / 2
      use found <- result.try(wake_at(target, wake, middle))
      case found {
        Some(_) -> first_due(target, wake, after: low, by: middle)
        None -> first_due(target, wake, after: middle, by: high)
      }
    }
  }
}

/// Where a job is: in its queue with the attempts failed so far, and set
/// aside with the reason and the attempts.
type Standing {
  Standing(queued: List(Int), aside: List(#(String, Int)))
}

fn standing(
  target: Target(tx),
  found: List(backlog.Received(backlog.Job)),
  job: backlog.Job,
) -> Result(Standing, String) {
  use aside <- result.map(target.backlog.aside() |> store_text)
  Standing(
    queued: list.filter(found, fn(found) { found.job == job })
      |> list.map(fn(found) { found.attempts }),
    aside: list.filter(aside, fn(kept) { kept.job == job })
      |> list.map(fn(kept) { #(kept.reason, kept.attempts) }),
  )
}

/// Where a move leaves a job that had not failed.
fn after(next: backlog.Next) -> Standing {
  case next {
    backlog.Remove -> Standing([], [])
    backlog.Failed -> Standing([1], [])
    backlog.NotYet(..) -> Standing([0], [])
    backlog.FailedForGood(reason:) -> Standing([], [#(reason, 1)])
    backlog.SetAside(reason:) -> Standing([], [#(reason, 0)])
  }
}

/// Two workers receive one job, and each moves it: every pair of moves, for
/// a wake-up, a notice and a trigger, one after the other and while the
/// first has not committed. One move counts, and the job is where that one
/// put it.
fn moved_once(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let pairs = {
    use first <- list.flat_map(moves())
    list.map(moves(), fn(second) { #(first, second) })
  }
  use #(first, second) <- list.try_each(pairs)
  use Nil <- result.try(
    each_job(target, "late", fn(received_job, look) {
      use found <- result.try(moved(target, received_job, first))
      use Nil <- result.try(expect(found, "the first move found it gone"))
      use before <- result.try(look())
      use again <- result.try(moved(target, received_job, second))
      use now <- result.try(look())
      expect(
        !again && now == before && now.1 == after(first),
        "the late move answered "
          <> string.inspect(again)
          <> " and left "
          <> string.inspect(#(before, now)),
      )
    })
    |> result.map_error(fn(saw) {
      string.inspect(#(first, second)) <> ", late: " <> saw
    }),
  )
  each_job(target, "meet", fn(received_job, look) {
    let move = fn(next) {
      fn(tx) { target.backlog.move(tx, received_job, next) |> store_text }
    }
    use answers <- result.try(meet(
      target,
      hold: move(first),
      then: fn(_) { Ok(Nil) },
      against: move(second),
    ))
    use now <- result.try(look())
    expect(
      answers == #(Ok(True), Ok(False)) && now.1 == after(first),
      "the moves answered "
        <> string.inspect(answers)
        <> " and left "
        <> string.inspect(now),
    )
  })
  |> result.map_error(fn(saw) {
    string.inspect(#(first, second)) <> ", at once: " <> saw
  })
}

/// Run `check` on a new wake-up, a new notice and a new trigger, each as a
/// worker received it, with a function that looks where it is.
fn each_job(
  target: Target(tx),
  prefix: String,
  check: fn(
    backlog.Received(backlog.Job),
    fn() -> Result(#(List(backlog.Received(backlog.Job)), Standing), String),
  ) -> Result(Nil, String),
) -> Result(Nil, String) {
  let jobs = target.backlog
  let port = target.adapter.port
  let id = unique(target, prefix)
  use Nil <- result.try(
    transaction(target, fn(tx) {
      use Nil <- result.try(
        reschedule(target, tx, id, id, [seconds_from_now(target, -1)]),
      )
      use Nil <- result.try(port.settled(tx, id, to_key(id)) |> store_text)
      jobs.submit(tx, to_key(id), "payload") |> store_text
    }),
  )
  use found <- result.try(received(target, id))
  use Nil <- result.try(expect(
    list.length(found) == 3,
    "a worker received " <> string.inspect(found),
  ))
  use one <- list.try_each(found)
  check(one, fn() {
    use found <- result.try(received(target, id))
    let found = list.filter(found, fn(found) { found.job == one.job })
    use standing <- result.map(standing(target, found, one.job))
    #(found, standing)
  })
  |> result.map_error(fn(saw) { string.inspect(one.job) <> ": " <> saw })
}

/// What a worker hands to `move` names the job. The rest of the job is the
/// store's: a wrong key, payload or point reaches neither the queue nor what is
/// set aside.
fn moves_the_stored_job(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  use received_job, look <- each_job(target, "stored")
  let wrong = fn(received: backlog.Received(backlog.Job)) {
    let job = case received.job {
      backlog.WakeJob(_) as job -> job
      backlog.NoticeJob(pending) ->
        backlog.NoticeJob(
          backlog.Pending(..pending, notice: store.Notice("wrong", "wrong")),
        )
      backlog.TriggerJob(submitted) ->
        backlog.TriggerJob(
          backlog.Submitted(..submitted, key: to_key("wrong"), payload: "wrong"),
        )
    }
    backlog.Received(..received, job:)
  }
  use _ <- result.try(moved(target, wrong(received_job), backlog.Failed))
  use #(found, now) <- result.try(look())
  use Nil <- result.try(expect(
    now == after(backlog.Failed),
    "after a failure it was " <> string.inspect(now),
  ))
  use failed <- result.try(
    list.first(found) |> result.replace_error("the job left its queue"),
  )
  let set_aside = backlog.SetAside(reason: "spent")
  use _ <- result.try(moved(target, wrong(failed), set_aside))
  use #(_, now) <- result.try(look())
  expect(
    now == Standing([], [#("spent", 1)]),
    "set aside it was " <> string.inspect(now),
  )
}

fn seconds_from_now(target: Target(tx), seconds: Int) -> timestamp.Timestamp {
  timestamp.add(target.backlog.now(), duration.seconds(seconds))
  |> wire.milliseconds
  |> wire.from_milliseconds
}

/// The backoff doubles after each failure, at most 64 times, and `NotYet`
/// waits as long as that many failures do.
fn backoff_doubles(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let id = unique(target, "backoff")
  let wake =
    store.Wake(point: id, occurrence: id, at: seconds_from_now(target, -1))
  use Nil <- result.try(
    transaction(target, reschedule(target, _, id, id, [wake.at])),
  )
  // How long a move makes it wait: between two bounds, since the store reads
  // its clock while it moves it.
  let wait = fn(next) {
    use found <- result.try(wake_at(target, wake, now_ms(target) + 86_400_000))
    use found <- result.try(option.to_result(found, "it left its queue"))
    let before = now_ms(target)
    use moved <- result.try(moved(target, found, next))
    let after = now_ms(target)
    use Nil <- result.try(expect(moved, "the move found it gone"))
    use due <- result.map(due_from(target, wake))
    #(due - after, due - before)
  }
  use first <- result.try(wait(backlog.Failed))
  use Nil <- result.try(expect(first.1 > 0, "a failure is due again at once"))
  let is_doubled = fn(name, failures, found: #(Int, Int)) {
    let times = int.bitwise_shift_left(1, int.min(failures - 1, 6))
    expect(
      times * first.0 <= found.1 && found.0 <= times * first.1,
      name
        <> " waits "
        <> string.inspect(found)
        <> " ms after "
        <> int.to_string(failures)
        <> " failures, and "
        <> string.inspect(first)
        <> " after one",
    )
  }
  use Nil <- result.try(
    list.try_each(numbers(2, 9), fn(failures) {
      use found <- result.try(wait(backlog.Failed))
      is_doubled("Failed", failures, found)
    }),
  )
  use failures <- list.try_each(numbers(1, 9))
  use found <- result.try(wait(backlog.NotYet(after_failures: failures)))
  is_doubled("NotYet", failures, found)
}

/// An act on the record schedules its wake-ups again, also the ones that
/// stay. Each stays the job it was, with its failures and its backoff, so one
/// that keeps failing still reaches its last attempt, and a worker that
/// received it still holds it.
fn scheduled_again_is_the_same(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let id = unique(target, "again")
  let first = seconds_from_now(target, -1)
  let later = seconds_from_now(target, 86_400)
  let wake = store.Wake(point: id, occurrence: id, at: first)
  use Nil <- result.try(
    transaction(target, reschedule(target, _, id, id, [first])),
  )
  use new <- result.try(due_wake(target, wake))
  use counted <- result.try(moved(target, new, backlog.Failed))
  use Nil <- result.try(expect(counted, "the failure was not counted"))
  // It is scheduled again while its backoff runs.
  use due <- result.try(due_from(target, wake))
  use failed <- result.try(wake_at(target, wake, due))
  let attempts = option.map(failed, fn(found) { found.attempts })
  use Nil <- result.try(expect(
    attempts == Some(1),
    "one failure was counted as " <> string.inspect(attempts),
  ))
  let writes = [
    #("schedule", reschedule(target, _, id, id, [first, later])),
    #("add_wake", fn(tx) { target.backlog.add_wake(tx, wake) |> store_text }),
  ]
  use Nil <- result.try({
    use #(name, write) <- list.try_each(writes)
    use Nil <- result.try(transaction(target, write))
    use due_now <- result.try(due_from(target, wake))
    use now <- result.try(wake_at(target, wake, due_now))
    expect(
      now == failed && due_now == due,
      name
        <> " left "
        <> string.inspect(#(now, due_now))
        <> " of "
        <> string.inspect(#(failed, due)),
    )
  })
  use failed <- result.try(option.to_result(failed, "it is not there"))
  use counted <- result.try(moved(target, failed, backlog.Failed))
  expect(counted, "a worker that received it lost it")
}

/// Workers receive a wake-up that failed before. One delivers it, or the
/// record cancels it while its backoff runs, and then the record schedules
/// the same instant again. That is new work: it has no failures and no
/// backoff, and no late worker can move it.
fn scheduled_after_its_end_is_another(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let adds = [
    fn(tx, id, wake: store.Wake) { reschedule(target, tx, id, id, [wake.at]) },
    fn(tx, _, wake) { target.backlog.add_wake(tx, wake) |> store_text },
  ]
  let ends = [
    #("delivered", fn(_, late) {
      use delivered <- result.try(moved(target, late, backlog.Remove))
      expect(delivered, "the delivery found it gone")
    }),
    #("cancelled", fn(id, late) {
      use counted <- result.try(moved(target, late, backlog.Failed))
      use Nil <- result.try(expect(counted, "the failure found it gone"))
      transaction(target, reschedule(target, _, id, id, []))
    }),
  ]
  use add <- list.try_each(adds)
  use #(ended, end) <- list.try_each(ends)
  let id = unique(target, "another")
  let wake =
    store.Wake(point: id, occurrence: id, at: seconds_from_now(target, -1))
  let add = fn() { transaction(target, add(_, id, wake)) }
  use Nil <- result.try(add())
  use new <- result.try(due_wake(target, wake))
  use _ <- result.try(moved(target, new, backlog.Failed))
  target.advance(duration.minutes(3))
  use late <- result.try(due_wake(target, wake))
  use Nil <- result.try(end(id, late))
  use Nil <- result.try(add())
  use another <- result.try(due_wake(target, wake))
  use Nil <- result.try(expect(
    another.attempts == 0,
    ended <> ", it began with " <> string.inspect(another),
  ))
  use stale <- list.try_each([new, late])
  use next <- list.try_each(moves())
  use found <- result.try(moved(target, stale, next))
  use now <- result.try(due_wake(target, wake))
  expect(
    !found && now == another,
    ended
      <> ", "
      <> string.inspect(next)
      <> " of a late worker left "
      <> string.inspect(now),
  )
}

/// A store that takes a version from a clock repeats it within a
/// millisecond, and one that counts in memory repeats it after a restart. So
/// many wake-ups are written at once, removed and added again in one
/// transaction, and once more after a restart.
fn versions_never_repeat(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let id = unique(target, "version")
  let at = list.map(numbers(1, 50), fn(n) { seconds_from_now(target, -n) })
  let again = fn(target: Target(tx), found) {
    use Nil <- result.try(
      transaction(target, fn(tx) {
        use Nil <- result.try(
          list.try_each(found, fn(job) {
            target.backlog.move(tx, job, backlog.Remove) |> store_text
          }),
        )
        reschedule(target, tx, id, id, at)
      }),
    )
    received_now(target, id)
  }
  use first <- result.try(again(target, []))
  use second <- result.try(again(target, first))
  use target <- result.try(target.restart())
  let third = again(target, second)
  target.adapter.cleanup()
  use third <- result.try(third)
  let versions =
    list.flatten([first, second, third])
    |> list.map(fn(found) { found.version })
  use Nil <- result.try(expect(
    list.length(versions) == 150,
    "wake-ups were lost: " <> string.inspect(versions),
  ))
  expect(
    list.unique(versions) == versions,
    "a version was given twice: " <> string.inspect(versions),
  )
}

/// A held record whose hold has ended, so that its wake-up is due.
fn held_and_due(
  target: Target(tx),
  prefix: String,
) -> Result(#(String, String, backlog.Received(backlog.Job)), String) {
  let name = unique(target, prefix)
  let desk = desk(target, point(name, Some(duration.minutes(2))), proceeding())
  let id = unique(target, prefix)
  use Nil <- result.try(recommend_one(target, desk, id))
  use found <- result.try(received(target, id))
  case found {
    [backlog.Received(job: backlog.WakeJob(_), ..) as job] ->
      Ok(#(name, id, job))
    _ -> Error("a held record's jobs were " <> string.inspect(found))
  }
}

fn recommend_one(
  target: Target(tx),
  desk: Desk(String, Ordinary, tx),
  id: String,
) -> Result(Nil, String) {
  within(target, recommend(
    desk,
    _,
    id,
    about: ana,
    output: "a",
    by: Person("bia"),
    score: 1.0,
  ))
  |> result.map_error(said)
  |> result.replace(Nil)
}

/// A worker moves a wake-up while a write to its occurrence has not
/// committed, and the other way round. Both commit, and the wake-up ends
/// where that order of the two puts it.
fn moves_meet_writes(target: Target(tx), _load: Load) -> Result(Nil, String) {
  let jobs = target.backlog
  let writes = [
    #(Cancel, fn(tx, point, id, _) { reschedule(target, tx, point, id, []) }),
    #(Again, fn(tx, point, id, wake: store.Wake) {
      reschedule(target, tx, point, id, [wake.at])
    }),
    #(Again, fn(tx, _, _, wake) { jobs.add_wake(tx, wake) |> store_text }),
    #(SetAside, fn(tx, _, id, _) {
      jobs.set_aside_occurrence(tx, id, "unreadable") |> store_text
    }),
  ]
  use #(kind, write) <- list.try_each(writes)
  use next <- list.try_each(moves())
  use write_first <- list.try_each([True, False])
  use #(point, id, job) <- result.try(held_and_due(target, "met"))
  let assert backlog.WakeJob(wake:) = job.job
  let write = fn(tx) { write(tx, point, id, wake) }
  let move = fn(tx) { jobs.move(tx, job, next) |> store_text }
  let nothing_more = fn(_) { Ok(Nil) }
  use #(written, moved) <- result.try(case write_first {
    True -> meet(target, hold: write, then: nothing_more, against: move)
    False ->
      meet(target, hold: move, then: nothing_more, against: write)
      |> result.map(pair.swap)
  })
  use found <- result.try(received(target, id))
  use now <- result.try(standing(target, found, job.job))
  let left = after(next)
  let expected = case kind, write_first {
    Cancel, True -> #(False, Standing([], []))
    Cancel, False -> #(True, Standing([], left.aside))
    SetAside, True -> #(False, Standing([], [#("unreadable", 0)]))
    SetAside, False -> #(
      True,
      Standing(
        [],
        list.append(
          left.aside,
          list.map(left.queued, fn(attempts) { #("unreadable", attempts) }),
        ),
      ),
    )
    // It stays the same job, so the move finds it.
    Again, True -> #(True, left)
    // One that left its queue is scheduled as new work.
    Again, False -> #(
      True,
      Standing(list.append(left.queued, [0]) |> list.take(1), left.aside),
    )
  }
  expect(
    written == Ok(Nil) && #(moved, now) == #(Ok(expected.0), expected.1),
    string.inspect(#(kind, next))
      <> case write_first {
      True -> ", the write first: "
      False -> ", the move first: "
    }
      <> string.inspect(#(written, moved, now)),
  )
}

/// What a write does to the wake-ups of its occurrence.
type Written {
  Cancel
  Again
  SetAside
}

/// A verb holds an occurrence while a worker sets aside its wake-up and then
/// the occurrence, as the runtime does with a record it cannot read. The
/// verb then cancels the wake-up. Locks taken in the other order would
/// deadlock here. The worker finds the wake-up gone, and leaves the
/// occurrence alone.
fn setting_aside_does_not_deadlock(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let port = target.adapter.port
  let set_aside = backlog.SetAside(reason: "unreadable")
  use #(point, id, job) <- result.try(held_and_due(target, "deadlock"))
  use answers <- result.try(
    meet(
      target,
      hold: fn(tx) {
        port.load(tx, to_key(id)) |> store_text |> result.replace(Nil)
      },
      then: fn(tx) { port.schedule(tx, point, to_key(id), []) |> store_text },
      against: fn(tx) {
        use found <- result.try(
          target.backlog.move(tx, job, set_aside) |> store_text,
        )
        case found {
          True ->
            target.backlog.set_aside_occurrence(tx, id, "unreadable")
            |> store_text
            |> result.replace(True)
          False -> Ok(False)
        }
      },
    ),
  )
  use Nil <- result.try(expect(
    answers == #(Ok(Nil), Ok(False)),
    "the verb and the worker ended " <> string.inspect(answers),
  ))
  use found <- result.try(received(target, id))
  use now <- result.try(standing(target, found, job.job))
  use waiting <- result.try(still_waits(target, point, id))
  expect(
    now == Standing([], []) && waiting,
    "it was left " <> string.inspect(#(now, waiting)),
  )
}

/// A wake-up can be there without a record. `set_aside_occurrence` sets it
/// aside all the same.
fn set_aside_without_a_record(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let id = unique(target, "bare")
  let wake =
    store.Wake(point: id, occurrence: id, at: seconds_from_now(target, -1))
  use Nil <- result.try(
    transaction(target, reschedule(target, _, id, id, [wake.at])),
  )
  use Nil <- result.try(
    transaction(target, fn(tx) {
      target.backlog.set_aside_occurrence(tx, id, "no record") |> store_text
    }),
  )
  use found <- result.try(received(target, id))
  use now <- result.try(standing(target, found, backlog.WakeJob(wake)))
  expect(
    now == Standing([], [#("no record", 0)]),
    "it was left " <> string.inspect(now),
  )
}

/// Whether the store still counts the occurrence as waiting: it does not
/// once the occurrence was set aside.
fn still_waits(
  target: Target(tx),
  point: String,
  id: String,
) -> Result(Bool, String) {
  use tx <- transaction(target)
  target.adapter.port.waiting(tx, point, ana)
  |> store_text
  |> result.map(list.contains(_, id))
}

// -- A runtime whose job is gone ----------------------------------------------------

/// When another delivery takes the job from the runtime.
type Taken {
  /// As soon as the runtime received it.
  OnReceipt
  /// After the runtime's own delivery failed and rolled back, before the
  /// runtime says where the job goes.
  AfterFailure
}

/// Which child of the runtime looked and found nothing.
type Look {
  NoWake
  NoTrigger
}

/// Another delivery takes a job from the runtime, before the runtime moves
/// it. Whatever the runtime's own handler answered, nothing more happens:
/// nothing is reported, counted, set aside, or abandoned, also when the
/// runtime allows no failed attempt.
fn a_job_gone_is_left_alone(
  target: Target(tx),
  _load: Load,
) -> Result(Nil, String) {
  let refused = fn(refusal) { Error(decisions.DeskRefused(refusal)) }
  use Nil <- result.try(gone_wake(target, OnReceipt))
  use Nil <- result.try(gone_wake(target, AfterFailure))
  [
    Ok(runtime.Done),
    Ok(runtime.Again(failures: 1, reason: "it fails")),
    // Counted, set aside at once, and dropped.
    Error(decisions.ApplicationFailed("it fails")),
    refused(decisions.Unreadable("not a record")),
    refused(decisions.UnknownOccurrence),
  ]
  |> list.try_each(gone_trigger(target, _))
}

/// A wake-up; after a failure, that of a record which no longer decodes, for
/// which the runtime would set the occurrence aside too.
fn gone_wake(target: Target(tx), taken: Taken) -> Result(Nil, String) {
  use #(name, id, _) <- result.try(held_and_due(target, "gone"))
  let desk = desk(target, point(name, Some(duration.minutes(2))), proceeding())
  use Nil <- result.try(case taken {
    OnReceipt -> Ok(Nil)
    AfterFailure -> target.poison(to_key(id))
  })
  use Nil <- result.try(without_its_job(
    target,
    id,
    NoWake,
    taken,
    [runtime.point(desk, settled: runtime.nothing_follows)],
    nothing,
  ))
  use waiting <- result.try(still_waits(target, name, id))
  use released <- result.try(effects(target, desk))
  expect(
    waiting && released == [],
    "a wake-up taken "
      <> string.inspect(taken)
      <> " left "
      <> string.inspect(#(waiting, released)),
  )
}

fn gone_trigger(
  target: Target(tx),
  answer: Result(runtime.Delivered, decisions.HandlerFailure),
) -> Result(Nil, String) {
  let desk = desk(target, point(unique(target, "gone"), None), proceeding())
  let id = unique(target, "gone")
  use Nil <- result.try(submit_all(target, desk, [#(id, "")], about: ana))
  use Nil <- result.try(
    without_its_job(
      target,
      id,
      NoTrigger,
      OnReceipt,
      [runtime.point(desk, settled: runtime.nothing_follows)],
      fn(_) { answer },
    ),
  )
  // Nothing abandoned its key.
  use standing <- result.try(
    transaction(target, fn(tx) {
      decisions.read_record(desk, tx, key: to_key(id))
      |> result.map_error(decisions.describe)
    }),
  )
  case standing {
    decisions.NotBegun(occurrence.Pending(ended: None, ..)) -> Ok(Nil)
    _ ->
      Error(
        string.inspect(answer) <> " left the key " <> string.inspect(standing),
      )
  }
}

/// Run a runtime whose one job, about `id`, another delivery takes first,
/// until the child that received it has looked again. It must have reported
/// nothing and left nothing.
fn without_its_job(
  target: Target(tx),
  id: String,
  kind: Look,
  taken: Taken,
  points: List(runtime.Wired(tx)),
  work: fn(Submitted) -> Result(runtime.Delivered, decisions.HandlerFailure),
) -> Result(Nil, String) {
  let jobs = target.backlog
  let looks = process.new_subject()
  let takes = process.new_subject()
  // The other delivery: it is done with the job.
  let take = fn(job) { process.send(takes, moved(target, job, backlog.Remove)) }
  let on_receipt = fn(look, found: List(backlog.Received(backlog.Job))) {
    case found {
      [] -> process.send(looks, look)
      _ -> Nil
    }
    case taken {
      OnReceipt -> list.each(found, take)
      AfterFailure -> Nil
    }
  }
  let backlog =
    backlog.Backlog(
      ..jobs,
      due: fn(at, limit) {
        use found <- result.map(jobs.due(at, limit))
        on_receipt(NoWake, list.map(found, backlog.as_job(_, backlog.WakeJob)))
        found
      },
      claim_trigger: fn() {
        use found <- result.map(jobs.claim_trigger())
        on_receipt(
          NoTrigger,
          list.map(option.values([found]), backlog.as_job(_, backlog.TriggerJob)),
        )
        found
      },
      transaction: fn(body) {
        let ended = jobs.transaction(body)
        case ended, taken {
          Error(_), AfterFailure -> {
            let assert Ok(left) = received_now(target, id)
            list.each(left, take)
          }
          _, _ -> Nil
        }
        ended
      },
    )
  let #(reports, stop_watching) = watch_reports(id)
  let started =
    runtime.Config(
      ..runtime.config(backlog, points:, work:),
      workers: 1,
      attempts: 0,
    )
    |> quick
    |> start_runtime
  use tree <- result.try(started)
  let took = process.receive(takes, 5000)
  // The child looks again only once it is done with the job.
  flush(looks)
  let looked = looked_again(looks, kind)
  stop_runtime(tree)
  stop_watching()
  let reported = process.receive(reports, 0)
  use left <- result.try(received(target, id))
  use aside <- result.try(jobs.aside() |> store_text)
  let aside = list.filter(aside, fn(kept) { backlog.about(kept.job).1 == id })
  expect(
    took == Ok(Ok(True))
      && looked
      && reported == Error(Nil)
      && left == []
      && aside == [],
    "a job taken "
      <> string.inspect(taken)
      <> " came to "
      <> string.inspect(#(took, looked, reported, left, aside)),
  )
}

fn flush(looks: process.Subject(Look)) -> Nil {
  case process.receive(looks, 0) {
    Ok(_) -> flush(looks)
    Error(Nil) -> Nil
  }
}

fn looked_again(looks: process.Subject(Look), kind: Look) -> Bool {
  case process.receive(looks, 5000) {
    Ok(look) if look == kind -> True
    Ok(_) -> looked_again(looks, kind)
    Error(Nil) -> False
  }
}

/// The names of the reports a runtime makes about `id`, and what ends the
/// watch.
fn watch_reports(id: String) -> #(process.Subject(String), fn() -> Nil) {
  let reports = process.new_subject()
  let say = fn(name, occurrence) {
    case occurrence == id {
      True -> process.send(reports, name)
      False -> Nil
    }
  }
  let about_job = fn(event, name) {
    sinal.observe(event, fn(_, about: telemetry.JobMetadata) {
      say(name, about.occurrence)
    })
  }
  let delivered = fn(event, name) {
    sinal.observe(event, fn(_, about: telemetry.About) {
      say(name, about.occurrence)
    })
  }
  let attachments = [
    about_job(telemetry.job_failed(), "failed"),
    about_job(telemetry.job_dropped(), "dropped"),
    about_job(telemetry.job_set_aside(), "set aside"),
    delivered(telemetry.settlement_delivered(), "settlement delivered"),
    delivered(telemetry.trigger_worked(), "trigger worked"),
    sinal.observe(telemetry.wake_delivered(), fn(_, about) {
      say("wake-up delivered", about.occurrence)
    }),
  ]
  #(reports, fn() {
    list.each(attachments, fn(attachment) {
      let _ = sinal.detach(attachment)
      Nil
    })
  })
}
