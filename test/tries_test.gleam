//// The expectation holds the key's budget of tries (ADR 0100): a failed
//// last try ends the expectation `GaveUp`, so no caller counts attempts.

import decisions.{Ended, Open, Recommended}
import decisions/ending
import decisions/entry
import decisions/memory
import decisions/store.{type Stored, Stored}
import decisions/tries
import decisions/wire
import gleam/list
import gleam/option.{None}
import gleam/string
import support/expecting.{
  ana, attempt, expect, failed, failed_failure, gave_up, gave_up_failure,
  invariants, kinds, m1, minutes, notices, opened, proposal_saying, read, settle,
  t,
}

import support/proposing
import support/world

fn within(minutes_: Int, n: Int) -> decisions.Expectation {
  decisions.expectation(
    trigger: m1,
    about: ana,
    recommend_by: decisions.Within(minutes(minutes_)),
    tries: proposing.tries(n),
  )
}

pub fn tries_below_one_are_refused_test() {
  assert decisions.tries(0) == Error(tries.TooFewTries(0))
  assert decisions.tries(-3) == Error(tries.TooFewTries(-3))
  let assert Ok(_) = decisions.tries(1)
}

pub fn the_expectation_stores_its_tries_test() {
  let w = world.new()
  let _ = opened(expect(w, within(15, 3)))
  let assert [stored] = world_entries(w)
  assert string.contains(stored.event, "\"tries\":3")
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.tries == proposing.tries(3)
}

pub fn a_repeated_expectation_keeps_the_first_tries_test() {
  // Again with an earlier deadline: the deadline moves, the tries do not.
  let w = world.new()
  let _ = opened(expect(w, within(15, 3)))
  let _ = opened(expect(w, within(10, 1)))
  assert kinds(w) == ["expected", "expected"]
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.recommend_by == t(minutes(10))
  assert pending.tries == proposing.tries(3)
  // Every expected entry states the budget in force, not the one asked.
  assert list.all(world_entries(w), fn(stored) {
    string.contains(stored.event, "\"tries\":3")
  })
  // And the one try the second asked for is not the last.
  let assert Ok(Open(next)) = settle(w, opened(attempt(w)), failed())
  assert decisions.attempt_number(next) == 2
}

pub fn a_failed_last_try_gives_up_test() {
  let w = world.new()
  let first = opened(expect(w, within(15, 2)))
  let second = opened(settle(w, first, failed()))
  assert decisions.attempt_number(second) == 2
  assert notices(w) == 0
  assert settle(w, second, failed())
    == Ok(Ended(ending.GaveUp(failed_failure())))
  assert kinds(w) == ["expected", "attempt_failed", "attempt_failed", "expired"]
  assert notices(w) == 1
  // The give-up is stored as its own cause.
  let assert Ok(last) = list.last(world_entries(w))
  assert string.contains(last.event, "\"gave_up\"")
  // Nothing opens again, and settling the same try again writes nothing.
  assert attempt(w) == Ok(Ended(ending.GaveUp(failed_failure())))
  let _ = settle(w, second, failed())
  assert kinds(w) == ["expected", "attempt_failed", "attempt_failed", "expired"]
  invariants(w)
}

pub fn one_try_ends_at_its_first_failure_test() {
  let w = world.new()
  let only = opened(expect(w, within(15, 1)))
  assert settle(w, only, failed()) == Ok(Ended(ending.GaveUp(failed_failure())))
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  invariants(w)
}

pub fn a_stale_failure_of_the_last_try_writes_nothing_test() {
  let w = world.new()
  let first = opened(expect(w, within(15, 2)))
  let second = opened(settle(w, first, failed()))
  // The first try again: stale, so nothing, and the last try stays open.
  assert settle(w, first, failed()) == Ok(Open(second))
  assert kinds(w) == ["expected", "attempt_failed"]
}

pub fn the_last_try_may_still_recommend_or_give_up_early_test() {
  let w = world.new()
  let first = opened(expect(w, within(15, 2)))
  let second = opened(settle(w, first, failed()))
  let assert Ok(Recommended(_)) =
    settle(
      w,
      second,
      decisions.Recommend(proposing.bare(proposal_saying("ok"))),
    )
  // A give-up before the last try still ends the key at once.
  let w = world.new()
  let first = opened(expect(w, within(15, 3)))
  assert settle(w, first, gave_up())
    == Ok(Ended(ending.GaveUp(gave_up_failure())))
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
}

pub fn an_expected_entry_without_tries_does_not_decode_test() {
  let written =
    entry.Entry(
      seq: 1,
      at: t(minutes(0)),
      event: entry.Expected(
        point: "exp.reply",
        trigger: m1,
        subject: ana,
        recommend_by: t(minutes(15)),
        decide_by: None,
        tries: proposing.tries(2),
      ),
    )
  let assert Ok(stored) = entry.to_stored(written, wire.text())
  assert entry.from_stored(stored, wire.text()) == Ok(written)
  let without = string.replace(stored.event, ",\"tries\":2", "")
  let zero = string.replace(stored.event, "\"tries\":2", "\"tries\":0")
  assert without != stored.event
  let assert Error(_) =
    entry.from_stored(Stored(..stored, event: without), wire.text())
  let assert Error(_) =
    entry.from_stored(Stored(..stored, event: zero), wire.text())
}

fn world_entries(w: world.World) -> List(Stored) {
  memory.entries(w.db, proposing.key_of(expecting.key))
}
