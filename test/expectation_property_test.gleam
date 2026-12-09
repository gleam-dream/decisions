//// S19 and S20: random interleavings of the expectation verbs
//// over several keys and subjects, checked op by op against a reference
//// model, and a liveness check (S19) from states reached along the way.
////
//// The model's `settle` is the rule table of ADR 0094: open /
//// recommend_by passed unwritten / ended (deadline, withdrawn, gave up) /
//// superseded / recommended x Recommend / Failed / GaveUp x older / fresh /
//// newer try. A newer try comes from `CrashedAfterFailure`: a transaction
//// that wrote a fresh failure, took the next attempt and rolled back. The
//// coverage test requires every one of the 63 cells to be reached. A key's
//// first expectation picks its tries, often few, and a fresh failure of the
//// last try ends the key given up (ADR 0100); the coverage test requires
//// that row too.
////
//// A seeded generator (a 64-bit LCG, no dependency) makes every run
//// repeatable: a failure panics with its seed, the op index and the ops so
//// far. To replay one seed, call `run(seed)` from a test.

import decisions.{
  type Attempt, type Refusal, type Standing, Ended, Failed, Gated, GaveUp, Open,
  Recommend, Recommended,
}
import decisions/ending.{type ExpiryCause, DeadlinePassed, Superseded}
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/testing
import decisions/vocabulary.{
  type Subject, type Trigger, Agent, Manifest, Recommendation, RuleFired,
  Subject, Trigger,
}
import decisions/wire
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import support/policies
import support/proposing
import support/world.{type World}

// -- The generator -----------------------------------------------------------------

type Rng {
  Rng(state: Int)
}

const mask = 18_446_744_073_709_551_615

fn next(rng: Rng) -> #(Int, Rng) {
  let state =
    int.bitwise_and(
      rng.state * 6_364_136_223_846_793_005 + 1_442_695_040_888_963_407,
      mask,
    )
  #(int.bitwise_shift_right(state, 33), Rng(state))
}

/// A number in [low, high].
fn between(rng: Rng, low: Int, high: Int) -> #(Int, Rng) {
  let #(n, rng) = next(rng)
  #(low + n % { high - low + 1 }, rng)
}

fn pick(rng: Rng, from: List(a)) -> #(a, Rng) {
  let #(i, rng) = between(rng, 0, list.length(from) - 1)
  let assert Ok(chosen) = list.drop(from, i) |> list.first
  #(chosen, rng)
}

// -- The world under test --------------------------------------------------------------

const ana = Subject("party", "ana")

const bob = Subject("party", "bob")

const event = "newer_message"

fn point() {
  decisions.point("prop.reply", wire.text())
  |> decisions.superseded_by(event)
}

fn desk() {
  decisions.desk(
    point(),
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("support"))) },
    over: memory.port(),
  )
}

fn own_trigger(key: String) -> Trigger {
  Trigger("message", key)
}

fn proposal(key: String) {
  decisions.proposal(
    context: Manifest([], "r"),
    recommending: Recommendation(
      "out:" <> key,
      Agent("reply", "1"),
      RuleFired("r"),
      [],
      vocabulary.no_reads,
    ),
  )
}

fn minutes(n: Int) -> Timestamp {
  timestamp.add(world.t0(), duration.minutes(n))
}

// -- Ops ---------------------------------------------------------------------------------

type Deadline {
  WithinMinutes(Int)
  AtMinute(Int)
}

type Kind {
  Fail
  Rec
  GiveUp
}

type Op {
  Expect(
    key: String,
    subject: Subject,
    trigger: Trigger,
    by: Deadline,
    decided: Option(Int),
    tries: Int,
  )
  /// An expect in a transaction that rolls back; its attempt is kept.
  ExpectRolledBack(key: String, subject: Subject, trigger: Trigger)
  TryNext(key: String)
  /// attempt + settle(Failed) in a transaction that rolls back (a crash);
  /// the attempt is kept.
  CrashedTry(key: String)
  /// attempt + settle(Failed) + the next attempt, in a transaction that
  /// rolls back: the next attempt is kept, a number one past the record's
  /// next (stale-newer).
  CrashedAfterFailure(key: String)
  Settle(held: Int, kind: Kind)
  Withdraw(key: String)
  WakeNow(key: String)
  DeliverDue
  Happened(subject: Subject)
  Clock(minutes: Int)
  Again
}

fn gen_op(rng: Rng, keys: List(String), held: Int) -> #(Op, Rng) {
  let #(key, rng) = pick(rng, keys)
  let #(subject, rng) = pick(rng, [ana, ana, ana, bob])
  let #(roll, rng) = between(rng, 0, 99)
  case roll {
    r if r < 16 -> {
      let #(trigger_roll, rng) = between(rng, 0, 9)
      let trigger = case trigger_roll {
        0 -> Trigger("message", "other")
        _ -> own_trigger(key)
      }
      let #(by_roll, rng) = between(rng, 0, 9)
      let #(n, rng) = between(rng, -5, 60)
      let #(at, rng) = between(rng, 0, 400)
      let by = case by_roll {
        0 | 1 | 2 -> AtMinute(at)
        3 -> WithinMinutes(0)
        _ -> WithinMinutes(n)
      }
      let #(decided_roll, rng) = between(rng, 0, 4)
      let #(decided_at, rng) = between(rng, 0, 500)
      let decided = case decided_roll {
        0 -> Some(decided_at)
        _ -> None
      }
      // The tries come from a draw already made, so the walks take the
      // same turns they took before keys had tries: one key in four gets
      // few.
      let tries = case decided_at % 12 {
        0 | 1 | 2 -> decided_at % 12 + 1
        _ -> 1000
      }
      #(Expect(key:, subject:, trigger:, by:, decided:, tries:), rng)
    }
    r if r < 18 -> #(ExpectRolledBack(key, subject, own_trigger(key)), rng)
    r if r < 26 -> #(TryNext(key), rng)
    r if r < 29 -> #(CrashedTry(key), rng)
    r if r < 36 -> #(CrashedAfterFailure(key), rng)
    r if r < 62 && held > 0 -> {
      let #(recent, rng) = between(rng, 0, 1)
      let #(index, rng) = case recent {
        0 -> between(rng, int.max(0, held - 3), held - 1)
        _ -> between(rng, 0, held - 1)
      }
      let #(kind_roll, rng) = between(rng, 0, 9)
      // Rolls of 5 and 6 stand where recommendations about another
      // subject than the key's stood, refused, before proposals lost their
      // subject: they change nothing, so recommendations end keys about as
      // often as they did and the walks keep their reach.
      case kind_roll {
        0 | 1 | 2 -> #(Settle(index, Fail), rng)
        3 | 4 -> #(Settle(index, GiveUp), rng)
        5 | 6 -> #(Clock(0), rng)
        _ -> #(Settle(index, Rec), rng)
      }
    }
    r if r < 69 -> #(Withdraw(key), rng)
    r if r < 72 -> #(WakeNow(key), rng)
    r if r < 78 -> #(DeliverDue, rng)
    r if r < 82 -> #(Happened(subject), rng)
    r if r < 94 -> {
      let #(back, rng) = between(rng, 0, 9)
      let #(n, rng) = between(rng, 1, 40)
      case back {
        0 -> #(Clock(0 - n), rng)
        _ -> #(Clock(n), rng)
      }
    }
    _ -> #(Again, rng)
  }
}

// -- The reference model -------------------------------------------------------------

type M {
  Empty
  /// `tries`: the key's budget, its first expectation's.
  MOpen(
    subject: Subject,
    trigger: Trigger,
    due: Timestamp,
    failures: Int,
    tries: Int,
  )
  /// `late`: the ending the recommendation came after (it starts
  /// `Expired(cause)`), or None when the policy ran on it.
  MRec(
    subject: Subject,
    trigger: Trigger,
    failures: Int,
    late: Option(ExpiryCause),
  )
  MEnded(subject: Subject, trigger: Trigger, cause: ExpiryCause, failures: Int)
}

/// What the verb must answer, as a comparable value.
type Answer {
  AOpen(key: String, number: Int, due: Timestamp)
  /// Recommended. `Some(Some(cause))`: a late one, started `Expired(cause)`;
  /// `Some(None)`: the policy ran on it (not expired); `None`: not checked
  /// (an occurrence already recommended, whose status moves on its own).
  ARec(late: Option(Option(ExpiryCause)))
  AEnded(ExpiryCause)
  ARefused(Refusal)
  /// Not checked (a wake-up's answer on an occurrence).
  AAny
}

type HeldAttempt {
  HeldAttempt(key: String, attempt: Attempt)
}

type State {
  State(
    w: World,
    model: Dict(String, M),
    held: List(HeldAttempt),
    log: List(String),
    seed: Int,
    last: Option(Op),
    clock: Int,
    /// The decision deadline each key's expectations give, the earliest
    /// they carry: observed apart from `recommend_by`, which folds it in.
    decide: Dict(String, Timestamp),
    /// How often each kind of answer was seen, for the coverage test.
    seen: Dict(String, Int),
  )
}

fn m(state: State, key: String) -> M {
  dict.get(state.model, key) |> result_unwrap(Empty)
}

fn result_unwrap(r: Result(a, b), default: a) -> a {
  case r {
    Ok(v) -> v
    Error(_) -> default
  }
}

/// The store clock a verb on `key` runs at: never earlier than the record's
/// last entry.
fn now_for(state: State, key: String) -> Timestamp {
  let clock = memory.now(state.w.db)
  case list.last(memory.entries(state.w.db, proposing.key_of(key))) {
    Ok(last) ->
      case timestamp.compare(clock, last.at) {
        order.Lt -> last.at
        _ -> clock
      }
    Error(Nil) -> clock
  }
}

fn reached(now: Timestamp, at: Timestamp) -> Bool {
  timestamp.compare(now, at) != order.Lt
}

fn earliest(a: Timestamp, b: Timestamp) -> Timestamp {
  case timestamp.compare(a, b) {
    order.Gt -> b
    _ -> a
  }
}

fn standing_of(key: String, model: M) -> Answer {
  case model {
    Empty -> ARefused(decisions.NotExpected)
    MOpen(due:, failures:, ..) -> AOpen(key, failures + 1, due)
    MRec(..) -> ARec(None)
    MEnded(cause:, ..) -> AEnded(cause)
  }
}

/// What a verb answered for `key`, the key it was called with.
fn answer_of(key: String, result: Result(Standing(String), Refusal)) -> Answer {
  case result {
    Ok(Open(a)) -> {
      let due = decisions.attempt_due(a)
      AOpen(key, decisions.attempt_number(a), due)
    }
    Ok(Recommended(occ)) ->
      ARec(
        Some(case occ.status {
          occurrence.Expired(cause) -> Some(cause)
          _ -> None
        }),
      )
    Ok(Ended(cause)) -> AEnded(cause)
    Error(refusal) -> ARefused(refusal)
  }
}

fn same(expected: Answer, got: Answer) -> Bool {
  case expected, got {
    AAny, _ -> True
    ARec(None), ARec(_) -> True
    _, _ -> expected == got
  }
}

fn fail(state: State, why: String) -> a {
  panic as {
    "seed "
    <> int.to_string(state.seed)
    <> " after "
    <> int.to_string(list.length(state.log))
    <> " ops: "
    <> why
    <> "\nops:\n"
    <> string.join(list.reverse(state.log), "\n")
  }
}

fn check_answer(
  state: State,
  key: String,
  expected: Answer,
  result: Result(Standing(String), Refusal),
) -> Nil {
  let got = answer_of(key, result)
  case same(expected, got) {
    True -> Nil
    False ->
      fail(
        state,
        "expected "
          <> string.inspect(expected)
          <> ", got "
          <> string.inspect(got),
      )
  }
}

fn note(state: State, op: String, answer: Answer) -> State {
  let kind = case answer {
    AOpen(..) -> "open"
    ARec(Some(Some(cause))) -> "late recommendation " <> cause_name(cause)
    ARec(_) -> "recommended"
    AEnded(cause) -> "ended " <> cause_name(cause)
    ARefused(refusal) -> "refused " <> string.inspect(refusal)
    AAny -> "any"
  }
  // Refusals carry values; keep only their name.
  let kind = case string.split_once(kind, "(") {
    Ok(#(name, _)) -> name
    Error(Nil) -> kind
  }
  let label = op <> ": " <> kind
  State(
    ..state,
    seen: dict.upsert(state.seen, label, fn(n) { option.unwrap(n, 0) + 1 }),
  )
}

fn note_if(state: State, when: Bool, op: String, answer: Answer) -> State {
  case when {
    True -> note(state, op, answer)
    False -> state
  }
}

fn cause_name(cause: ExpiryCause) -> String {
  case cause {
    DeadlinePassed -> "deadline"
    ending.Withdrawn(_) -> "withdrawn"
    ending.GaveUp(_) -> "gave up"
    Superseded(_) -> "superseded"
    ending.Recalled -> "recalled"
  }
}

/// The rule-table cell a settle falls in: the key's state, the outcome and
/// the try's number against the record's count.
fn cell(model: M, now: Timestamp, kind: Kind, number: Int) -> String {
  let state = case model {
    Empty -> "empty"
    MOpen(..) ->
      case lapsed(model, now) {
        True -> "lapsed_unwritten"
        False -> "open"
      }
    MEnded(cause:, ..) -> "ended " <> cause_name(cause)
    MRec(..) -> "recommended"
  }
  let failures = case model {
    Empty -> 0
    MOpen(failures:, ..) | MEnded(failures:, ..) | MRec(failures:, ..) ->
      failures
  }
  let class = case int.compare(number, failures + 1) {
    order.Lt -> "older"
    order.Eq -> "fresh"
    order.Gt -> "newer"
  }
  let outcome = case kind {
    Fail -> "Failed"
    GiveUp -> "GaveUp"
    Rec -> "Recommend"
  }
  "cell " <> state <> " x " <> outcome <> " x " <> class
}

fn keep(state: State, key: String, result) -> State {
  case result {
    Ok(Open(a)) ->
      State(..state, held: list.append(state.held, [HeldAttempt(key, a)]))
    _ -> state
  }
}

fn set(state: State, key: String, model: M) -> State {
  State(..state, model: dict.insert(state.model, key, model))
}

fn lapse(model: M) -> M {
  case model {
    MOpen(subject:, trigger:, failures:, ..) ->
      MEnded(subject:, trigger:, cause: DeadlinePassed, failures:)
    other -> other
  }
}

fn lapsed(model: M, now: Timestamp) -> Bool {
  case model {
    MOpen(due:, ..) -> reached(now, due)
    _ -> False
  }
}

// -- Applying an op to the store and the model -----------------------------------------

fn apply(state: State, op: Op) -> State {
  let state = State(..state, log: [string.inspect(op), ..state.log])
  let w = state.w
  let d = desk()
  case op {
    Expect(key:, subject:, trigger:, by:, decided:, tries:) -> {
      let now = now_for(state, key)
      let resolved = case by {
        WithinMinutes(n) -> timestamp.add(now, duration.minutes(n))
        AtMinute(n) -> minutes(n)
      }
      let resolved = case decided {
        Some(at) -> earliest(resolved, minutes(at))
        None -> resolved
      }
      let e =
        decisions.expectation(
          trigger:,
          about: subject,
          recommend_by: case by {
            WithinMinutes(n) -> decisions.Within(duration.minutes(n))
            AtMinute(n) -> decisions.At(minutes(n))
          },
          tries: proposing.tries(tries),
        )
      let e = case decided {
        Some(at) -> decisions.decided_by(e, at: minutes(at))
        None -> e
      }
      let result =
        world.in_tx(w, decisions.expect(
          d,
          _,
          key: proposing.key_of(key),
          expectation: e,
        ))
      let model = m(state, key)
      let other = fn(t, s) {
        #(ARefused(decisions.ExpectedOtherwise(trigger: t, subject: s)), model)
      }
      let #(expected, after) = case model {
        Empty ->
          case reached(now, resolved) {
            True -> #(
              AEnded(DeadlinePassed),
              MEnded(subject, trigger, DeadlinePassed, 0),
            )
            False -> #(
              AOpen(key, 1, resolved),
              MOpen(subject, trigger, resolved, 0, tries),
            )
          }
        MRec(subject: s, trigger: t, ..) ->
          case s == subject {
            True -> #(ARec(None), model)
            False -> other(t, s)
          }
        // Ended: the ending, whatever the trigger; another subject is
        // refused in every state.
        MEnded(subject: s, trigger: t, cause:, ..) ->
          case s == subject {
            True -> #(AEnded(cause), model)
            False -> other(t, s)
          }
        // Open: another trigger is refused, unless the key has lapsed.
        MOpen(subject: s, trigger: t, due:, failures:, tries: kept) ->
          case s == subject, lapsed(model, now), t == trigger {
            False, _, _ -> other(t, s)
            True, True, _ -> #(AEnded(DeadlinePassed), lapse(model))
            True, False, False -> other(t, s)
            True, False, True -> {
              let due = earliest(due, resolved)
              let after = MOpen(s, t, due, failures, kept)
              case reached(now, due) {
                True -> #(AEnded(DeadlinePassed), lapse(after))
                False -> #(AOpen(key, failures + 1, due), after)
              }
            }
          }
      }
      // The expectation is written, and its decision deadline kept, on a
      // new key, and on an open key it does not refuse or find lapsed.
      let written = case model {
        Empty -> True
        MOpen(subject: s, trigger: t, ..) ->
          s == subject && t == trigger && !lapsed(model, now)
        MRec(..) | MEnded(..) -> False
      }
      let decide = case written, decided {
        True, Some(at) ->
          dict.upsert(state.decide, key, fn(old) {
            case old {
              Some(old) -> earliest(old, minutes(at))
              None -> minutes(at)
            }
          })
        _, _ -> state.decide
      }
      check_answer(state, key, expected, result)
      note(State(..state, decide:), "expect", expected)
      |> set(key, after)
      |> keep(key, result)
    }

    ExpectRolledBack(key:, subject:, trigger:) -> {
      let result =
        world.in_tx(w, fn(tx) {
          case
            decisions.expect(
              d,
              tx,
              key: proposing.key_of(key),
              expectation: decisions.expectation(
                trigger:,
                about: subject,
                recommend_by: decisions.Within(duration.minutes(30)),
                tries: proposing.tries(1000),
              ),
            )
          {
            Ok(standing) -> Error(Ok(standing))
            Error(refusal) -> Error(Error(refusal))
          }
        })
      case result {
        Error(Ok(standing)) -> keep(state, key, Ok(standing))
        _ -> state
      }
    }

    TryNext(key:) -> {
      let now = now_for(state, key)
      let result =
        world.in_tx(w, decisions.attempt(d, _, key: proposing.key_of(key)))
      let model = m(state, key)
      let after = case lapsed(model, now) {
        True -> lapse(model)
        False -> model
      }
      check_answer(state, key, standing_of(key, after), result)
      note(state, "attempt", standing_of(key, after))
      |> set(key, after)
      |> keep(key, result)
    }

    CrashedTry(key:) -> {
      let result =
        world.in_tx(w, fn(tx) {
          case decisions.attempt(d, tx, key: proposing.key_of(key)) {
            Ok(Open(a)) -> {
              let _ = decisions.settle(d, tx, attempt: a, with: failure())
              Error(Some(a))
            }
            _ -> Error(None)
          }
        })
      case result {
        Error(Some(a)) -> keep(state, key, Ok(Open(a)))
        _ -> state
      }
    }

    CrashedAfterFailure(key:) -> {
      let result =
        world.in_tx(w, fn(tx) {
          case decisions.attempt(d, tx, key: proposing.key_of(key)) {
            Ok(Open(a)) ->
              case decisions.settle(d, tx, attempt: a, with: failure()) {
                Ok(Open(next)) -> Error(Some(next))
                _ -> Error(None)
              }
            _ -> Error(None)
          }
        })
      case result {
        Error(Some(a)) -> keep(state, key, Ok(Open(a)))
        _ -> state
      }
    }

    Settle(held:, kind:) -> {
      let assert Ok(HeldAttempt(key:, attempt: a)) =
        list.drop(state.held, held) |> list.first
      let now = now_for(state, key)
      let outcome = case kind {
        Fail -> failure()
        GiveUp -> GaveUp(model.failure(model.Raised("gone")))
        Rec -> Recommend(proposal(key))
      }
      let result =
        world.in_tx(w, decisions.settle(d, _, attempt: a, with: outcome))
      let model = m(state, key)
      let number = decisions.attempt_number(a)
      // The rule table of ADR 0094.
      let #(expected, after) = case model, kind {
        Empty, _ -> #(ARefused(decisions.NotExpected), model)
        // recommended: nothing, whatever the outcome or subject.
        MRec(..), _ -> #(ARec(None), model)
        // superseded: nothing, whatever the outcome or subject.
        MEnded(cause: Superseded(_) as cause, ..), _ -> #(AEnded(cause), model)
        // Recommend, any number: kept; late after any other ending.
        // The occurrence has the expectation's trigger and subject.
        MOpen(subject: s, trigger: t, failures:, ..), Rec
        | MEnded(subject: s, trigger: t, failures:, ..), Rec
        -> {
          let late = case model {
            MEnded(cause:, ..) -> Some(cause)
            _ ->
              case lapsed(model, now) {
                True -> Some(DeadlinePassed)
                False -> None
              }
          }
          #(ARec(Some(late)), MRec(s, t, failures, late))
        }
        // lapsed / withdrawn / gave up: a failure or give-up writes nothing.
        MEnded(cause:, ..), _ -> #(AEnded(cause), model)
        MOpen(subject: s, trigger: t, due:, failures:, tries:), _ ->
          case lapsed(model, now), number == failures + 1, kind {
            // recommend_by passed, expiry not written: the expiry only.
            True, _, _ -> #(AEnded(DeadlinePassed), lapse(model))
            // The last try failed: the key gives up with its failure.
            False, True, Fail if failures + 1 >= tries -> {
              let cause = ending.GaveUp(failed_failure())
              #(AEnded(cause), MEnded(s, t, cause, failures + 1))
            }
            False, True, Fail -> #(
              AOpen(key, failures + 2, due),
              MOpen(s, t, due, failures + 1, tries),
            )
            False, False, Fail -> #(AOpen(key, failures + 1, due), model)
            False, True, GiveUp -> #(
              AEnded(ending.GaveUp(model.failure(model.Raised("gone")))),
              MEnded(
                s,
                t,
                ending.GaveUp(model.failure(model.Raised("gone"))),
                failures + 1,
              ),
            )
            False, False, GiveUp -> #(
              AEnded(ending.GaveUp(model.failure(model.Raised("gone")))),
              MEnded(
                s,
                t,
                ending.GaveUp(model.failure(model.Raised("gone"))),
                failures,
              ),
            )
            False, _, Rec -> panic as "unreachable"
          }
      }
      check_answer(state, key, expected, result)
      let stale = case model, kind {
        MOpen(failures:, ..), Fail | MOpen(failures:, ..), GiveUp ->
          number != failures + 1 && !lapsed(model, now)
        _, _ -> False
      }
      let last_try = case model, kind {
        MOpen(failures:, tries:, ..), Fail ->
          number == failures + 1 && failures + 1 >= tries && !lapsed(model, now)
        _, _ -> False
      }
      note(state, "settle " <> string.inspect(kind), expected)
      |> note_if(stale, "settle stale", expected)
      |> note_if(last_try, "settle last try", expected)
      |> note(cell(model, now, kind, number), AAny)
      |> set(key, after)
      |> keep(key, result)
    }

    Withdraw(key:) -> {
      let now = now_for(state, key)
      let result =
        world.in_tx(w, decisions.withdraw_expectation(
          d,
          _,
          key: proposing.key_of(key),
          reason: "w",
        ))
      let model = m(state, key)
      let after = case model, lapsed(model, now) {
        MOpen(..), True -> lapse(model)
        MOpen(subject:, trigger:, failures:, ..), False ->
          MEnded(subject:, trigger:, cause: ending.Withdrawn("w"), failures:)
        _, _ -> model
      }
      check_answer(state, key, standing_of(key, after), result)
      note(state, "withdraw", standing_of(key, after))
      |> set(key, after)
    }

    WakeNow(key:) -> {
      let now = now_for(state, key)
      let result =
        world.in_tx(w, decisions.wake(d, _, occurrence: proposing.key_of(key)))
      let model = m(state, key)
      case model, result {
        Empty, Error(decisions.UnknownOccurrence) -> state
        // A late recommendation started expired: nothing is ever due.
        MRec(late: Some(_), ..), Ok(decisions.NothingDue) ->
          note(state, "wake late", AAny)
        MRec(late: None, ..), Ok(_) -> state
        MEnded(..), Ok(decisions.NothingDue) -> state
        MOpen(due:, ..), Ok(decisions.NotDue(until)) ->
          case !lapsed(model, now) && until == due {
            True -> state
            False ->
              fail(
                state,
                "early wake-up answered NotDue " <> string.inspect(until),
              )
          }
        MOpen(..), Ok(decisions.LapsedBefore(_)) ->
          case lapsed(model, now) {
            True ->
              set(state, key, lapse(model))
              |> note("wake", AEnded(DeadlinePassed))
            False -> fail(state, "wake-up lapsed a record not due")
          }
        _, _ ->
          fail(
            state,
            "wake on "
              <> string.inspect(model)
              <> " answered "
              <> string.inspect(result),
          )
      }
    }

    DeliverDue -> deliver_due(state)

    Happened(subject:) -> {
      // Each key's time is read before the write, which is when the desk
      // judged whether its record had lapsed.
      let before =
        dict.map_values(state.model, fn(key, _) { now_for(state, key) })
      let result =
        world.in_tx(w, decisions.happened(d, _, event, about: subject))
      let assert Ok(supersession) = result
      // A late recommendation is already expired: nothing supersedes it.
      list.each(supersession.expired, fn(occ) {
        case m(state, decisions.key_to_string(occ.id)) {
          MRec(late: Some(_), ..) ->
            fail(
              state,
              "happened expired a late recommendation "
                <> decisions.key_to_string(occ.id),
            )
          _ -> Nil
        }
      })
      let #(state, ended) =
        dict.fold(state.model, #(state, []), fn(acc, key, model) {
          let #(state, ended) = acc
          case model {
            MOpen(subject: s, trigger:, failures:, ..) if s == subject -> {
              let assert Ok(now) = dict.get(before, key)
              let cause = case lapsed(model, now) {
                True -> DeadlinePassed
                False -> Superseded(event)
              }
              #(
                set(state, key, MEnded(s, trigger, cause, failures))
                  |> note("happened", AEnded(cause)),
                [key, ..ended],
              )
            }
            _ -> acc
          }
        })
      case
        list.sort(
          list.map(supersession.not_begun, decisions.key_to_string),
          string.compare,
        )
        == list.sort(ended, string.compare)
      {
        True -> state
        False ->
          fail(
            state,
            "happened ended "
              <> string.inspect(supersession.not_begun)
              <> ", model "
              <> string.inspect(ended),
          )
      }
    }

    Clock(minutes: n) -> {
      let clock = int.max(0, state.clock + n)
      world.at(w, duration.minutes(clock))
      State(..state, clock:) |> note_if(n < 0, "clock", AAny)
    }

    Again ->
      case state.last {
        Some(previous) -> apply(state, previous)
        None -> state
      }
  }
}

fn failure() {
  Failed(failed_failure())
}

fn failed_failure() -> model.Failure {
  model.failure(model.Raised("provider timed out"))
}

/// Deliver the due wake-ups as a job queue would, and the model with them.
fn deliver_due(state: State) -> State {
  let due = memory.take_due(state.w.db)
  list.fold(due, state, fn(state, wake) {
    let key = wake.occurrence
    let now = now_for(state, key)
    let #(_, waker) = decisions.waker(desk())
    case world.in_tx(state.w, waker(_, proposing.key_of(key))) {
      Ok(None) -> {
        let model = m(state, key)
        case lapsed(model, now) {
          True ->
            set(state, key, lapse(model))
            |> note("deliver", AEnded(DeadlinePassed))
          False -> state
        }
      }
      Ok(Some(until)) -> {
        memory.snooze(state.w.db, wake, until)
        state
      }
      Error(refusal) ->
        fail(state, "a wake-up failed: " <> decisions.describe(refusal))
    }
  })
}

// -- Invariants after every op ---------------------------------------------------------

fn count(items: List(a), what: fn(a) -> Bool) -> Int {
  list.count(items, what)
}

fn invariants(state: State, keys: List(String)) -> Nil {
  let w = state.w
  // I3, I5-I8 of decisions/testing over every record of the point.
  case
    world.in_tx(
      w,
      testing.check(_, memory.inspection(), [testing.audit_record(desk())]),
    )
  {
    Ok(_) -> Nil
    Error(violations) -> fail(state, "audit: " <> string.inspect(violations))
  }
  list.each(keys, fn(key) {
    let model = m(state, key)
    let stored = memory.entries(w.db, proposing.key_of(key))
    let kinds = list.map(stored, fn(s) { s.kind })
    let prefix = list.take_while(kinds, fn(k) { k != "recommended" })
    let failures = count(prefix, fn(k) { k == "attempt_failed" })
    let expiries = count(prefix, fn(k) { k == "expired" })
    // The record folds, and stands where the model says.
    let read =
      world.in_tx(w, decisions.read_record(
        desk(),
        _,
        key: proposing.key_of(key),
      ))
    let notices =
      count(memory.notices(w.db), fn(notice) { notice.occurrence == key })
    let decide = dict.get(state.decide, key) |> option.from_result
    let ok = case model, read {
      Empty, Error(decisions.UnknownOccurrence) -> kinds == []
      MOpen(due:, failures: f, ..), Ok(decisions.NotBegun(pending)) ->
        pending.ended == None
        && pending.recommend_by == due
        && pending.decide_by == decide
        && list.length(pending.attempts) == f
        && failures == f
        && expiries == 0
        && notices == 0
      MEnded(cause:, failures: f, ..), Ok(decisions.NotBegun(pending)) ->
        pending.ended == Some(cause)
        && pending.decide_by == decide
        && failures == f
        && expiries == 1
        // The ending is the last entry: nothing after it.
        && list.last(kinds) == Ok("expired")
        && notices == 1
      MRec(failures: f, late:, ..), Ok(decisions.Begun(occ)) ->
        failures == f
        && list.length(occ.attempts) == f
        // Exactly one recommendation, whatever the order of the tries.
        && count(kinds, fn(k) { k == "recommended" }) == 1
        && case late {
          // The policy ran: no expiry before it.
          None -> expiries == 0 && notices <= 1
          // A late one: one expiry, last of the prefix, of that cause; the
          // occurrence started and stays expired with it, and its ending
          // admitted the only notice.
          Some(cause) ->
            expiries == 1
            && list.last(prefix) == Ok("expired")
            && occ.status == occurrence.Expired(cause)
            && notices == 1
            // Nothing after the recommendation: no policy, no showing.
            && list.last(kinds) == Ok("recommended")
            && hidden(state, key)
        }
      _, _ -> False
    }
    case ok {
      True -> Nil
      False ->
        fail(
          state,
          "record "
            <> key
            <> " "
            <> string.inspect(kinds)
            <> " notices "
            <> int.to_string(notices)
            <> " read "
            <> string.inspect(read)
            <> " model "
            <> string.inspect(model),
        )
    }
  })
}

/// A late recommendation is shown to nobody: not in the queue, and a card
/// does not open (tried in a transaction that rolls back).
fn hidden(state: State, key: String) -> Bool {
  let opens =
    world.in_tx(state.w, fn(tx) {
      case
        world.open(desk(), tx, proposing.key_of(key), world.caio_in_support)
      {
        Ok(_) -> Error(True)
        Error(_) -> Error(False)
      }
    })
  opens == Error(False)
  && !list.contains(memory.queue(state.w.db, "support"), proposing.key_of(key))
  && !list.contains(memory.review_queue(state.w.db), proposing.key_of(key))
}

// -- S19: liveness -------------------------------------------------------------------

/// From the state reached, with no application action: move the store clock
/// past every `recommend_by` and deliver the due wake-ups until none is
/// left. Every key is then recommended or ended. Run on a copy of the
/// store, so the walk goes on from where it was.
fn liveness(state: State, keys: List(String)) -> Nil {
  let copy = world.restart(state.w)
  memory.set_clock(copy.db, minutes(60 * 24 * 30))
  let rounds = drain(copy, 0)
  list.each(keys, fn(key) {
    case
      world.in_tx(copy, decisions.read_record(
        desk(),
        _,
        key: proposing.key_of(key),
      ))
    {
      Ok(decisions.Begun(_)) -> Nil
      Ok(decisions.NotBegun(pending)) ->
        case pending.ended {
          Some(_) -> Nil
          None ->
            fail(
              state,
              "liveness: "
                <> key
                <> " still open after "
                <> int.to_string(rounds)
                <> " delivery rounds: "
                <> string.inspect(pending),
            )
        }
      Error(decisions.UnknownOccurrence) -> Nil
      Error(refusal) ->
        fail(state, "liveness read: " <> string.inspect(refusal))
    }
  })
  // Nothing about the expectations is left to wake.
  case
    world.in_tx(
      copy,
      testing.check(_, memory.inspection(), [testing.audit_record(desk())]),
    )
  {
    Ok(_) -> Nil
    Error(violations) ->
      fail(state, "liveness audit: " <> string.inspect(violations))
  }
}

fn drain(w: World, rounds: Int) -> Int {
  case rounds > 20 {
    True -> rounds
    False -> {
      let delivered = world.deliver_due(w, [decisions.waker(desk())])
      case delivered {
        0 -> rounds
        _ -> drain(w, rounds + 1)
      }
    }
  }
}

// -- Runs ---------------------------------------------------------------------------------

pub fn run(seed: Int) -> Dict(String, Int) {
  let rng = Rng(seed)
  let #(key_count, rng) = between(rng, 3, 4)
  let keys =
    list.map(world.numbers(1, key_count), fn(i) { "prop:k" <> int.to_string(i) })
  let #(ops, rng) = between(rng, 40, 110)
  let state =
    State(
      w: world.new(),
      model: dict.new(),
      held: [],
      log: [],
      seed:,
      last: None,
      clock: 0,
      decide: dict.new(),
      seen: dict.new(),
    )
  let #(state, _) =
    list.fold(world.numbers(1, ops), #(state, rng), fn(acc, i) {
      let #(state, rng) = acc
      let #(op, rng) = gen_op(rng, keys, list.length(state.held))
      let state = apply(state, op)
      let state = case op {
        Again -> state
        _ -> State(..state, last: Some(op))
      }
      invariants(state, keys)
      case i % 10 == 0 {
        True -> liveness(state, keys)
        False -> Nil
      }
      #(state, rng)
    })
  liveness(state, keys)
  dict.insert(state.seen, "ops", ops)
}

const runs_per_test = 60

const blocks = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]

fn runs(block: Int) -> Nil {
  list.each(world.numbers(1, runs_per_test), fn(i) {
    let _ = run(block * 1000 + i)
    Nil
  })
}

pub fn s20_random_interleavings_block_1_test() {
  runs(1)
}

pub fn s20_random_interleavings_block_2_test() {
  runs(2)
}

pub fn s20_random_interleavings_block_3_test() {
  runs(3)
}

pub fn s20_random_interleavings_block_4_test() {
  runs(4)
}

pub fn s20_random_interleavings_block_5_test() {
  runs(5)
}

pub fn s20_random_interleavings_block_6_test() {
  runs(6)
}

pub fn s20_random_interleavings_block_7_test() {
  runs(7)
}

pub fn s20_random_interleavings_block_8_test() {
  runs(8)
}

pub fn s20_random_interleavings_block_9_test() {
  runs(9)
}

pub fn s20_random_interleavings_block_10_test() {
  runs(10)
}

/// S19 on its own: whatever the ops, the clock past every deadline and the
/// due wake-ups delivered leave nothing open. (Every S20 run also checks it
/// every 10 ops and at its end, on a copy of the store.)
pub fn s19_liveness_from_every_tenth_state_test() {
  list.each(world.numbers(1, 20), fn(i) {
    let _ = run(9000 + i)
    Nil
  })
}

/// A repeated expect whose `recommend_by` is later but whose `decide_by` is
/// earlier keeps the earlier of each: 15 and 120 from 15/240 then, a
/// minute on, 20/120. A model that folded `decide_by` into `recommend_by`
/// alone would not see the tighter decision deadline dropped.
pub fn a_repeated_expect_keeps_each_earlier_deadline_test() {
  let key = "prop:k1"
  let state =
    State(
      w: world.new(),
      model: dict.new(),
      held: [],
      log: [],
      seed: 0,
      last: None,
      clock: 0,
      decide: dict.new(),
      seen: dict.new(),
    )
  let expect = fn(by, decided) {
    Expect(
      key:,
      subject: ana,
      trigger: own_trigger(key),
      by:,
      decided:,
      tries: 1000,
    )
  }
  let state =
    [
      expect(AtMinute(15), Some(240)),
      Clock(1),
      expect(AtMinute(20), Some(120)),
    ]
    |> list.fold(state, fn(state, op) {
      let state = apply(state, op)
      invariants(state, [key])
      state
    })
  let assert Ok(decisions.NotBegun(pending)) =
    world.in_tx(state.w, decisions.read_record(
      desk(),
      _,
      key: proposing.key_of(key),
    ))
  assert pending.recommend_by == minutes(15)
  assert pending.decide_by == Some(minutes(120))
}

/// The random walks reach every outcome the model names, and every cell of
/// the settle rule table: without this, a generator that never got there
/// would pass for the wrong reason. Prints the counts over the 600 S20
/// runs (the blocks' seeds).
pub fn s20_the_walks_reach_every_outcome_test() {
  let seen =
    list.flat_map(blocks, fn(block) {
      list.map(world.numbers(1, runs_per_test), fn(i) { block * 1000 + i })
    })
    |> list.fold(dict.new(), fn(total, seed) {
      dict.combine(total, run(seed), fn(a, b) { a + b })
    })
  io.println(
    "\nS20 coverage over "
    <> int.to_string(list.length(blocks) * runs_per_test)
    <> " runs:\n"
    <> {
      dict.to_list(seen)
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.map(fn(pair) { "  " <> pair.0 <> " = " <> int.to_string(pair.1) })
      |> string.join("\n")
    },
  )
  let cells = {
    let states = [
      "open", "lapsed_unwritten", "ended deadline", "ended withdrawn",
      "ended gave up", "ended superseded", "recommended",
    ]
    use state <- list.flat_map(states)
    use outcome <- list.flat_map(["Recommend", "Failed", "GaveUp"])
    use class <- list.map(["older", "fresh", "newer"])
    "cell " <> state <> " x " <> outcome <> " x " <> class <> ": any"
  }
  let required = [
    "expect: open",
    "expect: ended deadline",
    "expect: ended withdrawn",
    "expect: ended gave up",
    "expect: recommended",
    "expect: refused ExpectedOtherwise",
    "attempt: open",
    "attempt: ended deadline",
    "attempt: refused NotExpected",
    "settle Fail: open",
    "settle GiveUp: ended gave up",
    "settle Rec: recommended",
    "settle Rec: late recommendation deadline",
    "settle Rec: late recommendation withdrawn",
    "settle Rec: late recommendation gave up",
    "settle Fail: refused NotExpected",
    "settle stale: open",
    "settle stale: ended gave up",
    "settle last try: ended gave up",
    "settle Fail: ended deadline",
    "settle Fail: recommended",
    "settle GiveUp: ended superseded",
    "withdraw: ended withdrawn",
    "withdraw: ended deadline",
    "withdraw: recommended",
    "withdraw: refused NotExpected",
    "happened: ended superseded",
    "deliver: ended deadline",
    "wake: ended deadline",
    "wake late: any",
    "clock: any",
    ..cells
  ]
  let missing =
    list.filter(required, fn(label) {
      case dict.get(seen, label) {
        Ok(n) if n > 0 -> False
        _ -> True
      }
    })
  case missing {
    [] -> Nil
    _ -> panic as { "the walks never reached: " <> string.join(missing, "; ") }
  }
}
