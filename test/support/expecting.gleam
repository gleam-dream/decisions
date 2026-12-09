//// The expectation verbs as the tests use them.
////
//// On any desk: expect a key for a day (`expect_for_a_day`), record the
//// next try on it as failed (`fail`), read the number an open standing
//// offers (`next`).
////
//// The shared setup for the expectation rule tests: one point superseded
//// by "newer_message", one key, the verbs in transactions of their own.

import decisions.{
  type Attempt, type Desk, type Refusal, type Standing, Failed, Gated, GaveUp,
  Open,
}
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Subject, type Trigger, Agent, Manifest, Recommendation, RuleFired,
  Subject, Trigger,
}
import decisions/wire
import gleam/list
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import support/policies
import support/proposing
import support/world.{type World}

// -- On any desk ---------------------------------------------------------------

/// `expect` the key, due within a day.
pub fn expect_for_a_day(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  trigger trigger: Trigger,
  about subject: Subject,
) -> Result(Standing(o), Refusal) {
  decisions.expect(
    desk,
    tx,
    key: proposing.key_of(key),
    expectation: decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: proposing.tries(20),
    ),
  )
}

/// The key's next try, failed: `attempt`, then `settle` with the failure.
/// A key that is not open answers its standing and nothing is written.
pub fn fail(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  failure failure: model.Failure,
) -> Result(Standing(o), Refusal) {
  case decisions.attempt(desk, tx, key: proposing.key_of(key)) {
    Ok(decisions.Open(try)) ->
      decisions.settle(desk, tx, attempt: try, with: decisions.Failed(failure))
    other -> other
  }
}

/// The number of the try an open standing offers; crashes otherwise.
pub fn next(standing: Standing(o)) -> Int {
  let assert decisions.Open(try) = standing
  decisions.attempt_number(try)
}

// -- The rule tests' point and key ---------------------------------------------

pub const ana = Subject("party", "ana")

pub const bob = Subject("party", "bob")

pub const key = "exp:k1"

pub const m1 = Trigger("message", "m1")

pub const event = "newer_message"

pub fn point() {
  decisions.point("exp.reply", wire.text())
  |> decisions.superseded_by(event)
}

pub fn desk_for(point) {
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(tx, _) {
        world.push(tx, "sent", "sent")
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("support"))) },
    over: memory.port(),
  )
}

pub fn desk() {
  desk_for(point())
}

pub fn proposal_saying(text: String) {
  proposing.proposal(
    trigger: m1,
    about: ana,
    context: Manifest([], "r"),
    recommending: Recommendation(
      text,
      Agent("reply", "1"),
      RuleFired("r"),
      [],
      vocabulary.no_reads,
    ),
  )
}

pub fn proposal() {
  proposal_saying("Olá")
}

pub fn minutes(n: Int) -> Duration {
  duration.minutes(n)
}

pub fn t(offset: Duration) -> Timestamp {
  timestamp.add(world.t0(), offset)
}

/// `expectation` with `tries` tries.
pub fn expectation_with(by: decisions.Deadline, tries: Int) {
  decisions.expectation(
    trigger: m1,
    about: ana,
    recommend_by: by,
    tries: proposing.tries(tries),
  )
}

pub fn expectation(by: decisions.Deadline) {
  decisions.expectation(
    trigger: m1,
    about: ana,
    recommend_by: by,
    tries: proposing.tries(20),
  )
}

pub fn expect(w: World, e) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.expect(
    desk(),
    _,
    key: proposing.key_of(key),
    expectation: e,
  ))
}

pub fn attempt(w: World) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.attempt(desk(), _, key: proposing.key_of(key)))
}

pub fn settle(
  w: World,
  a: Attempt,
  outcome,
) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.settle(desk(), _, attempt: a, with: outcome))
}

pub fn withdraw(w: World, reason: String) {
  world.in_tx(w, decisions.withdraw_expectation(
    desk(),
    _,
    key: proposing.key_of(key),
    reason:,
  ))
}

/// The failure a failed try records.
pub fn failed_failure() -> model.Failure {
  model.failure(model.Raised("provider timed out"))
}

pub fn failed() {
  Failed(failed_failure())
}

/// The failure a give-up gives up on.
pub fn gave_up_failure() -> model.Failure {
  model.failure(model.Raised("provider gone"))
}

pub fn gave_up() {
  GaveUp(gave_up_failure())
}

pub fn opened(
  standing: Result(Standing(String), decisions.Refusal),
) -> Attempt {
  let assert Ok(Open(a)) = standing
  a
}

pub fn open15(w: World) -> Attempt {
  opened(expect(w, expectation(decisions.Within(minutes(15)))))
}

/// `open15` with `tries` tries.
pub fn open15_with(w: World, tries: Int) -> Attempt {
  opened(expect(w, expectation_with(decisions.Within(minutes(15)), tries)))
}

/// An attempt whose number is one past the record's: taken in a
/// transaction that wrote a fresh failure and then rolled back.
pub fn newer_attempt(w: World) -> Attempt {
  let assert Error(newer) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Open(a)) =
        decisions.attempt(desk(), tx, key: proposing.key_of(key))
      let assert Ok(Open(next)) =
        decisions.settle(desk(), tx, attempt: a, with: failed())
      Error(next)
    })
  newer
}

pub fn kinds(w: World) -> List(String) {
  memory.entries(w.db, proposing.key_of(key))
  |> list.map(fn(stored) { stored.kind })
}

pub fn notices(w: World) -> Int {
  list.count(memory.notices(w.db), fn(notice) { notice.occurrence == key })
}

pub fn wake_times(w: World) -> List(Timestamp) {
  memory.wakes(w.db)
  |> list.filter(fn(wake) { wake.occurrence == key })
  |> list.map(fn(wake) { wake.at })
}

pub fn head(w: World) -> store.Head {
  let assert Ok(head) = list.key_find(memory.heads(w.db), proposing.key_of(key))
  head
}

pub fn invariants(w: World) -> Nil {
  world.invariants_hold(w, [testing.audit_record(desk())])
}

pub fn deliver(w: World) -> Int {
  world.deliver_due(w, [decisions.waker(desk())])
}

pub fn read(w: World) {
  world.in_tx(w, decisions.read_record(desk(), _, key: proposing.key_of(key)))
}

pub fn sent(w: World) -> List(String) {
  world.all(w.db, "sent")
}

pub fn supersede(w: World) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, decisions.happened(desk(), _, event, about: ana))
  Nil
}

/// Recommend `proposal` under an expected key as one try: `attempt`, then
/// `settle` with `Recommend`, both in `tx`. Answers as `recommend_once`
/// would: the occurrence, or `EndedBefore(cause)` when the expectation
/// ended before the try was taken.
pub fn recommend(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  proposal proposal: proposing.Proposed(o),
) -> Result(occurrence.Occurrence(o), Refusal) {
  case decisions.attempt(desk, tx, key: proposing.key_of(key)) {
    Ok(Open(try)) ->
      case
        decisions.settle(
          desk,
          tx,
          attempt: try,
          with: decisions.Recommend(proposing.bare(proposal)),
        )
      {
        Ok(decisions.Recommended(known)) -> Ok(known)
        Ok(decisions.Ended(cause)) -> Error(decisions.EndedBefore(cause))
        Ok(Open(_)) -> panic as "a recommendation leaves no try open"
        Error(refusal) -> Error(refusal)
      }
    Ok(decisions.Recommended(known)) -> Ok(known)
    Ok(decisions.Ended(cause)) -> Error(decisions.EndedBefore(cause))
    Error(refusal) -> Error(refusal)
  }
}
