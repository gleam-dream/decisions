//// `decisions.abandon` and `decisions.admit` (ADR 0101): the two rules a
//// runtime around `work` needs, kept in the core so that every runtime
//// applies the same one. `abandon` ends an open key with `Abandon`;
//// `admit` expects a key and runs the caller's enqueue only when the key
//// is newly expected and open.

import decisions.{Ended, Open, Recommend, Recommended}
import decisions/ending
import support/expecting.{
  expect, expectation_with, failed, kinds, minutes, notices, opened, settle,
}
import support/proposing
import support/world.{type World}

type Counter

@external(erlang, "decisions_test_ffi", "new_counter")
fn new_counter() -> Counter

@external(erlang, "decisions_test_ffi", "next")
fn next(counter: Counter) -> Int

fn key() {
  proposing.key_of(expecting.key)
}

fn abandon(w: World, reason: String) {
  world.in_tx(w, decisions.abandon(expecting.desk(), _, key: key(), reason:))
}

/// `admit` on the rule tests' key, with an enqueue that counts its runs;
/// the runs are read with `next(counter) - 1`.
fn admit(w: World, counter: Counter, by: decisions.Deadline) {
  world.in_tx(
    w,
    decisions.admit(
      expecting.desk(),
      _,
      key: key(),
      expectation: expectation_with(by, 3),
      enqueue: fn() {
        let _ = next(counter)
        Ok(Nil)
      },
    ),
  )
}

/// Read once per counter: the read counts too.
fn runs(counter: Counter) -> Int {
  next(counter) - 1
}

pub fn abandon_ends_an_open_key_with_one_notice_test() {
  let w = world.new()
  let _ = opened(expect(w, expectation_with(decisions.Within(minutes(15)), 3)))
  assert abandon(w, "moot") == Ok(Ended(ending.Abandoned("moot")))
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
  // Again, it answers the ending and writes nothing.
  assert abandon(w, "again") == Ok(Ended(ending.Abandoned("moot")))
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

pub fn abandon_after_failed_tries_ends_the_key_test() {
  let w = world.new()
  let first =
    opened(expect(w, expectation_with(decisions.Within(minutes(15)), 3)))
  let _ = opened(settle(w, first, failed()))
  assert abandon(w, "stop") == Ok(Ended(ending.Abandoned("stop")))
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
}

pub fn abandon_leaves_a_recommended_key_as_it_is_test() {
  let w = world.new()
  let first =
    opened(expect(w, expectation_with(decisions.Within(minutes(15)), 3)))
  let assert Ok(Recommended(_)) =
    settle(w, first, Recommend(proposing.bare(expecting.proposal_saying("ok"))))
  let before = kinds(w)
  let assert Ok(Recommended(_)) = abandon(w, "late")
  assert kinds(w) == before
}

pub fn abandon_on_a_key_nothing_expects_is_refused_test() {
  let w = world.new()
  assert abandon(w, "moot") == Error(decisions.NotExpected)
  assert kinds(w) == []
}

pub fn admit_enqueues_a_new_key_once_test() {
  let w = world.new()
  let counter = new_counter()
  let assert Ok(Open(first)) = admit(w, counter, decisions.Within(minutes(15)))
  assert decisions.attempt_number(first) == 1
  // The same trigger again finds the key expected, and enqueues nothing.
  let assert Ok(Open(_)) = admit(w, counter, decisions.Within(minutes(10)))
  assert runs(counter) == 1
  assert kinds(w) == ["expected", "expected"]
}

pub fn admit_enqueues_nothing_for_a_key_that_ended_test() {
  let w = world.new()
  let counter = new_counter()
  // A deadline already passed ends the key as it is expected.
  assert admit(w, counter, decisions.Within(minutes(0)))
    == Ok(Ended(ending.DeadlinePassed))
  assert runs(counter) == 0
  // A key abandoned since enqueues nothing either.
  let w = world.new()
  let _ = opened(expect(w, expectation_with(decisions.Within(minutes(15)), 3)))
  let assert Ok(_) = abandon(w, "moot")
  let counter = new_counter()
  assert admit(w, counter, decisions.Within(minutes(15)))
    == Ok(Ended(ending.Abandoned("moot")))
  assert runs(counter) == 0
}

pub fn admit_fails_with_its_enqueue_test() {
  let w = world.new()
  let refused =
    world.in_tx(
      w,
      decisions.admit(
        expecting.desk(),
        _,
        key: key(),
        expectation: expectation_with(decisions.Within(minutes(15)), 3),
        enqueue: fn() { Error(decisions.NotExpected) },
      ),
    )
  assert refused == Error(decisions.EnqueueFailed(decisions.NotExpected))
  // The transaction rolled back: nothing was expected.
  assert kinds(w) == []
}
