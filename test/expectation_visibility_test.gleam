//// The head says how a record ended and how many attempts failed, for
//// every ending the verbs write (ADR 0092).

import decisions
import decisions/ending.{
  AfterRecommendation, BeforeRecommendation, DeadlinePassed, GaveUp, Superseded,
  Withdrawn,
}
import decisions/memory.{type Memory}
import decisions/model
import decisions/store
import decisions/vocabulary
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/proposing
import support/replies as written

fn store() -> Memory {
  let memory = memory.new()
  memory.set_clock(memory, written.t0())
  memory
}

fn run(memory: Memory, body: fn(memory.Tx) -> Result(a, e)) -> a {
  let assert Ok(value) = memory.transaction(memory, body)
  value
}

fn head(memory: Memory, key: String) -> store.Head {
  let assert Ok(head) =
    list.key_find(memory.heads(memory), proposing.key_of(key))
  head
}

fn deliver_wakes(memory: Memory) -> Int {
  let desk = written.desk()
  let due = memory.take_due(memory)
  list.each(due, fn(wake) {
    let _ =
      run(memory, decisions.wake(
        desk,
        _,
        occurrence: proposing.key_of(wake.occurrence),
      ))
    Nil
  })
  list.length(due)
}

fn expect(memory: Memory, key: String, within: duration.Duration) -> Nil {
  let _ =
    run(memory, decisions.expect(
      written.desk(),
      _,
      key: proposing.key_of(key),
      expectation: written.expectation(key, decisions.Within(within)),
    ))
  Nil
}

pub fn every_ending_is_on_the_head_test() {
  let memory = store()
  let desk = written.desk()
  let hour = duration.hours(1)
  list.each(
    ["withdrawn", "gave-up", "lapsed", "superseded", "late", "own"],
    expect(memory, _, hour),
  )
  let _ =
    run(memory, decisions.withdraw_expectation(
      desk,
      _,
      key: proposing.key_of("withdrawn"),
      reason: "no longer needed",
    ))
  // A try held before the withdrawal, whose model answers after it.
  let assert decisions.Open(late_try) =
    run(memory, decisions.attempt(desk, _, key: proposing.key_of("late")))
  let _ =
    run(memory, decisions.withdraw_expectation(
      desk,
      _,
      key: proposing.key_of("late"),
      reason: "too slow",
    ))
  let assert decisions.Open(attempt) =
    run(memory, decisions.attempt(desk, _, key: proposing.key_of("gave-up")))
  let _ =
    run(memory, decisions.settle(
      desk,
      _,
      attempt:,
      with: decisions.GaveUp(model.failure(model.Declined("no"))),
    ))
  let _ =
    run(memory, decisions.happened(
      desk,
      _,
      "superseded",
      about: vocabulary.Subject("person", "superseded"),
    ))
  // Recommended in time, with a validity of ten minutes nobody decides in.
  let assert decisions.Open(attempt) =
    run(memory, decisions.attempt(desk, _, key: proposing.key_of("own")))
  let _ =
    run(memory, decisions.settle(
      desk,
      _,
      attempt:,
      with: decisions.Recommend(
        proposing.bare(proposing.valid_until(
          written.proposal("own"),
          at: timestamp.add(written.t0(), duration.minutes(10)),
        )),
      ),
    ))
  // A recommendation after the withdrawal is kept and starts expired.
  let assert decisions.Ended(_) =
    run(memory, decisions.attempt(desk, _, key: proposing.key_of("late")))
  let _ =
    run(memory, decisions.settle(
      desk,
      _,
      attempt: late_try,
      with: decisions.Recommend(proposing.bare(written.proposal("late"))),
    ))
  memory.advance(memory, duration.hours(2))
  assert deliver_wakes(memory) == 2

  assert ended(memory, "withdrawn")
    == Some(BeforeRecommendation(Withdrawn("no longer needed")))
  assert ended(memory, "gave-up")
    == Some(BeforeRecommendation(GaveUp(model.failure(model.Declined("no")))))
  // The failed attempts and the last one's cause are one value, so a
  // head cannot hold a count without a cause or a cause without a count.
  assert head(memory, "gave-up").failures
    == option.from_result(store.failures(count: 1, last: model.Declined("no")))
  assert head(memory, "lapsed").failures == None
  assert ended(memory, "lapsed") == Some(BeforeRecommendation(DeadlinePassed))
  let assert Some(BeforeRecommendation(Superseded(_))) =
    ended(memory, "superseded")
  assert ended(memory, "late")
    == Some(BeforeRecommendation(Withdrawn("too slow")))
  assert ended(memory, "own") == Some(AfterRecommendation(DeadlinePassed))
  assert list.all(
    ["withdrawn", "gave-up", "lapsed", "superseded", "late", "own"],
    fn(key) { store.status_name(head(memory, key).status) == "expired" },
  )
}

/// How the record under `key` ended, as its head keeps it.
fn ended(memory, key) {
  store.ending_of(head(memory, key).status)
}
