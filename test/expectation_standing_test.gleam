//// Evidence for the expectation verbs (`expect`,
//// `attempt`, `settle`, `withdraw_expectation`), scenarios S01-S18 of
//// ADR 0094. Each test name starts with its scenario id. The settle rule
//// table is checked cell by cell in expectation_rule_table_test, and what
//// it could break in expectation_late_test.

import decisions.{
  type Attempt, type Standing, Ended, Failed, Gated, GaveUp, Open, Recommend,
  Recommended,
}
import decisions/ending.{DeadlinePassed, Superseded}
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
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import support/policies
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
  decisions.proposal(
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
  decisions.expectation(trigger: m1, about: ana, recommend_by: by)
}

fn expect(w: World, e) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.expect(desk(), _, key:, expectation: e))
}

fn attempt(w: World) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.attempt(desk(), _, key:))
}

fn settle(
  w: World,
  a: Attempt,
  outcome,
) -> Result(Standing(String), decisions.Refusal) {
  world.in_tx(w, decisions.settle(desk(), _, attempt: a, with: outcome))
}

fn withdraw(w: World, reason: String) {
  world.in_tx(w, decisions.withdraw_expectation(desk(), _, key:, reason:))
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

fn kinds_of(w: World, id: String) -> List(String) {
  memory.entries(w.db, id) |> list.map(fn(stored) { stored.kind })
}

fn kinds(w: World) -> List(String) {
  kinds_of(w, key)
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
  let assert Ok(head) = list.key_find(memory.heads(w.db), key)
  head
}

fn invariants(w: World) -> Nil {
  world.invariants_hold(w, [testing.audit_record(desk())])
}

fn deliver(w: World) -> Int {
  world.deliver_due(w, [decisions.waker(desk())])
}

fn read(w: World) {
  world.in_tx(w, decisions.read_record(desk(), _, key:))
}

// -- S01: see fixtures/negative/build_an_expectation.gleam and ---------------
// -- build_an_attempt.gleam; the controls show the library way compiles. ------

pub fn s01_the_only_attempt_is_one_the_record_numbers_test() {
  let w = world.new()
  let a = open15(w)
  assert decisions.attempt_number(a) == 1
  assert decisions.attempt_due(a) == Some(t(minutes(15)))
}

// -- S02 -----------------------------------------------------------------------

pub fn s02_within_is_counted_from_the_store_clock_test() {
  let w = world.new()
  world.at(w, minutes(5))
  let a = open15(w)
  assert decisions.attempt_due(a) == Some(t(minutes(20)))
  assert head(w).due == Some(t(minutes(20)))
  assert wake_times(w) == [t(minutes(20))]
  invariants(w)
}

/// The clock is read after the key's lock: a port that logs its calls
/// shows `load` of the key before `now`.
pub fn s02_within_is_resolved_after_the_keys_lock_test() {
  let w = world.new()
  let base = memory.port()
  let logging =
    store.Port(
      ..base,
      load: fn(tx, id) {
        world.push(tx, "calls", "load:" <> id)
        base.load(tx, id)
      },
      now: fn(tx) {
        world.push(tx, "calls", "now")
        base.now(tx)
      },
    )
  let logged =
    decisions.desk(
      point(),
      drives: fn(_) {
        Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
          Ok(Nil)
        })
      },
      under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("support"))) },
      over: logging,
    )
  let assert Ok(Open(_)) =
    world.in_tx(w, decisions.expect(
      logged,
      _,
      key:,
      expectation: expectation(decisions.Within(minutes(15))),
    ))
  assert world.all(w.db, "calls") == ["load:" <> key, "now"]
}

pub fn s02_a_redelivered_expect_writes_nothing_test() {
  let w = world.new()
  let _ = open15(w)
  world.at(w, minutes(1))
  // The same `Within(15m)` resolves one minute later: later, so ignored.
  let again = opened(expect(w, expectation(decisions.Within(minutes(15)))))
  assert decisions.attempt_due(again) == Some(t(minutes(15)))
  assert kinds(w) == ["expected"]
  assert wake_times(w) == [t(minutes(15))]
}

/// A later deadline is ignored silently: `Ok(Open)` with the earlier
/// deadline, nothing written, no refusal telling the caller.
pub fn s02_a_later_deadline_is_ignored_silently_test() {
  let w = world.new()
  let _ = open15(w)
  let later = opened(expect(w, expectation(decisions.At(t(duration.hours(5))))))
  assert decisions.attempt_due(later) == Some(t(minutes(15)))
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
      decisions.expect(desk(), tx, key:, expectation: expectation(by))
    })
  assert world.all(w.db, "received") == ["m1"]
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  assert wake_times(w) == []
  assert head(w).status == store.Expired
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
  assert decisions.attempt_due(a) == Some(t(century))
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
  let assert Ok(Ended(_)) = withdraw(w, "moot")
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
  assert decisions.attempt_due(a) == Some(t(minutes(30)))
  assert head(w).due == Some(t(minutes(30)))
  assert wake_times(w) == [t(minutes(30))]
  // Stored as 0.5.0 stored it: no `decide_by`, so it means both.
  let assert [stored] = memory.entries(w.db, key)
  assert !string.contains(stored.event, "decide_by")
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.recommend_by == Some(t(minutes(30)))
  assert pending.decide_by == Some(t(minutes(30)))
}

// -- S06 -----------------------------------------------------------------------

fn split(w: World, desk_point) {
  let d = desk_for(desk_point)
  let e =
    expectation(decisions.Within(minutes(15)))
    |> decisions.decided_by(at: t(duration.hours(4)))
  let assert Ok(Open(a)) =
    world.in_tx(w, decisions.expect(d, _, key:, expectation: e))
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
      with: Recommend(proposal()),
    ))
  assert occ.valid_until == Some(t(duration.hours(4)))
  // At 15 minutes the expectation's deadline passes; the occurrence lives.
  world.at(w, minutes(16))
  assert world.deliver_due(w, [decisions.waker(d)]) == 0
  let assert Ok(decisions.Begun(now)) =
    world.in_tx(w, decisions.read_record(d, _, key:))
  let assert occurrence.Awaiting(_) = now.status
  assert wake_times(w) == [t(duration.hours(4))]
  // At 4 hours it expires.
  world.at(w, duration.hours(4))
  assert world.deliver_due(w, [decisions.waker(d)]) == 1
  let assert Ok(decisions.Begun(later)) =
    world.in_tx(w, decisions.read_record(d, _, key:))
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
      with: Recommend(proposal()),
    ))
  assert occ.valid_until == Some(t(minutes(74)))
}

pub fn s06_the_proposal_deadline_counts_when_earliest_test() {
  let w = world.new()
  let #(d, a) = split(w, point() |> decisions.valid_for(duration.hours(3)))
  let p = proposal() |> decisions.valid_until(at: t(duration.hours(2)))
  let assert Ok(Recommended(occ)) =
    world.in_tx(w, decisions.settle(d, _, attempt: a, with: Recommend(p)))
  assert occ.valid_until == Some(t(duration.hours(2)))
}

pub fn s06_without_decided_by_the_decision_is_unbounded_test() {
  let w = world.new()
  let a = open15(w)
  world.at(w, minutes(14))
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
  assert occ.valid_until == None
}

pub fn s06_a_050_expected_entry_keeps_both_meanings_test() {
  let w = world.new()
  legacy(w, key, Some(t(minutes(15))), [
    #(0, "expected", expected_json(Some(wire.milliseconds(t(minutes(15)))))),
  ])
  world.at(w, minutes(14))
  let a = opened(attempt(w))
  assert decisions.attempt_due(a) == Some(t(minutes(15)))
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
  assert occ.valid_until == Some(t(minutes(15)))
}

// -- S07 -----------------------------------------------------------------------

pub fn s07_an_earlier_recommend_by_appends_and_moves_the_wake_up_test() {
  let w = world.new()
  let _ = open15(w)
  let a = opened(expect(w, expectation(decisions.Within(minutes(10)))))
  assert decisions.attempt_due(a) == Some(t(minutes(10)))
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
    )
  let other_subject =
    decisions.expectation(
      trigger: m1,
      about: bob,
      recommend_by: decisions.Within(minutes(15)),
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
  let assert Ok(Recommended(_)) = settle(w, a, Recommend(proposal()))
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
      ),
    )
  assert expect(
      w,
      decisions.expectation(
        trigger: m1,
        about: bob,
        recommend_by: decisions.Within(minutes(15)),
      ),
    )
    == Error(decisions.ExpectedOtherwise(trigger: m1, subject: ana))
  assert kinds(w) == written
}

pub fn s07_on_an_ended_key_it_answers_ended_and_writes_nothing_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(ending.Withdrawn("moot"))) = withdraw(w, "moot")
  let assert Ok(Ended(ending.Withdrawn("moot"))) =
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
    )
  let other_subject =
    decisions.expectation(
      trigger: m1,
      about: bob,
      recommend_by: decisions.Within(minutes(1)),
    )
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(_)) = withdraw(w, "moot")
  assert expect(w, other_trigger) == Ok(Ended(ending.Withdrawn("moot")))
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
  let assert Ok(Recommended(occ)) = settle(w, a3, Recommend(proposal()))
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
  let assert Ok(Recommended(_)) = settle(w, a1, Recommend(proposal()))
}

pub fn s08_after_recommendation_a_settle_writes_nothing_test() {
  let w = world.new()
  let a1 = open15(w)
  let assert Ok(Recommended(_)) = settle(w, a1, Recommend(proposal()))
  let written = kinds(w)
  let assert Ok(Recommended(_)) = settle(w, a1, failed())
  let assert Ok(Recommended(_)) = settle(w, a1, gave_up())
  let assert Ok(Recommended(_)) = settle(w, a1, Recommend(proposal()))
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
  let assert Ok(Recommended(_)) = settle(w, b, Recommend(proposal()))
  let assert ["expected", "attempt_failed", "recommended", ..] = kinds(w)
}

pub fn s09_recommend_then_failed_writes_nothing_more_test() {
  let w = world.new()
  let #(a, b) = two_holders(w)
  let assert Ok(Recommended(_)) = settle(w, a, Recommend(proposal()))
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
  let assert Ok(Recommended(first)) = settle(w, a, Recommend(proposal()))
  let other =
    decisions.proposal(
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
  let assert Ok(Recommended(second)) = settle(w, b, Recommend(other))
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
  let assert Ok(Recommended(occ)) = settle(w, b, Recommend(proposal()))
  assert occ.status == occurrence.Expired(ending.GaveUp(gave_up_failure()))
  assert kinds(w) == ["expected", "attempt_failed", "expired", "recommended"]
  assert notices(w) == 1
  invariants(w)
}

// -- S10 -----------------------------------------------------------------------

pub fn s10_a_crash_between_attempt_and_settle_keeps_the_number_test() {
  let w = world.new()
  let _ = open15(w)
  // The try ran in a transaction that crashed (rolled back) before settle
  // committed.
  let assert Error(lost) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Open(a)) = decisions.attempt(desk(), tx, key:)
      let assert Ok(Open(_)) =
        decisions.settle(desk(), tx, attempt: a, with: failed())
      Error(a)
    })
  assert decisions.attempt_number(lost) == 1
  assert kinds(w) == ["expected"]
  let next = opened(attempt(w))
  assert decisions.attempt_number(next) == 1
  // The crashed holder's attempt is the same number and still settles.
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
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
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
  assert world.in_tx(w, decisions.wake(desk(), _, occurrence: key))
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
  assert supersession.not_begun == [key]
  let written = kinds(w)
  assert written == ["expected", "expired"]
  let assert Ok(Ended(Superseded("newer_message"))) = settle(w, a, outcome)
  assert kinds(w) == written
  assert notices(w) == 1
  invariants(w)
}

pub fn s13_superseded_in_flight_recommend_writes_nothing_test() {
  superseded_in_flight(Recommend(proposal()))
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
  let assert Ok(Ended(ending.Withdrawn("customer left"))) =
    withdraw(w, "customer left")
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  assert wake_times(w) == []
  // Withdraw twice: the second writes nothing.
  let assert Ok(Ended(ending.Withdrawn("customer left"))) =
    withdraw(w, "another reason")
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  // settle(Recommend) after is kept, late: it starts expired with the
  // withdrawal as its cause, and no second notice.
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
  assert occ.status == occurrence.Expired(ending.Withdrawn("customer left"))
  // recommend_once after finds that occurrence and writes nothing.
  let assert Ok(again) =
    world.in_tx(w, decisions.recommend_once(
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

/// recommend_once on a withdrawn key follows settle's Recommend column: it
/// records the late recommendation, started expired.
/// A recommendation after a withdrawal comes from a try taken before it,
/// and is kept late; `recommend_once` is no door to an expected key.
pub fn s14_a_try_settled_after_a_withdrawal_is_kept_late_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Ended(_)) = withdraw(w, "customer left")
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposal(),
    ))
    == Error(decisions.KeyExpected)
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
  assert occ.status == occurrence.Expired(ending.Withdrawn("customer left"))
  assert kinds(w) == ["expected", "expired", "recommended"]
  assert notices(w) == 1
  invariants(w)
}

pub fn s14_withdraw_on_a_recommended_key_answers_recommended_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Recommended(_)) = settle(w, a, Recommend(proposal()))
  let written = kinds(w)
  let assert Ok(Recommended(_)) = withdraw(w, "moot")
  assert kinds(w) == written
}

pub fn s14_withdraw_on_an_empty_key_is_not_expected_test() {
  let w = world.new()
  assert withdraw(w, "moot") == Error(decisions.NotExpected)
  assert kinds(w) == []
}

pub fn s14_withdraw_on_a_lapsed_key_lapses_instead_test() {
  let w = world.new()
  let _ = open15(w)
  world.at(w, minutes(20))
  let assert Ok(Ended(DeadlinePassed)) = withdraw(w, "moot")
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

pub fn s14_settle_failed_then_withdraw_test() {
  let w = world.new()
  let a = open15(w)
  let _ = opened(settle(w, a, failed()))
  let assert Ok(Ended(ending.Withdrawn("moot"))) = withdraw(w, "moot")
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert list.length(pending.attempts) == 1
}

pub fn s14_withdraw_then_settle_failed_writes_nothing_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Ended(_)) = withdraw(w, "moot")
  let assert Ok(Ended(ending.Withdrawn("moot"))) = settle(w, a, failed())
  assert kinds(w) == ["expected", "expired"]
}

pub fn s14_withdraw_in_a_transaction_that_rolls_back_leaves_it_open_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Error(Nil) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Ended(_)) =
        decisions.withdraw_expectation(desk(), tx, key:, reason: "moot")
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
  let assert [_, _, third, fourth] = memory.entries(w.db, key)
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
/// withdrawal whatever reason that gives.
pub fn s15_a_give_up_is_told_apart_from_a_withdrawal_test() {
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(by_app)) = withdraw(w, "gave up after attempt 1")
  let w2 = world.new()
  let a = open15(w2)
  let assert Ok(Ended(by_settle)) = settle(w2, a, gave_up())
  assert by_app == ending.Withdrawn("gave up after attempt 1")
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
          key:,
          expectation: expectation(decisions.Within(minutes(15))),
        )
      Error(a)
    })
  assert settle(w, a, Recommend(proposal())) == Error(decisions.NotExpected)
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
      with: Recommend(proposal()),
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
  assert world.in_tx(w, decisions.attempt(other_desk(), _, key:)) == taken
  assert world.in_tx(w, decisions.withdraw_expectation(
      other_desk(),
      _,
      key:,
      reason: "x",
    ))
    == taken
  assert world.in_tx(w, decisions.expect(
      other_desk(),
      _,
      key:,
      expectation: expectation(decisions.Within(minutes(15))),
    ))
    == taken
  assert kinds(w) == ["expected"]
}

// -- S18: records written as 0.5.0 wrote them, through the port -------------------

fn subject_json(subject: Subject) {
  json.object([
    #("kind", json.string(subject.kind)),
    #("id", json.string(subject.id)),
  ])
}

fn names_json() {
  [
    #("point", json.string("exp.reply")),
    #(
      "trigger",
      json.object([
        #("kind", json.string("message")),
        #("id", json.string("m1")),
      ]),
    ),
    #("subject", subject_json(ana)),
  ]
}

fn expected_json(valid_until: Option(Int)) -> String {
  json.object(
    list.append(names_json(), case valid_until {
      Some(ms) -> [#("valid_until", json.int(ms))]
      None -> []
    }),
  )
  |> json.to_string
}

fn failed_json() -> String {
  // 0.5.0 wrote `reads`; one written before 0.4 has none.
  json.object(
    list.append(names_json(), [
      #(
        "failure",
        json.object([
          #("t", json.string("raised")),
          #("reason", json.string("x")),
        ]),
      ),
      #("evidence", json.preprocessed_array([])),
    ]),
  )
  |> json.to_string
}

const expired_deadline_json = "{\"cause\":{\"t\":\"deadline\"}}"

/// Append entries as 0.5.0 stored them, each at `t0 + minutes`, with a
/// head (its due time is not read by the verbs; `legacy_due` adds the
/// wake-up 0.5.0 scheduled).
fn legacy(
  w: World,
  id: String,
  due: Option(Timestamp),
  rows: List(#(Int, String, String)),
) -> Nil {
  let port = memory.port()
  let stored =
    list.index_map(rows, fn(row, index) {
      let #(at, kind, text) = row
      store.Stored(seq: index + 1, at: t(minutes(at)), kind:, event: text)
    })
  let ended = list.any(rows, fn(row) { row.1 == "expired" })
  world.commit(w.db, fn(tx) {
    let head =
      store.Head(
        point: "exp.reply",
        subject: ana,
        status: case ended {
          True -> store.Expired
          False -> store.Pending
        },
        awaiting: [],
        due: case ended {
          True -> None
          False -> due
        },
        arrived: world.t0(),
        approved: [],
        may_not_decide: [],
        review_pending: False,
        ended: None,
        attempts: 0,
        last_failure: None,
      )
    let assert Ok(Nil) = port.append(tx, id, head, stored)
    // 0.5.0 admitted the notice of a record that ended.
    case ended {
      True -> {
        let assert Ok(Nil) = port.settled(tx, "exp.reply", id)
        Nil
      }
      False -> Nil
    }
  })
}

/// The head and wake-up 0.5.0 kept for a record with a deadline.
fn legacy_due(w: World, id: String, at: Timestamp) -> Nil {
  world.commit(w.db, fn(tx) {
    let port = memory.port()
    let assert Ok(Nil) = port.schedule(tx, "exp.reply", id, [at])
    Nil
  })
}

pub fn s18_a_legacy_expectation_without_deadline_is_open_test() {
  let w = world.new()
  legacy(w, key, None, [#(0, "expected", expected_json(None))])
  let a = opened(attempt(w))
  assert decisions.attempt_number(a) == 1
  assert decisions.attempt_due(a) == None
  // A new expect with a deadline bounds it: earlier than none.
  let bounded = opened(expect(w, expectation(decisions.Within(minutes(15)))))
  assert decisions.attempt_due(bounded) == Some(t(minutes(15)))
  assert kinds(w) == ["expected", "expected"]
  assert wake_times(w) == [t(minutes(15))]
  // It then lapses by time, without the application.
  world.at(w, minutes(15))
  assert deliver(w) == 1
  let assert Ok(Ended(DeadlinePassed)) = attempt(w)
  assert notices(w) == 1
  invariants(w)
}

pub fn s18_a_legacy_expectation_with_a_deadline_is_open_test() {
  let w = world.new()
  let until = t(minutes(15))
  legacy(w, key, Some(until), [
    #(0, "expected", expected_json(Some(wire.milliseconds(until)))),
  ])
  legacy_due(w, key, until)
  let a = opened(attempt(w))
  assert decisions.attempt_due(a) == Some(until)
  let a2 = opened(settle(w, a, failed()))
  assert decisions.attempt_number(a2) == 2
  world.at(w, minutes(15))
  assert deliver(w) == 1
  let assert Ok(Ended(DeadlinePassed)) = attempt(w)
  invariants(w)
}

/// A record 0.5.0 left holding failed attempts and no expectation is not
/// expected: `attempt` and `withdraw_expectation` on it are refused
/// `NotExpected`, and write nothing. `expect` gives it an expectation with
/// a deadline, after which its tries are numbered after the attempts it
/// holds and it can end like any other; `recommend_once`, its old door,
/// still recommends it.
pub fn s18_legacy_attempts_without_expectation_are_not_expected_test() {
  let w = world.new()
  legacy(w, key, None, [
    #(0, "attempt_failed", failed_json()),
    #(1, "attempt_failed", failed_json()),
  ])
  world.at(w, minutes(2))
  assert attempt(w) == Error(decisions.NotExpected)
  assert withdraw(w, "moot") == Error(decisions.NotExpected)
  assert kinds(w) == ["attempt_failed", "attempt_failed"]
  let bounded = opened(expect(w, expectation(decisions.Within(minutes(15)))))
  assert decisions.attempt_number(bounded) == 3
  assert decisions.attempt_due(bounded) == Some(t(minutes(17)))
  let assert Ok(Ended(_)) = withdraw(w, "moot")
}

pub fn s18_a_legacy_lapsed_record_is_ended_test() {
  let w = world.new()
  legacy(w, key, None, [
    #(0, "expected", expected_json(Some(wire.milliseconds(t(minutes(15)))))),
    #(15, "expired", expired_deadline_json),
  ])
  world.at(w, minutes(20))
  let assert Ok(Ended(DeadlinePassed)) = attempt(w)
  let assert Ok(Ended(DeadlinePassed)) =
    expect(w, expectation(decisions.Within(minutes(15))))
  assert kinds(w) == ["expected", "expired"]
  // No try was held before it ended, so nothing can recommend it now.
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposal(),
    ))
    == Error(decisions.KeyExpected)
  assert kinds(w) == ["expected", "expired"]
  // No invariant check: the head 0.5.0 wrote holds no ending until a
  // write or the backfill gives it one.
}

/// A 0.5.0 node writes an attempt (its `record_failure`) onto a record the
/// new verbs made: the attempt counts in the numbering, and
/// `recommend_once` still works on the record, with its decided_by.
pub fn s18_a_050_attempt_on_a_new_record_counts_test() {
  let w = world.new()
  let e =
    expectation(decisions.Within(minutes(15)))
    |> decisions.decided_by(at: t(minutes(40)))
  let _ = opened(expect(w, e))
  let current = head(w)
  world.commit(w.db, fn(tx) {
    let assert Ok(Nil) =
      memory.port().append(tx, key, current, [
        store.Stored(
          seq: 2,
          at: t(minutes(1)),
          kind: "attempt_failed",
          event: failed_json(),
        ),
      ])
    Nil
  })
  world.at(w, minutes(2))
  let a = opened(attempt(w))
  assert decisions.attempt_number(a) == 2
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
  assert list.length(occ.attempts) == 1
  assert occ.valid_until == Some(t(minutes(40)))
  invariants(w)
}

// -- Found beside the catalogue -------------------------------------------------------

// The verbs 0.6.0 removed (expect without a deadline, expect_until,
// record_failure, record_failure_with) have compile-negative fixtures under
// fixtures/negative.

/// An attempt carries the due time of when it was made. After an earlier
/// `expect`, a holder's `attempt_due` is stale (later than the record's);
/// `settle` checks the record, so nothing wrong is written, but a worker
/// that budgets by `attempt_due` runs past the real deadline. Pinned.
pub fn s07_an_attempts_due_time_goes_stale_after_an_earlier_expect_test() {
  let w = world.new()
  let a = open15(w)
  let _ = opened(expect(w, expectation(decisions.Within(minutes(5)))))
  assert decisions.attempt_due(a) == Some(t(minutes(15)))
  world.at(w, minutes(10))
  let assert Ok(Ended(DeadlinePassed)) = settle(w, a, failed())
}

// -- One door for an expected key --------------------------------------------------

/// A key that has an expectation is recommended only by settling its try:
/// `recommend_once` on it is refused `KeyExpected` and writes nothing, so a
/// proposal about another subject cannot take the key and refuse the
/// expectation's own redelivery.
pub fn recommend_once_on_an_expected_key_is_refused_test() {
  let w = world.new()
  let _ = open15(w)
  let about_bob =
    decisions.proposal(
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
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key:,
      proposal: about_bob,
    ))
    == Error(decisions.KeyExpected)
  assert decisions.disposition(decisions.KeyExpected) == decisions.Poisoned
  assert kinds(w) == ["expected"]
  // The expectation's own redelivery still finds it open.
  let assert Ok(Open(_)) = expect(w, expectation(decisions.Within(minutes(15))))
  // Ended or recommended, the key still has an expectation.
  let _ = withdraw(w, "moot")
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposal(),
    ))
    == Error(decisions.KeyExpected)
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
  let assert [_, expired] = memory.entries(w.db, key)
  assert expired.kind == "expired"
  assert expired.at == t(duration.hours(5))
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.recommend_by == Some(t(minutes(15)))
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
  assert pending.recommend_by == Some(t(duration.hours(2)))
}
