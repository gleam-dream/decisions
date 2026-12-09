//// `store.bound_legacy`: the records decisions 0.5 left undated get a
//// deadline, as `decisions_postgres.bound_legacy` gives them.

import decisions
import decisions/ending
import decisions/vocabulary.{type Subject, Rules, Subject}
import decisions_otp/store.{type Store, type Tx}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import support/lab

fn about(key: String) -> Subject {
  Subject("person", key)
}

fn record(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
) -> decisions.Record(String) {
  let assert Ok(record) =
    store.transaction(s, decisions.read_record(desk, _, key:))
  record
}

fn notices_of(s: Store, key: String) -> Int {
  list.count(store.notices(s), fn(notice) { notice.occurrence == key })
}

fn expect_for_an_hour(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
) -> Nil {
  let assert Ok(decisions.Open(_)) =
    store.transaction(s, decisions.expect(
      desk,
      _,
      key:,
      expectation: decisions.expectation(
        trigger: vocabulary.Trigger("lab", key),
        about: about(key),
        recommend_by: decisions.Within(duration.hours(1)),
      ),
    ))
  Nil
}

pub fn bound_legacy_dates_every_undated_record_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("bound.dates", None), lab.asking("finance"))
  let other = lab.desk(lab.point("bound.other", None), lab.asking("finance"))
  list.each(["u-1", "u-2", "u-3"], fn(key) {
    lab.legacy_failed(s, desk, key, about(key))
  })
  lab.legacy_expected(s, desk, "u-4", about("u-4"))
  lab.legacy_failed(s, other, "u-other", about("u-other"))
  // Not bounded: dated, recommended.
  expect_for_an_hour(s, desk, "dated")
  let before = case record(s, desk, "dated") {
    decisions.NotBegun(pending) -> pending.recommend_by
    decisions.Begun(_) -> None
  }
  let assert Ok(_) =
    store.transaction(s, lab.recommend(
      desk,
      _,
      "done",
      about: about("done"),
      output: "ok",
      by: Rules("r", "1"),
      score: 1.0,
    ))
  // Batches of two: every undated record of the point, in three batches.
  assert store.bound_legacy(
      s,
      desk,
      recommend_by: decisions.Within(duration.hours(2)),
      batch: 2,
    )
    == Ok(4)
  let now = store.now(s)
  list.each(["u-1", "u-2", "u-3", "u-4"], fn(key) {
    let assert decisions.NotBegun(pending) = record(s, desk, key)
    assert pending.expected
    assert pending.ended == None
    let assert Some(by) = pending.recommend_by
    let ahead = timestamp.difference(now, by)
    assert duration.compare(ahead, duration.minutes(119)) != order.Lt
    assert duration.compare(ahead, duration.hours(2)) != order.Gt
  })
  // A record that held failed attempts keeps them; its next try follows.
  let assert Ok(decisions.Open(try)) =
    store.transaction(s, decisions.attempt(desk, _, key: "u-1"))
  assert decisions.attempt_number(try) == 2
  // The other point's record and the dated one are as they were.
  let assert decisions.NotBegun(untouched) = record(s, other, "u-other")
  assert untouched.recommend_by == None
  let assert decisions.NotBegun(dated) = record(s, desk, "dated")
  assert dated.recommend_by == before
  // Every one is listed with its deadline, and a second run bounds none.
  assert list.all(
    store.expectations(s, point: "bound.dates", limit: 10, after: None),
    fn(listed) { option.is_some(listed.recommend_by) },
  )
  assert store.bound_legacy(
      s,
      desk,
      recommend_by: decisions.Within(duration.hours(2)),
      batch: 2,
    )
    == Ok(0)
}

/// A deadline already past ends every undated record at once, each with
/// its notice.
pub fn bound_legacy_with_a_past_deadline_ends_them_at_once_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("bound.ends", None), lab.proceeding())
  lab.legacy_failed(s, desk, "x-1", about("x-1"))
  lab.legacy_expected(s, desk, "x-2", about("x-2"))
  assert store.bound_legacy(
      s,
      desk,
      recommend_by: decisions.Within(duration.seconds(0)),
      batch: 10,
    )
    == Ok(2)
  list.each(["x-1", "x-2"], fn(key) {
    let assert decisions.NotBegun(pending) = record(s, desk, key)
    assert pending.ended == Some(ending.DeadlinePassed)
    assert notices_of(s, key) == 1
  })
  assert store.expectations(s, point: "bound.ends", limit: 10, after: None)
    == []
}

/// A record dated or ended by another transaction after `bound_legacy`
/// selected it is skipped: the recheck runs under the record's lock.
pub fn bound_legacy_skips_a_record_dated_or_ended_since_it_was_selected_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("bound.race", None), lab.proceeding())
  list.each(["r-1", "r-2", "r-3"], fn(key) {
    lab.legacy_failed(s, desk, key, about(key))
  })
  let soon = timestamp.add(store.now(s), duration.minutes(5))
  // Two transactions hold r-2 and r-3, dating one and superseding the
  // other, until told to commit.
  let held = process.new_subject()
  let hold = fn(write) {
    process.spawn(fn() {
      let go = process.new_subject()
      let assert Ok(_) =
        store.transaction(s, fn(tx) {
          let written = write(tx)
          process.send(held, go)
          let assert Ok(Nil) = process.receive(go, 5000)
          written
        })
      Nil
    })
  }
  hold(fn(tx) {
    decisions.expect(
      desk,
      tx,
      key: "r-2",
      expectation: decisions.expectation(
        trigger: vocabulary.Trigger("lab", "r-2"),
        about: about("r-2"),
        recommend_by: decisions.At(soon),
      ),
    )
    |> result.replace(Nil)
  })
  let assert Ok(go_2) = process.receive(held, 5000)
  hold(fn(tx) {
    decisions.happened(desk, tx, "superseded", about: about("r-3"))
    |> result.replace(Nil)
  })
  let assert Ok(go_3) = process.receive(held, 5000)
  let bounded = process.new_subject()
  process.spawn(fn() {
    process.send(
      bounded,
      store.bound_legacy(
        s,
        desk,
        recommend_by: decisions.Within(duration.hours(1)),
        batch: 10,
      ),
    )
  })
  // Let it select and wait on r-2's lock, then let the holders commit.
  process.sleep(100)
  process.send(go_2, Nil)
  process.send(go_3, Nil)
  assert process.receive(bounded, 5000) == Ok(Ok(1))
  let assert decisions.NotBegun(r2) = record(s, desk, "r-2")
  assert r2.recommend_by == Some(soon)
  let assert decisions.NotBegun(r3) = record(s, desk, "r-3")
  assert r3.ended == Some(ending.Superseded("superseded"))
  let assert decisions.NotBegun(r1) = record(s, desk, "r-1")
  assert option.is_some(r1.recommend_by)
}

/// Runs of `bound_legacy` at once over one point bound each record once:
/// their counts add up to the records.
pub fn concurrent_runs_bound_each_record_once_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("bound.runs", None), lab.proceeding())
  let keys = list.map(lab.numbers(1, 40), fn(n) { "c-" <> int.to_string(n) })
  list.each(keys, fn(key) { lab.legacy_failed(s, desk, key, about(key)) })
  let counts = process.new_subject()
  list.each(lab.numbers(1, 6), fn(_) {
    process.spawn(fn() {
      process.send(
        counts,
        store.bound_legacy(
          s,
          desk,
          recommend_by: decisions.Within(duration.hours(1)),
          batch: 3,
        ),
      )
    })
  })
  let total =
    list.fold(lab.numbers(1, 6), 0, fn(total, _) {
      let assert Ok(Ok(count)) = process.receive(counts, 10_000)
      total + count
    })
  assert total == 40
  list.each(keys, fn(key) {
    let assert decisions.NotBegun(pending) = record(s, desk, key)
    assert option.is_some(pending.recommend_by)
    assert list.length(pending.attempts) == 1
  })
}
