//// `decisions.work` (ADR 0101): one delivery of an expected key. It takes
//// the key's try in one transaction, runs the try outside any
//// transaction, and settles what the try answered in another, and answers
//// where the key stands.

import decisions.{Abandon, Ended, Open, Recommend, Recommended}
import decisions/ending
import decisions/memory
import gleam/list
import support/expecting.{
  expect, expectation_with, failed, failed_failure, gave_up, gave_up_failure,
  kinds, minutes, notices, opened, proposal_saying, settle,
}
import support/proposing
import support/world.{type World}

type Counter

@external(erlang, "decisions_test_ffi", "new_counter")
fn new_counter() -> Counter

@external(erlang, "decisions_test_ffi", "next")
fn next(counter: Counter) -> Int

/// `work` on the rule tests' key, with a try that counts its runs and
/// answers `outcome`; the runs are read with `next(counter) - 1`.
fn work(w: World, counter: Counter, outcome) {
  decisions.work(
    expecting.desk(),
    in: world.in_tx(w, _),
    key: proposing.key_of(expecting.key),
    try: fn(_attempt) {
      let _ = next(counter)
      outcome
    },
  )
}

@external(erlang, "decisions_test_ffi", "stash")
fn stash(value: List(String)) -> Nil

@external(erlang, "decisions_test_ffi", "unstash")
fn unstash() -> List(String)

fn log(event: String) -> Nil {
  stash([event, ..unstash()])
}

fn runs(counter: Counter) -> Int {
  next(counter) - 1
}

fn open(w: World, tries: Int) {
  opened(expect(w, expectation_with(decisions.Within(minutes(15)), tries)))
}

pub fn work_settles_a_recommendation_test() {
  let w = world.new()
  let _ = open(w, 3)
  let counter = new_counter()
  let assert Ok(Recommended(known)) =
    work(w, counter, Recommend(proposing.bare(proposal_saying("ok"))))
  assert known.recommendation.output == "ok"
  assert runs(counter) == 1
  let assert ["expected", "recommended", ..] = kinds(w)
}

pub fn work_on_a_settled_key_runs_nothing_test() {
  let w = world.new()
  let _ = open(w, 3)
  let first = new_counter()
  let assert Ok(Recommended(_)) =
    work(w, first, Recommend(proposing.bare(proposal_saying("ok"))))
  let before = kinds(w)
  let again = new_counter()
  let assert Ok(Recommended(_)) = work(w, again, failed())
  assert runs(again) == 0
  assert kinds(w) == before
  // An ended key answers its ending, and the try does not run either.
  let w = world.new()
  let _ = open(w, 3)
  let assert Ok(Ended(_)) = expecting.abandon(w, "moot")
  let counter = new_counter()
  assert work(w, counter, failed()) == Ok(Ended(ending.Abandoned("moot")))
  assert runs(counter) == 0
}

pub fn a_failed_try_leaves_the_next_open_test() {
  let w = world.new()
  let _ = open(w, 3)
  let counter = new_counter()
  let assert Ok(Open(next_try)) = work(w, counter, failed())
  assert decisions.attempt_number(next_try) == 2
  assert kinds(w) == ["expected", "attempt_failed"]
  assert notices(w) == 0
}

pub fn the_last_failed_try_gives_up_test() {
  let w = world.new()
  let _ = open(w, 2)
  let counter = new_counter()
  let assert Ok(Open(_)) = work(w, counter, failed())
  assert work(w, counter, failed())
    == Ok(Ended(ending.GaveUp(failed_failure())))
  assert kinds(w) == ["expected", "attempt_failed", "attempt_failed", "expired"]
  assert notices(w) == 1
  assert runs(counter) == 2
}

pub fn a_try_may_give_up_or_abandon_test() {
  let w = world.new()
  let _ = open(w, 3)
  assert work(w, new_counter(), gave_up())
    == Ok(Ended(ending.GaveUp(gave_up_failure())))
  let w = world.new()
  let _ = open(w, 3)
  assert work(w, new_counter(), Abandon("input deleted"))
    == Ok(Ended(ending.Abandoned("input deleted")))
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

pub fn work_on_a_key_nothing_expects_runs_nothing_test() {
  let w = world.new()
  let counter = new_counter()
  assert work(w, counter, failed()) == Error(decisions.NotExpected)
  assert runs(counter) == 0
  assert memory.entries(w.db, proposing.key_of(expecting.key)) == []
}

pub fn a_stale_abandon_still_ends_the_key_test() {
  let w = world.new()
  let first = open(w, 3)
  let _ = opened(settle(w, first, failed()))
  assert settle(w, first, Abandon("stop"))
    == Ok(Ended(ending.Abandoned("stop")))
  assert list.last(kinds(w)) == Ok("expired")
}

/// The try is handed the attempt it settles: the key and the point it is
/// a try of, so a try needs no second copy of either.
pub fn the_try_is_handed_its_key_and_point_test() {
  let w = world.new()
  let _ = open(w, 3)
  let assert Ok(Open(_)) =
    decisions.work(
      expecting.desk(),
      in: world.in_tx(w, _),
      key: proposing.key_of(expecting.key),
      try: fn(attempt) {
        assert decisions.attempt_key(attempt) == proposing.key_of(expecting.key)
        assert decisions.attempt_point(attempt)
          == decisions.name(decisions.point_of(expecting.desk()))
        failed()
      },
    )
}

/// `work` runs the try between its two transactions, never inside one:
/// the model call holds no lock. Each body of `in` is logged as it begins
/// and ends, and the try as it runs.
pub fn the_try_runs_between_two_transactions_test() {
  let w = world.new()
  let _ = open(w, 3)
  stash([])
  let assert Ok(Recommended(_)) =
    decisions.work(
      expecting.desk(),
      in: fn(body) {
        log("begin")
        let answered = world.in_tx(w, body)
        log("end")
        answered
      },
      key: proposing.key_of(expecting.key),
      try: fn(_) {
        log("try")
        Recommend(proposing.bare(proposal_saying("ok")))
      },
    )
  assert list.reverse(unstash()) == ["begin", "end", "try", "begin", "end"]
}
