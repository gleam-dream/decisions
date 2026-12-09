//// Evidence for the expectation verbs (`expect`,
//// `attempt`, `settle` with every outcome, `Abandon` among them), scenarios S01-S18 of
//// ADR 0094. Each test name starts with its scenario id. The settle rule
//// table is checked cell by cell in expectation_rule_table_test, and what
//// it could break in expectation_late_test.

import decisions.{
  type Attempt, type Standing, Ended, Failed, Gated, GaveUp, Open, Recommend,
  Recommended,
}
import decisions/ending.{DeadlinePassed, Superseded}
import decisions/key.{type Key}
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Subject, Agent, Manifest, Recommendation, RuleFired, Subject, Trigger,
}
import decisions/wire
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import support/policies
import support/proposing
import support/world.{type World}

const ana = Subject("party", "ana")

const bob = Subject("party", "bob")

const key = "exp:k1"

const m1 = Trigger("message", "m1")

fn point() {
  decisions.point("exp.reply", wire.text())
  |> decisions.superseded_by("newer_message")
}

fn desk_for(point) {
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("support"))) },
    over: memory.port(),
  )
}

fn desk() {
  desk_for(point())
}

fn proposal_about(subject: Subject) {
  proposing.proposal(
    trigger: m1,
    about: subject,
    context: Manifest([], "r"),
    recommending: Recommendation(
      "Olá",
      Agent("reply", "1"),
      RuleFired("r"),
      [],
      vocabulary.no_reads,
    ),
  )
}

fn proposal() {
  proposal_about(ana)
}

fn minutes(n: Int) -> Duration {
  duration.minutes(n)
}

fn t(offset: Duration) -> Timestamp {
  timestamp.add(world.t0(), offset)
}

fn expectation(by: decisions.Deadline) {
  decisions.expectation(
    trigger: m1,
    about: ana,
    recommend_by: by,
    tries: proposing.tries(20),
  )
}

fn expect(w: World, e) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.expect(
    desk(),
    _,
    key: proposing.key_of(key),
    expectation: e,
  ))
}

fn attempt(w: World) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.attempt(desk(), _, key: proposing.key_of(key)))
}

fn settle(
  w: World,
  a: Attempt,
  outcome,
) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.settle(desk(), _, attempt: a, with: outcome))
}

fn abandon(w: World, reason: String) {
  world.in_tx(w, decisions.abandon(
    desk(),
    _,
    key: proposing.key_of(key),
    reason:,
  ))
}

fn failed() {
  Failed(model.failure(model.Raised("provider timed out")))
}

fn gave_up_failure() -> model.Failure {
  model.failure(model.Raised("provider gone"))
}

fn gave_up() {
  GaveUp(gave_up_failure())
}

fn opened(standing: Result(Standing(String), decisions.Refusal)) -> Attempt {
  let assert Ok(Open(a)) = standing
  a
}

fn open15(w: World) -> Attempt {
  opened(expect(w, expectation(decisions.Within(minutes(15)))))
}

fn kinds_of(w: World, id: Key) -> List(String) {
  memory.entries(w.db, id) |> list.map(fn(stored) { stored.kind })
}

fn kinds(w: World) -> List(String) {
  kinds_of(w, proposing.key_of(key))
}

fn notices(w: World) -> Int {
  list.count(memory.notices(w.db), fn(notice) { notice.occurrence == key })
}

fn wake_times(w: World) -> List(Timestamp) {
  memory.wakes(w.db)
  |> list.filter(fn(wake) { wake.occurrence == key })
  |> list.map(fn(wake) { wake.at })
}

fn head(w: World) -> store.Head {
  let assert Ok(head) = list.key_find(memory.heads(w.db), proposing.key_of(key))
  head
}

fn invariants(w: World) -> Nil {
  world.invariants_hold(w, [testing.audit_record(desk())])
}

fn deliver(w: World) -> Int {
  world.deliver_due(w, [decisions.waker(desk())])
}

fn read(w: World) {
  world.in_tx(w, decisions.read_record(desk(), _, key: proposing.key_of(key)))
}

// -- S01: see fixtures/negative/build_an_expectation.gleam and ---------------
// -- build_an_attempt.gleam; the controls show the library way compiles. ------

pub fn s01_the_only_attempt_is_one_the_record_numbers_test() {
  let w = world.new()
  let a = open15(w)
  assert decisions.attempt_number(a) == 1
  assert decisions.attempt_due(a) == t(minutes(15))
}

// -- S02 -----------------------------------------------------------------------

pub fn s02_within_is_counted_from_the_store_clock_test() {
  let w = world.new()
  world.at(w, minutes(5))
  let a = open15(w)
  assert decisions.attempt_due(a) == t(minutes(20))
  assert head(w).due == Some(t(minutes(20)))
  assert wake_times(w) == [t(minutes(20))]
  invariants(w)
}

/// The clock is read after the key's lock: a store whose clock moves on
/// five minutes while the key is loaded resolves `Within(15m)` from the
/// later time.
pub fn s02_within_is_resolved_after_the_keys_lock_test() {
  let w = world.new()
  let base = memory.port()
  let moving =
    store.Port(..base, load: fn(tx, id) {
      let loaded = base.load(tx, id)
      world.at(w, minutes(5))
      loaded
    })
  let moved =
    decisions.desk(
      point(),
      drives: fn(_) {
        Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
          Ok(Nil)
        })
      },
      under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("support"))) },
      over: moving,
    )
  let assert Ok(Open(a)) =
    world.in_tx(w, decisions.expect(
      moved,
      _,
      key: proposing.key_of(key),
      expectation: expectation(decisions.Within(minutes(15))),
    ))
  assert decisions.attempt_due(a) == t(minutes(20))
}

pub fn s02_a_redelivered_expect_writes_nothing_test() {
  let w = world.new()
  let _ = open15(w)
  world.at(w, minutes(1))
  // The same `Within(15m)` resolves one minute later: later, so ignored.
  let again = opened(expect(w, expectation(decisions.Within(minutes(15)))))
  assert decisions.attempt_due(again) == t(minutes(15))
  assert kinds(w) == ["expected"]
  assert wake_times(w) == [t(minutes(15))]
}

/// A later deadline is ignored silently: `Ok(Open)` with the earlier
/// deadline, nothing written, no refusal telling the caller.
pub fn s02_a_later_deadline_is_ignored_silently_test() {
  let w = world.new()
  let _ = open15(w)
  let later = opened(expect(w, expectation(decisions.At(t(duration.hours(5))))))
  assert decisions.attempt_due(later) == t(minutes(15))
  assert kinds(w) == ["expected"]
}

// -- S03 -----------------------------------------------------------------------

fn ends_at_once(by: decisions.Deadline) {
  let w = world.new()
  world.at(w, minutes(10))
  // The receiving transaction writes its own row beside the expectation and
  // commits.
  let assert Ok(Ended(DeadlinePassed)) =
    world.in_tx(w, fn(tx) {
      world.push(tx, "received", "m1")
      decisions.expect(
        desk(),
        tx,
        key: proposing.key_of(key),
        expectation: expectation(by),
      )
    })
  assert world.all(w.db, "received") == ["m1"]
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  assert wake_times(w) == []
  assert store.status_name(head(w).status) == "expired"
  invariants(w)
}

pub fn s03_a_past_instant_ends_at_once_test() {
  ends_at_once(decisions.At(world.t0()))
}

pub fn s03_a_negative_span_ends_at_once_test() {
  ends_at_once(decisions.Within(duration.seconds(-30)))
}

pub fn s03_a_zero_span_ends_at_once_test() {
  ends_at_once(decisions.Within(duration.seconds(0)))
}

pub fn s03_redelivered_after_ending_writes_nothing_test() {
  let w = world.new()
  let assert Ok(Ended(DeadlinePassed)) =
    expect(w, expectation(decisions.Within(duration.seconds(0))))
  let assert Ok(Ended(DeadlinePassed)) =
    expect(w, expectation(decisions.Within(duration.seconds(0))))
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

// -- S04 -----------------------------------------------------------------------

pub fn s04_a_century_is_one_wake_up_far_out_test() {
  let w = world.new()
  let century = duration.hours(24 * 36_525)
  let a = opened(expect(w, expectation(decisions.Within(century))))
  assert decisions.attempt_due(a) == t(century)
  assert wake_times(w) == [t(century)]
  invariants(w)
}

fn year_10000() -> Timestamp {
  timestamp.from_unix_seconds(253_402_300_800)
}

pub fn s04_past_the_year_9999_is_refused_test() {
  let w = world.new()
  assert expect(w, expectation(decisions.At(year_10000())))
    == Error(decisions.BadDeadline)
  assert expect(
      w,
      expectation(decisions.Within(duration.hours(24 * 365 * 9000))),
    )
    == Error(decisions.BadDeadline)
  assert kinds(w) == []
  assert memory.heads(w.db) == []
  assert decisions.disposition(decisions.BadDeadline) == decisions.Final
}

/// B1: a `decided_by` past the year 9999 is refused like a
/// `recommend_by` there, and nothing is written.
pub fn s04_a_decided_by_past_the_year_9999_is_refused_test() {
  let w = world.new()
  let far = timestamp.from_unix_seconds(400_000_000_000)
  let e =
    expectation(decisions.Within(minutes(15)))
    |> decisions.decided_by(at: far)
  assert expect(w, e) == Error(decisions.BadDeadline)
  assert kinds(w) == []
  assert memory.heads(w.db) == []
  assert wake_times(w) == []
}

/// A refusal for the deadline wins over the key's standing: a key that
/// already ended answers `BadDeadline`, not `Ended`.
pub fn s04_a_bad_deadline_on_an_ended_key_is_refused_not_ended_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(_)) = abandon(w, "moot")
  assert expect(w, expectation(decisions.At(year_10000())))
    == Error(decisions.BadDeadline)
}

// -- S05 -----------------------------------------------------------------------

pub fn s05_an_earlier_decided_by_clamps_recommend_by_test() {
  let w = world.new()
  let e =
    expectation(decisions.Within(duration.hours(4)))
    |> decisions.decided_by(at: t(minutes(30)))
  let a = opened(expect(w, e))
  assert decisions.attempt_due(a) == t(minutes(30))
  assert head(w).due == Some(t(minutes(30)))
  assert wake_times(w) == [t(minutes(30))]
  // Both deadlines are stored, each in its own member.
  let assert [stored] = memory.entries(w.db, proposing.key_of(key))
  assert string.contains(stored.event, "\"recommend_by\"")
  assert string.contains(stored.event, "\"decide_by\"")
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.recommend_by == t(minutes(30))
  assert pending.decide_by == Some(t(minutes(30)))
}

// -- S06 -----------------------------------------------------------------------

fn split(w: World, desk_point) {
  let d = desk_for(desk_point)
  let e =
    expectation(decisions.Within(minutes(15)))
    |> decisions.decided_by(at: t(duration.hours(4)))
  let assert Ok(Open(a)) =
    world.in_tx(w, decisions.expect(
      d,
      _,
      key: proposing.key_of(key),
      expectation: e,
    ))
  world.at(w, minutes(14))
  #(d, a)
}

pub fn s06_recommend_by_does_not_bound_the_decision_test() {
  let w = world.new()
  let #(d, a) = split(w, point())
  let assert Ok(Recommended(occ)) =
    world.in_tx(w, decisions.settle(
      d,
      _,
      attempt: a,
      with: Recommend(proposing.bare(proposal())),
    ))
  assert occ.valid_until == Some(t(duration.hours(4)))
  // At 15 minutes the expectation's deadline passes; the occurrence lives.
  world.at(w, minutes(16))
  assert world.deliver_due(w, [decisions.waker(d)]) == 0
  let assert Ok(decisions.Begun(now)) =
    world.in_tx(w, decisions.read_record(d, _, key: proposing.key_of(key)))
  let assert occurrence.Awaiting(_) = now.status
  assert wake_times(w) == [t(duration.hours(4))]
  // At 4 hours it expires.
  world.at(w, duration.hours(4))
  assert world.deliver_due(w, [decisions.waker(d)]) == 1
  let assert Ok(decisions.Begun(later)) =
    world.in_tx(w, decisions.read_record(d, _, key: proposing.key_of(key)))
  assert later.status == occurrence.Expired(DeadlinePassed)
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn s06_the_point_validity_counts_from_the_recommendation_test() {
  let w = world.new()
  let #(d, a) = split(w, point() |> decisions.valid_for(duration.hours(1)))
  let assert Ok(Recommended(occ)) =
    world.in_tx(w, decisions.settle(
      d,
      _,
      attempt: a,
      with: Recommend(proposing.bare(proposal())),
    ))
  assert occ.valid_until == Some(t(minutes(74)))
}

pub fn s06_the_proposal_deadline_counts_when_earliest_test() {
  let w = world.new()
  let #(d, a) = split(w, point() |> decisions.valid_for(duration.hours(3)))
  let p = proposal() |> proposing.valid_until(at: t(duration.hours(2)))
  let assert Ok(Recommended(occ)) =
    world.in_tx(w, decisions.settle(
      d,
      _,
      attempt: a,
      with: Recommend(proposing.bare(p)),
    ))
  assert occ.valid_until == Some(t(duration.hours(2)))
}

pub fn s06_without_decided_by_the_decision_is_unbounded_test() {
  let w = world.new()
  let a = open15(w)
  world.at(w, minutes(14))
  let assert Ok(Recommended(occ)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  assert occ.valid_until == None
}

// -- S07 -----------------------------------------------------------------------

pub fn s07_an_earlier_recommend_by_appends_and_moves_the_wake_up_test() {
  let w = world.new()
  let _ = open15(w)
  let a = opened(expect(w, expectation(decisions.Within(minutes(10)))))
  assert decisions.attempt_due(a) == t(minutes(10))
  assert kinds(w) == ["expected", "expected"]
  assert wake_times(w) == [t(minutes(10))]
  assert head(w).due == Some(t(minutes(10)))
  invariants(w)
}

pub fn s07_an_earlier_decided_by_appends_test() {
  let w = world.new()
  let e = fn(at) {
    expectation(decisions.Within(minutes(15)))
    |> decisions.decided_by(at: t(at))
  }
  let _ = opened(expect(w, e(duration.hours(4))))
  let _ = opened(expect(w, e(duration.hours(2))))
  assert kinds(w) == ["expected", "expected"]
  // The wake-up stays at recommend_by.
  assert wake_times(w) == [t(minutes(15))]
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.decide_by == Some(t(duration.hours(2)))
  // A later decided_by writes nothing.
  let _ = opened(expect(w, e(duration.hours(3))))
  assert kinds(w) == ["expected", "expected"]
}

/// While the key is open another trigger or another subject is refused:
/// one key is one trigger about one subject.
pub fn s07_another_trigger_or_subject_on_an_open_key_is_refused_test() {
  let w = world.new()
  let _ = open15(w)
  let other_trigger =
    decisions.expectation(
      trigger: Trigger("message", "m2"),
      about: ana,
      recommend_by: decisions.Within(minutes(15)),
      tries: proposing.tries(20),
    )
  let other_subject =
    decisions.expectation(
      trigger: m1,
      about: bob,
      recommend_by: decisions.Within(minutes(15)),
      tries: proposing.tries(20),
    )
  assert expect(w, other_trigger)
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert expect(w, other_subject)
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert decisions.disposition(decisions.ExpectedOtherwise(m1, ana))
    == decisions.Final
  assert kinds(w) == ["expected"]
}

pub fn s07_on_a_recommended_key_the_subject_decides_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Recommended(_)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  let written = kinds(w)
  let assert Ok(Recommended(_)) =
    expect(w, expectation(decisions.Within(minutes(15))))
  // Another trigger about the same subject finds the occurrence too.
  let assert Ok(Recommended(_)) =
    expect(
      w,
      decisions.expectation(
        trigger: Trigger("message", "m9"),
        about: ana,
        recommend_by: decisions.Within(minutes(1)),
        tries: proposing.tries(20),
      ),
    )
  assert expect(
      w,
      decisions.expectation(
        trigger: m1,
        about: bob,
        recommend_by: decisions.Within(minutes(15)),
        tries: proposing.tries(20),
      ),
    )
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert kinds(w) == written
}

pub fn s07_on_an_ended_key_it_answers_ended_and_writes_nothing_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(ending.Abandoned("moot"))) = abandon(w, "moot")
  let assert Ok(Ended(ending.Abandoned("moot"))) =
    expect(w, expectation(decisions.Within(minutes(1))))
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

/// The most informative true answer comes first: an ended key answers how
/// it ended whatever the trigger, also one that lapsed by time and whose
/// expiry was not written yet; another subject is refused in every state.
pub fn s07_another_trigger_on_an_ended_key_answers_the_ending_test() {
  let other_trigger =
    decisions.expectation(
      trigger: Trigger("message", "m2"),
      about: ana,
      recommend_by: decisions.Within(minutes(1)),
      tries: proposing.tries(20),
    )
  let other_subject =
    decisions.expectation(
      trigger: m1,
      about: bob,
      recommend_by: decisions.Within(minutes(1)),
      tries: proposing.tries(20),
    )
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(_)) = abandon(w, "moot")
  assert expect(w, other_trigger) == Ok(Ended(ending.Abandoned("moot")))
  assert expect(w, other_subject)
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert kinds(w) == ["expected", "expired"]
  // Lapsed, its expiry not written: the expiry is written, with its notice.
  let w = world.new()
  let _ = open15(w)
  world.at(w, minutes(20))
  assert expect(w, other_subject)
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert kinds(w) == ["expected"]
  assert expect(w, other_trigger) == Ok(Ended(DeadlinePassed))
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

// -- S08 -----------------------------------------------------------------------

pub fn s08_fail_fail_recommend_test() {
  let w = world.new()
  let a1 = open15(w)
  let a2 = opened(settle(w, a1, failed()))
  assert decisions.attempt_number(a2) == 2
  let a3 = opened(settle(w, a2, failed()))
  assert decisions.attempt_number(a3) == 3
  let assert Ok(Recommended(occ)) =
    settle(w, a3, Recommend(proposing.bare(proposal())))
  assert list.length(occ.attempts) == 2
  let assert ["expected", "attempt_failed", "attempt_failed", "recommended", ..] =
    kinds(w)
  invariants(w)
}

pub fn s08_the_same_attempt_settled_again_writes_nothing_test() {
  let w = world.new()
  let a1 = open15(w)
  let _ = opened(settle(w, a1, failed()))
  let again = opened(settle(w, a1, failed()))
  assert decisions.attempt_number(again) == 2
  assert kinds(w) == ["expected", "attempt_failed"]
}

pub fn s08_an_old_attempt_after_a_newer_failure_answers_open_next_test() {
  let w = world.new()
  let a1 = open15(w)
  let a2 = opened(settle(w, a1, failed()))
  let _ = opened(settle(w, a2, failed()))
  let next = opened(settle(w, a1, failed()))
  assert decisions.attempt_number(next) == 3
  assert kinds(w) == ["expected", "attempt_failed", "attempt_failed"]
  // A good output from the old try is still taken.
  let assert Ok(Recommended(_)) =
    settle(w, a1, Recommend(proposing.bare(proposal())))
}

pub fn s08_after_recommendation_a_settle_writes_nothing_test() {
  let w = world.new()
  let a1 = open15(w)
  let assert Ok(Recommended(_)) =
    settle(w, a1, Recommend(proposing.bare(proposal())))
  let written = kinds(w)
  let assert Ok(Recommended(_)) = settle(w, a1, failed())
  let assert Ok(Recommended(_)) = settle(w, a1, gave_up())
  let assert Ok(Recommended(_)) =
    settle(w, a1, Recommend(proposing.bare(proposal())))
  assert kinds(w) == written
}

// -- S09 -----------------------------------------------------------------------

fn two_holders(w: World) -> #(Attempt, Attempt) {
  let _ = open15(w)
  let a = opened(attempt(w))
  let b = opened(attempt(w))
  assert decisions.attempt_number(a) == decisions.attempt_number(b)
  #(a, b)
}

pub fn s09_failed_then_recommend_keeps_the_output_test() {
  let w = world.new()
  let #(a, b) = two_holders(w)
  let _ = opened(settle(w, a, failed()))
  let assert Ok(Recommended(_)) =
    settle(w, b, Recommend(proposing.bare(proposal())))
  let assert ["expected", "attempt_failed", "recommended", ..] = kinds(w)
}

pub fn s09_recommend_then_failed_writes_nothing_more_test() {
  let w = world.new()
  let #(a, b) = two_holders(w)
  let assert Ok(Recommended(_)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  let written = kinds(w)
  let assert Ok(Recommended(_)) = settle(w, b, failed())
  assert kinds(w) == written
}

pub fn s09_failed_then_failed_records_one_test() {
  let w = world.new()
  let #(a, b) = two_holders(w)
  let _ = opened(settle(w, a, failed()))
  let next = opened(settle(w, b, failed()))
  assert decisions.attempt_number(next) == 2
  assert kinds(w) == ["expected", "attempt_failed"]
}

pub fn s09_recommend_then_recommend_keeps_the_first_test() {
  let w = world.new()
  let #(a, b) = two_holders(w)
  let assert Ok(Recommended(first)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  let other =
    proposing.proposal(
      trigger: m1,
      about: ana,
      context: Manifest([], "r"),
      recommending: Recommendation(
        "Other",
        Agent("reply", "1"),
        RuleFired("r"),
        [],
        vocabulary.no_reads,
      ),
    )
  let assert Ok(Recommended(second)) =
    settle(w, b, Recommend(proposing.bare(other)))
  assert second.recommendation.output == first.recommendation.output
}

/// B2: two holders of number n; one gives up, the other then
/// has a good output. The output is kept on the record after the give-up,
/// as a late recommendation that starts `Expired(GaveUp)`: never shown,
/// decided or released, and no second notice.
pub fn s09_gave_up_beside_a_good_output_keeps_it_late_test() {
  let w = world.new()
  let #(a, b) = two_holders(w)
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
  assert notices(w) == 1
  let assert Ok(Recommended(occ)) =
    settle(w, b, Recommend(proposing.bare(proposal())))
  assert occ.status == occurrence.Expired(ending.GaveUp(gave_up_failure()))
  assert kinds(w) == ["expected", "attempt_failed", "expired", "recommended"]
  assert notices(w) == 1
  invariants(w)
}

// -- S10 -----------------------------------------------------------------------

pub fn s10_a_rolled_back_settle_keeps_the_number_test() {
  let w = world.new()
  let _ = open15(w)
  // The try ran in a transaction that returned an error, which rolls back
  // what settle wrote. A worker that dies is the adapters' to test.
  let assert Error(lost) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Open(a)) =
        decisions.attempt(desk(), tx, key: proposing.key_of(key))
      let assert Ok(Open(_)) =
        decisions.settle(desk(), tx, attempt: a, with: failed())
      Error(a)
    })
  assert decisions.attempt_number(lost) == 1
  assert kinds(w) == ["expected"]
  let next = opened(attempt(w))
  assert decisions.attempt_number(next) == 1
  // The rolled-back holder's attempt is the same number and still settles.
  let after = opened(settle(w, lost, failed()))
  assert decisions.attempt_number(after) == 2
}

// -- S11 -----------------------------------------------------------------------

fn late_recommendation(deliver_first: Bool) {
  let w = world.new()
  let a = open15(w)
  world.at(w, minutes(20))
  case deliver_first {
    True -> {
      assert deliver(w) == 1
      Nil
    }
    False -> Nil
  }
  let assert Ok(Recommended(occ)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  assert occ.status == occurrence.Expired(DeadlinePassed)
  assert kinds(w) == ["expected", "expired", "recommended"]
  assert notices(w) == 1
  assert wake_times(w) == []
  invariants(w)
}

pub fn s11_a_late_recommendation_without_the_wake_up_test() {
  late_recommendation(False)
}

pub fn s11_a_late_recommendation_after_the_wake_up_test() {
  late_recommendation(True)
}

pub fn s11_a_late_failure_writes_the_expiry_once_test() {
  let w = world.new()
  let a = open15(w)
  world.at(w, minutes(20))
  let assert Ok(Ended(DeadlinePassed)) = settle(w, a, failed())
  assert kinds(w) == ["expected", "expired"]
  let assert Ok(Ended(DeadlinePassed)) = settle(w, a, failed())
  let assert Ok(Ended(DeadlinePassed)) = settle(w, a, gave_up())
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  invariants(w)
}

// -- S12 -----------------------------------------------------------------------

pub fn s12_a_lost_wake_up_is_made_good_by_attempt_test() {
  let w = world.new()
  let _ = open15(w)
  world.at(w, minutes(20))
  // The job queue loses the wake-up.
  let assert [_] = memory.take_due(w.db)
  let assert Ok(Ended(DeadlinePassed)) = attempt(w)
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  let assert Ok(Ended(DeadlinePassed)) = attempt(w)
  assert kinds(w) == ["expected", "expired"]
  assert world.in_tx(w, decisions.wake(
      desk(),
      _,
      occurrence: proposing.key_of(key),
    ))
    == Ok(decisions.NothingDue)
  assert notices(w) == 1
  invariants(w)
}

// -- S13 -----------------------------------------------------------------------

fn superseded_in_flight(outcome) {
  let w = world.new()
  let a = open15(w)
  let assert Ok(supersession) =
    world.in_tx(w, decisions.happened(desk(), _, "newer_message", about: ana))
  assert supersession.not_begun == [proposing.key_of(key)]
  let written = kinds(w)
  assert written == ["expected", "expired"]
  let assert Ok(Ended(Superseded("newer_message"))) = settle(w, a, outcome)
  assert kinds(w) == written
  assert notices(w) == 1
  invariants(w)
}

pub fn s13_superseded_in_flight_recommend_writes_nothing_test() {
  superseded_in_flight(Recommend(proposing.bare(proposal())))
}

pub fn s13_superseded_in_flight_failed_writes_nothing_test() {
  superseded_in_flight(failed())
}

pub fn s13_superseded_in_flight_gave_up_writes_nothing_test() {
  superseded_in_flight(gave_up())
}

// -- S14 -----------------------------------------------------------------------

pub fn s14_withdraw_admits_one_notice_and_ends_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Ended(ending.Abandoned("customer left"))) =
    abandon(w, "customer left")
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  assert wake_times(w) == []
  // Withdraw twice: the second writes nothing.
  let assert Ok(Ended(ending.Abandoned("customer left"))) =
    abandon(w, "another reason")
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  // settle(Recommend) after is kept, late: it starts expired with the
  // abandon as its cause, and no second notice.
  let assert Ok(Recommended(occ)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  assert occ.status == occurrence.Expired(ending.Abandoned("customer left"))
  // recommend_once after finds that occurrence and writes nothing.
  let assert Ok(again) =
    world.in_tx(w, proposing.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposal(),
    ))
  assert again.status == occ.status
  assert kinds(w) == ["expected", "expired", "recommended"]
  assert notices(w) == 1
  invariants(w)
}

/// A recommendation after an abandon comes from a try taken before it,
/// and is kept late; `recommend_once` on the ended key writes nothing.
pub fn s14_a_try_settled_after_an_abandon_is_kept_late_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Ended(_)) = abandon(w, "customer left")
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key: proposing.key_of(key),
      expectation: expectation(decisions.Within(minutes(15))),
      proposal: proposing.bare(proposal()),
    ))
    == Ok(decisions.OnceEnded(ending.Abandoned("customer left")))
  let assert Ok(Recommended(occ)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  assert occ.status == occurrence.Expired(ending.Abandoned("customer left"))
  assert kinds(w) == ["expected", "expired", "recommended"]
  assert notices(w) == 1
  invariants(w)
}

pub fn s14_withdraw_on_a_recommended_key_answers_recommended_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Recommended(_)) =
    settle(w, a, Recommend(proposing.bare(proposal())))
  let written = kinds(w)
  let assert Ok(Recommended(_)) = abandon(w, "moot")
  assert kinds(w) == written
}

pub fn s14_withdraw_on_an_empty_key_is_not_expected_test() {
  let w = world.new()
  assert abandon(w, "moot") == Error(decisions.NotExpected)
  assert kinds(w) == []
}

pub fn s14_withdraw_on_a_lapsed_key_lapses_instead_test() {
  let w = world.new()
  let _ = open15(w)
  world.at(w, minutes(20))
  let assert Ok(Ended(DeadlinePassed)) = abandon(w, "moot")
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

pub fn s14_settle_failed_then_withdraw_test() {
  let w = world.new()
  let a = open15(w)
  let _ = opened(settle(w, a, failed()))
  let assert Ok(Ended(ending.Abandoned("moot"))) = abandon(w, "moot")
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert list.length(pending.attempts) == 1
}

pub fn s14_withdraw_then_settle_failed_writes_nothing_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Ended(_)) = abandon(w, "moot")
  let assert Ok(Ended(ending.Abandoned("moot"))) = settle(w, a, failed())
  assert kinds(w) == ["expected", "expired"]
}

pub fn s14_withdraw_in_a_transaction_that_rolls_back_leaves_it_open_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Error(Nil) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Ended(_)) =
        decisions.abandon(
          desk(),
          tx,
          key: proposing.key_of(key),
          reason: "moot",
        )
      Error(Nil)
    })
  assert notices(w) == 0
  let assert Ok(Open(_)) = attempt(w)
}

// -- S15 -----------------------------------------------------------------------

pub fn s15_gave_up_records_and_ends_in_one_write_test() {
  let w = world.new()
  let a1 = open15(w)
  let a2 = opened(settle(w, a1, failed()))
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a2, gave_up())
  assert kinds(w) == ["expected", "attempt_failed", "attempt_failed", "expired"]
  let assert [_, _, third, fourth] = memory.entries(w.db, proposing.key_of(key))
  // One write: the failure and the ending carry the same instant.
  assert third.at == fourth.at
  assert notices(w) == 1
  assert wake_times(w) == []
  invariants(w)
}

/// a stale give-up records no attempt (its number was already
/// recorded) but still ends the key `GaveUp`, with one notice.
pub fn s15_a_stale_gave_up_ends_without_an_attempt_test() {
  let w = world.new()
  let a1 = open15(w)
  let _ = opened(settle(w, a1, failed()))
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a1, gave_up())
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  assert notices(w) == 1
  invariants(w)
}

/// a give-up is its own cause, told apart from an application's
/// abandon whatever reason that gives.
pub fn s15_a_give_up_is_told_apart_from_an_abandon_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(by_app)) = abandon(w, "gave up after attempt 1")
  let w2 = world.new()
  let a = open15(w2)
  let assert Ok(Ended(by_settle)) = settle(w2, a, gave_up())
  assert by_app == ending.Abandoned("gave up after attempt 1")
  assert by_settle == ending.GaveUp(gave_up_failure())
}

// -- S16 -----------------------------------------------------------------------

pub fn s16_attempt_on_an_empty_key_is_not_expected_test() {
  let w = world.new()
  assert attempt(w) == Error(decisions.NotExpected)
  assert decisions.disposition(decisions.NotExpected) == decisions.Retry
  assert kinds(w) == []
}

pub fn s16_settle_before_expect_committed_is_not_expected_test() {
  let w = world.new()
  // The receiving transaction hands the attempt to a worker, then rolls
  // back: the worker settles a key nothing expects.
  let assert Error(a) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Open(a)) =
        decisions.expect(
          desk(),
          tx,
          key: proposing.key_of(key),
          expectation: expectation(decisions.Within(minutes(15))),
        )
      Error(a)
    })
  assert settle(w, a, Recommend(proposing.bare(proposal())))
    == Error(decisions.NotExpected)
  assert settle(w, a, failed()) == Error(decisions.NotExpected)
  assert settle(w, a, gave_up()) == Error(decisions.NotExpected)
  assert kinds(w) == []
}

// -- S17 -----------------------------------------------------------------------

fn other_desk() {
  desk_for(decisions.point("exp.other", wire.text()))
}

pub fn s17_an_attempt_settled_at_another_points_desk_test() {
  let w = world.new()
  let a = open15(w)
  assert world.in_tx(w, decisions.settle(
      other_desk(),
      _,
      attempt: a,
      with: Recommend(proposing.bare(proposal())),
    ))
    == Error(decisions.UnknownOccurrence)
  assert world.in_tx(w, decisions.settle(
      other_desk(),
      _,
      attempt: a,
      with: failed(),
    ))
    == Error(decisions.UnknownOccurrence)
  assert kinds(w) == ["expected"]
}

pub fn s17_another_points_desk_cannot_touch_the_key_test() {
  let w = world.new()
  let _ = open15(w)
  let taken = Error(decisions.KeyTaken(point: "exp.reply"))
  assert world.in_tx(w, decisions.attempt(
      other_desk(),
      _,
      key: proposing.key_of(key),
    ))
    == taken
  assert world.in_tx(w, decisions.abandon(
      other_desk(),
      _,
      key: proposing.key_of(key),
      reason: "x",
    ))
    == taken
  assert world.in_tx(w, decisions.expect(
      other_desk(),
      _,
      key: proposing.key_of(key),
      expectation: expectation(decisions.Within(minutes(15))),
    ))
    == taken
  assert world.in_tx(w, decisions.recommend_once(
      other_desk(),
      _,
      key: proposing.key_of(key),
      expectation: expectation(decisions.Within(minutes(15))),
      proposal: proposing.bare(proposal()),
    ))
    == Error(decisions.KeyTaken(point: "exp.reply"))
  // `take` on another point's key not begun: `a_hand_over_key_is_not_the_
  // application_s_to_expect_test` in uc22.
  assert kinds(w) == ["expected"]
}

// -- Found beside the catalogue -------------------------------------------------------

// An expectation without a deadline has compile-negative fixtures under
// fixtures/negative.

/// An attempt carries the due time of when it was made. After an earlier
/// `expect`, a holder's `attempt_due` is stale (later than the record's);
/// `settle` checks the record, so nothing wrong is written, but a worker
/// that budgets by `attempt_due` runs past the real deadline. Pinned.
pub fn s07_an_attempts_due_time_goes_stale_after_an_earlier_expect_test() {
  let w = world.new()
  let a = open15(w)
  let _ = opened(expect(w, expectation(decisions.Within(minutes(5)))))
  assert decisions.attempt_due(a) == t(minutes(15))
  world.at(w, minutes(10))
  let assert Ok(Ended(DeadlinePassed)) = settle(w, a, failed())
}

// -- One door for an expected key --------------------------------------------------

/// `recommend_once` on a key that has an expectation is that expectation's
/// redelivery: about another subject it is refused `ExpectedOtherwise` and
/// writes nothing, so it cannot take the key from the expectation's own
/// redelivery; on an ended key it writes nothing.
pub fn recommend_once_on_an_expected_key_is_its_redelivery_test() {
  let w = world.new()
  let _ = open15(w)
  let about_bob =
    proposing.proposal(
      trigger: m1,
      about: bob,
      context: Manifest([], "r"),
      recommending: Recommendation(
        "Olá",
        Agent("reply", "1"),
        RuleFired("r"),
        [],
        vocabulary.no_reads,
      ),
    )
  assert world.in_tx(w, proposing.recommend_once(
      desk(),
      _,
      key:,
      proposal: about_bob,
    ))
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert kinds(w) == ["expected"]
  // The expectation's own redelivery still finds it open.
  let assert Ok(Open(_)) = expect(w, expectation(decisions.Within(minutes(15))))
  // Ended or recommended, the key still has an expectation.
  let _ = abandon(w, "moot")
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key: proposing.key_of(key),
      expectation: expectation(decisions.Within(minutes(15))),
      proposal: proposing.bare(proposal()),
    ))
    == Ok(decisions.OnceEnded(ending.Abandoned("moot")))
}

/// An entry is stamped when the desk wrote it, also an expiry written late
/// because no wake-up came: the record says when the expectation lapsed in
/// `recommend_by`, and when the desk noticed in the entry. Coverage and the
/// settlement notice do not read the entry's time.
pub fn a_lazily_written_expiry_is_stamped_when_it_was_written_test() {
  let w = world.new()
  let _ = open15(w)
  world.at(w, duration.hours(5))
  let assert Ok(Ended(DeadlinePassed)) = attempt(w)
  let assert [_, expired] = memory.entries(w.db, proposing.key_of(key))
  assert expired.kind == "expired"
  assert expired.at == t(duration.hours(5))
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.recommend_by == t(minutes(15))
  assert pending.ended == Some(DeadlinePassed)
  assert notices(w) == 1
}

/// `decided_by` given twice keeps the earlier instant: a deadline only
/// moves earlier.
pub fn decided_by_twice_keeps_the_earlier_instant_test() {
  let w = world.new()
  let e =
    expectation(decisions.Within(duration.hours(5)))
    |> decisions.decided_by(at: t(duration.hours(2)))
    |> decisions.decided_by(at: t(duration.hours(4)))
  let _ = opened(expect(w, e))
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.decide_by == Some(t(duration.hours(2)))
  assert pending.recommend_by == t(duration.hours(2))
}
