//// `store.expectations`: the records of a point that have not begun, as
//// `decisions_postgres/queue.expectations` lists them.

import decisions
import decisions/model
import decisions/vocabulary.{type Subject, Rules, Subject, Trigger}
import decisions_otp/store.{type Store, type Tx}
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/lab

fn about(key: String) -> Subject {
  Subject("person", key)
}

fn expect(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
  within: duration.Duration,
) -> Nil {
  expect_by(s, desk, key, decisions.Within(within))
}

fn expect_by(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
  recommend_by: decisions.Deadline,
) -> Nil {
  let assert Ok(decisions.Open(_)) =
    store.transaction(s, decisions.expect(
      desk,
      _,
      key:,
      expectation: decisions.expectation(
        trigger: Trigger("lab", key),
        about: about(key),
        recommend_by:,
      ),
    ))
  Nil
}

fn fail_next(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
  cause: model.Cause,
) -> Nil {
  let assert Ok(decisions.Open(_)) =
    store.transaction(s, fn(tx) {
      let assert Ok(decisions.Open(try)) = decisions.attempt(desk, tx, key:)
      decisions.settle(
        desk,
        tx,
        attempt: try,
        with: decisions.Failed(model.failure(cause)),
      )
    })
  Nil
}

fn keys(listed: List(store.Expectation)) -> List(String) {
  list.map(listed, fn(expectation) { expectation.key })
}

pub fn expectations_lists_records_not_begun_soonest_first_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("expectations.order", None), lab.asking("finance"))
  let other =
    lab.desk(lab.point("expectations.other", None), lab.asking("finance"))
  expect(s, desk, "e-late", duration.hours(3))
  expect(s, desk, "e-soon", duration.hours(1))
  // One deadline for both, so the key alone orders them.
  let tied = decisions.At(timestamp.add(store.now(s), duration.hours(2)))
  expect_by(s, desk, "e-b", tied)
  expect_by(s, desk, "e-a", tied)
  lab.legacy_failed(s, desk, "e-legacy", about("e-legacy"))
  expect(s, other, "e-other", duration.hours(1))
  // Not listed: recommended, ended.
  expect(s, desk, "e-done", duration.hours(1))
  let assert Ok(_) =
    store.transaction(s, lab.recommend(
      desk,
      _,
      "e-done",
      about: about("e-done"),
      output: "ok",
      by: Rules("r", "1"),
      score: 1.0,
    ))
  expect(s, desk, "e-withdrawn", duration.hours(1))
  let assert Ok(_) =
    store.transaction(s, decisions.withdraw_expectation(
      desk,
      _,
      key: "e-withdrawn",
      reason: "no longer wanted",
    ))
  fail_next(s, desk, "e-b", model.Raised("down"))
  fail_next(s, desk, "e-b", model.Undecodable("not JSON"))
  let listed =
    store.expectations(s, point: "expectations.order", limit: 10, after: None)
  assert keys(listed) == ["e-soon", "e-a", "e-b", "e-late", "e-legacy"]
  let assert [soon, _, b, _, legacy] = listed
  assert soon.subject == about("e-soon")
  assert soon.trigger == Some(Trigger("lab", "e-soon"))
  assert soon.attempts == 0
  assert soon.last_failure == None
  let assert Some(by) = soon.recommend_by
  let ahead = timestamp.difference(store.now(s), by)
  assert duration.compare(ahead, duration.minutes(59)) == order.Gt
  assert b.attempts == 2
  assert b.last_failure == Some(model.Undecodable("not JSON"))
  // A record 0.5 left with failed attempts only has no deadline: last.
  assert legacy.recommend_by == None
  assert legacy.attempts == 1
  assert legacy.trigger == Some(Trigger("lab", "e-legacy"))
}

pub fn expectations_reads_a_page_after_the_last_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("expectations.pages", None), lab.asking("finance"))
  list.each(["p-1", "p-2", "p-3", "p-4", "p-5"], fn(key) {
    expect(s, desk, key, duration.hours(1))
  })
  lab.legacy_failed(s, desk, "p-6", about("p-6"))
  let first =
    store.expectations(s, point: "expectations.pages", limit: 2, after: None)
  let assert [_, last] = first
  let second =
    store.expectations(
      s,
      point: "expectations.pages",
      limit: 2,
      after: Some(last),
    )
  let assert [_, last] = second
  let third =
    store.expectations(
      s,
      point: "expectations.pages",
      limit: 2,
      after: Some(last),
    )
  let assert [_, last] = third
  let fourth =
    store.expectations(
      s,
      point: "expectations.pages",
      limit: 2,
      after: Some(last),
    )
  let all = list.flatten([first, second, third])
  assert list.sort(keys(all), string.compare)
    == ["p-1", "p-2", "p-3", "p-4", "p-5", "p-6"]
  assert list.last(keys(all)) == Ok("p-6")
  assert fourth == []
}

/// What a transaction has not committed is not listed.
pub fn expectations_lists_committed_records_only_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("expectations.committed", None), lab.asking("finance"))
  let assert Error(Nil) =
    store.transaction(s, fn(tx) {
      let assert Ok(_) =
        decisions.expect(
          desk,
          tx,
          key: "c-1",
          expectation: lab.for_a_day("c-1", about("c-1")),
        )
      assert store.expectations(
          s,
          point: "expectations.committed",
          limit: 10,
          after: None,
        )
        == []
      Error(Nil)
    })
  assert store.expectations(
      s,
      point: "expectations.committed",
      limit: 10,
      after: None,
    )
    == []
}
