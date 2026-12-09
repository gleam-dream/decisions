//// The thin worker (`decisions_otp/worker`) and the runtime's
//// expect-on-submit and set-aside, on the OTP store: each path of one
//// delivery of an expected key, and the trigger lane end to end.

import decisions
import decisions/ending
import decisions/entry
import decisions/model
import decisions/occurrence
import decisions/vocabulary.{
  type Subject, Manifest, Recommendation, RuleFired, Rules, Subject, Trigger,
}
import decisions/wire
import decisions_otp/backlog
import decisions_otp/isolated
import decisions_otp/runtime
import decisions_otp/store.{type Store, type Tx}
import decisions_otp/telemetry
import decisions_otp/worker
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import sinal
import sinal/correlation
import support/lab

fn sound() -> model.Model(String) {
  model.new(fn(_, _) {
    Ok(Recommendation(
      "ok",
      Rules("r", "1"),
      RuleFired("r"),
      [],
      vocabulary.no_reads,
    ))
  })
}

fn down() -> model.Model(String) {
  model.new(fn(_, _) { Error(model.failure(model.Raised("down"))) })
}

fn about(key: String) -> Subject {
  Subject("person", key)
}

/// One run of `chosen` for `key`, as the try's outcome.
fn ran(chosen: model.Model(String), key: String) -> worker.Try(String) {
  worker.Ran(lab.modelled(
    chosen,
    key,
    about(key),
    Manifest(refs: [], renderer: "lab-1"),
    model.recorded(context: [], reads: []),
  ))
}

/// One delivery of `key` with `try`.
fn deliver(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
  try: fn(decisions.Attempt) -> worker.Try(String),
) -> Result(worker.Worked(String), decisions.Refusal) {
  worker.work(
    desk,
    in: store.transaction(s, _),
    source: "worker_test",
    key:,
    try:,
  )
}

fn expect(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
) -> Nil {
  let assert Ok(decisions.Open(_)) =
    store.transaction(s, decisions.expect(
      desk,
      _,
      key:,
      expectation: lab.for_a_day(key, about(key)),
    ))
  Nil
}

fn kinds(s: Store, key: String) -> List(String) {
  list.map(store.entries(s, key), fn(stored) { stored.kind })
}

fn notices_of(s: Store, key: String) -> Int {
  list.count(store.notices(s), fn(notice) { notice.occurrence == key })
}

pub fn a_try_that_answers_is_recommended_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("worker.recommend", None), lab.asking("finance"))
  expect(s, desk, "w-1")
  let worked = deliver(s, desk, "w-1", fn(_) { ran(sound(), "w-1") })
  let assert Ok(worker.Settled(
    attempt: first,
    outcome: decisions.Recommend(_),
    standing: decisions.Recommended(known),
  )) = worked
  assert decisions.attempt_number(first) == 1
  assert worker.handled(worked) == Ok(Nil)
  assert store.queue(s, "finance") == [known.id]
  // Delivered again: the record says it is done, and nothing runs.
  let again = deliver(s, desk, "w-1", fn(_) { panic as "a done key ran" })
  let assert Ok(worker.Found(decisions.Recommended(found))) = again
  assert found.id == known.id
  assert worker.handled(again) == Ok(Nil)
}

pub fn a_failed_try_then_a_sound_one_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.retry", None), lab.asking("finance"))
  expect(s, desk, "w-2")
  let numbers = process.new_subject()
  let first =
    deliver(s, desk, "w-2", fn(try) {
      process.send(numbers, decisions.attempt_number(try))
      ran(down(), "w-2")
    })
  let assert Ok(worker.Settled(
    outcome: decisions.Failed(_),
    standing: decisions.Open(next),
    ..,
  )) = first
  assert decisions.attempt_number(next) == 2
  // The runtime backs off and delivers it again.
  let assert Error(decisions.ApplicationFailed(reason)) = worker.handled(first)
  assert string.contains(reason, "down")
  assert string.contains(reason, "try 2 is next")
  let assert Ok(worker.Settled(standing: decisions.Recommended(known), ..)) =
    deliver(s, desk, "w-2", fn(try) {
      process.send(numbers, decisions.attempt_number(try))
      ran(sound(), "w-2")
    })
  assert process.receive(numbers, 0) == Ok(1)
  assert process.receive(numbers, 0) == Ok(2)
  let assert [attempt] = known.attempts
  assert attempt.failure.cause == model.Raised("down")
  assert kinds(s, "w-2")
    == ["expected", "attempt_failed", "recommended", "policy_applied"]
}

pub fn a_try_that_gives_up_ends_the_expectation_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.give-up", None), lab.asking("finance"))
  expect(s, desk, "w-3")
  let failure = model.failure(model.Undecodable("never JSON"))
  let worked =
    deliver(s, desk, "w-3", fn(_) { worker.Ran(decisions.GaveUp(failure)) })
  let assert Ok(worker.Settled(
    outcome: decisions.GaveUp(_),
    standing: decisions.Ended(ending.GaveUp(gave)),
    ..,
  )) = worked
  assert gave == failure
  assert worker.handled(worked) == Ok(Nil)
  assert kinds(s, "w-3") == ["expected", "attempt_failed", "expired"]
  assert notices_of(s, "w-3") == 1
}

pub fn a_try_that_could_not_start_writes_nothing_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.not-started", None), lab.proceeding())
  expect(s, desk, "w-4")
  let before = store.entries(s, "w-4")
  let worked =
    deliver(s, desk, "w-4", fn(_) { worker.NotStarted("the source is down") })
  assert worked == Ok(worker.Postponed("the source is down"))
  assert store.entries(s, "w-4") == before
  let assert Error(decisions.ApplicationFailed(reason)) = worker.handled(worked)
  assert string.contains(reason, "the source is down")
  // The same try is offered again.
  let assert Ok(decisions.Open(try)) =
    store.transaction(s, decisions.attempt(desk, _, key: "w-4"))
  assert decisions.attempt_number(try) == 1
}

/// A try that says to stop for good withdraws the expectation with its
/// reason: the key ends now, with its notice, and the trigger is done.
pub fn a_try_that_stops_withdraws_the_expectation_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.stop", None), lab.proceeding())
  expect(s, desk, "w-9")
  let worked =
    deliver(s, desk, "w-9", fn(_) { worker.Stop("the input was deleted") })
  let assert Ok(worker.Stopped(
    reason: "the input was deleted",
    standing: decisions.Ended(ending.Withdrawn("the input was deleted")),
  )) = worked
  assert worker.handled(worked) == Ok(Nil)
  assert kinds(s, "w-9") == ["expected", "expired"]
  assert notices_of(s, "w-9") == 1
  // Delivered again: the key has ended, nothing runs.
  let assert Ok(worker.Found(decisions.Ended(ending.Withdrawn(_)))) =
    deliver(s, desk, "w-9", fn(_) { panic as "an ended key ran" })
}

/// A newer event supersedes the key while its try runs: the recommendation
/// the try brings is not kept, and the delivery is done.
pub fn a_key_superseded_in_flight_keeps_nothing_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("worker.superseded", None), lab.asking("finance"))
  expect(s, desk, "w-5")
  let worked =
    deliver(s, desk, "w-5", fn(_) {
      let assert Ok(_) =
        store.transaction(s, decisions.happened(
          desk,
          _,
          "superseded",
          about: about("w-5"),
        ))
      ran(sound(), "w-5")
    })
  let assert Ok(worker.Settled(
    outcome: decisions.Recommend(_),
    standing: decisions.Ended(ending.Superseded("superseded")),
    ..,
  )) = worked
  assert worker.handled(worked) == Ok(Nil)
  assert store.queue(s, "finance") == []
  assert kinds(s, "w-5") == ["expected", "expired"]
}

pub fn a_key_nothing_expects_is_refused_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.unexpected", None), lab.proceeding())
  let worked = deliver(s, desk, "w-7", fn(_) { panic as "ran" })
  assert worked == Error(decisions.NotExpected)
  assert worker.handled(worked)
    == Error(decisions.DeskRefused(decisions.NotExpected))
  assert store.entries(s, "w-7") == []
}

pub fn a_model_that_hangs_is_reported_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.reported", None), lab.proceeding())
  expect(s, desk, "w-8")
  let reports = process.new_subject()
  let attachment =
    sinal.observe(telemetry.model_failed(), fn(_, metadata) {
      process.send(reports, metadata)
    })
  let hangs =
    model.new(fn(_, _) {
      process.sleep_forever()
      Error(model.failure(model.Declined("unreachable")))
    })
  let assert Ok(worker.Settled(
    outcome: decisions.Failed(model.Failure(cause: model.Deadline(_), ..)),
    ..,
  )) =
    deliver(s, desk, "w-8", fn(_) {
      ran(
        isolated.model(
          hangs,
          within: duration.milliseconds(20),
          heap: lab.heap(),
        ),
        "w-8",
      )
    })
  let assert Ok(report) = process.receive(reports, 100)
  assert report.source == "worker_test"
  assert report.point == "worker.reported"
  assert report.occurrence == "w-8"
  assert report.failure == telemetry.ModelDeadline
  assert report.correlation == correlation.from_key("w-8")
  // A failure the model declared itself is not reported.
  let assert Ok(_) =
    deliver(s, desk, "w-8", fn(_) {
      worker.Ran(decisions.Failed(model.failure(model.Undecodable("x"))))
    })
  let _ = sinal.detach(attachment)
  assert process.receive(reports, 50) == Error(Nil)
}

// -- Expect on submit ---------------------------------------------------------------

/// Admit `key` through the runtime's door: its expectation and its job.
fn submit(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
) -> decisions.Standing(String) {
  let assert Ok(standing) =
    store.transaction(s, runtime.submit(
      store.backlog(s),
      _,
      desk,
      key:,
      expecting: lab.for_a_day(key, about(key)),
      payload: key,
    ))
  standing
}

pub fn submit_expects_and_queues_once_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.submit", None), lab.proceeding())
  let assert decisions.Open(_) = submit(s, desk, "s-1")
  let assert decisions.Open(_) = submit(s, desk, "s-1")
  assert kinds(s, "s-1") == ["expected"]
  let jobs = store.backlog(s)
  let assert Ok(Some(job)) = jobs.claim_trigger()
  assert job.key == "s-1"
  assert jobs.claim_trigger() == Ok(None)
  jobs.release(job)
  // Another subject under the same key is refused, and queues nothing.
  assert store.transaction(s, runtime.submit(
      jobs,
      _,
      desk,
      key: "s-1",
      expecting: lab.for_a_day("s-1", Subject("person", "someone else")),
      payload: "",
    ))
    |> result.replace(Nil)
    == Error(decisions.ExpectedOtherwise(Trigger("lab", "s-1"), about("s-1")))
  let assert Ok(Some(again)) = jobs.claim_trigger()
  assert again.id == job.id
  assert jobs.claim_trigger() == Ok(None)
  jobs.release(again)
}

/// A key already recommended (or ended) gets no job.
pub fn submit_on_a_done_key_queues_nothing_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.done", None), lab.proceeding())
  let assert decisions.Open(_) = submit(s, desk, "s-2")
  let jobs = store.backlog(s)
  let assert Ok(Some(job)) = jobs.claim_trigger()
  jobs.release(job)
  let assert Ok(worker.Settled(standing: decisions.Recommended(_), ..)) =
    deliver(s, desk, "s-2", fn(_) { ran(sound(), "s-2") })
  let assert Ok(_) =
    store.transaction(s, fn(tx) { jobs.finish_trigger(tx, job) })
  jobs.release(job)
  let assert decisions.Recommended(_) = submit(s, desk, "s-2")
  assert jobs.claim_trigger() == Ok(None)
}

/// A failed attempt as decisions 0.5 wrote it with `record_failure`, on a
/// key nothing expects.
fn legacy_failed(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  key: String,
) -> Nil {
  let port = store.port()
  let name = decisions.name(decisions.point_of(desk))
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      let assert Ok(now) = port.now(tx)
      let added = [
        entry.Entry(
          seq: 1,
          at: now,
          event: entry.AttemptFailed(
            point: name,
            trigger: Trigger("lab", key),
            subject: about(key),
            failure: model.failure(model.Raised("down in 0.5")),
          ),
        ),
      ]
      let assert Error(occurrence.NotYet(pending)) = occurrence.fold(key, added)
      let assert Ok(stored) =
        list.try_map(added, entry.to_stored(_, wire.text()))
      port.append(tx, key, occurrence.pending_head(pending), stored)
    })
  Nil
}

/// A key decisions 0.5 left holding failed attempts only is refused
/// `NotExpected` by a worker, which the runtime counts and backs off;
/// `submit` expects it and gives it a job, and its next try follows the
/// attempts it holds.
pub fn submit_expects_a_key_that_holds_failed_attempts_only_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.legacy", None), lab.proceeding())
  legacy_failed(s, desk, "s-3")
  let worked = deliver(s, desk, "s-3", fn(_) { panic as "ran" })
  assert worked == Error(decisions.NotExpected)
  assert decisions.handling(decisions.DeskRefused(decisions.NotExpected))
    == decisions.Backoff
  let assert decisions.Open(try) = submit(s, desk, "s-3")
  assert decisions.attempt_number(try) == 2
  assert kinds(s, "s-3") == ["attempt_failed", "expected"]
  let assert Ok(Some(job)) = store.backlog(s).claim_trigger()
  assert job.key == "s-3"
  store.backlog(s).release(job)
}

// -- The lane, end to end -------------------------------------------------------------

fn lane(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  chosen: fn(String) -> model.Model(String),
) -> fn(backlog.Submitted) -> Result(Nil, decisions.HandlerFailure) {
  fn(submitted: backlog.Submitted) {
    deliver(s, desk, submitted.key, fn(_) {
      ran(chosen(submitted.key), submitted.key)
    })
    |> worker.handled
  }
}

pub fn the_runtime_works_a_submitted_trigger_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.lane", None), lab.proceeding())
  let _ = submit(s, desk, "l-1")
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(desk, settled: runtime.nothing_follows)],
          work: lane(s, desk, fn(_) { sound() }),
        ),
        poll: duration.milliseconds(5),
      ),
    )
  assert lab.wait_until(fn() { lab.effects(s, desk) == 1 }, within: 5000)
  lab.stop_runtime(tree)
  assert store.backlog(s).aside() == Ok([])
}

fn aside_count(s: Store) -> Int {
  case store.backlog(s).aside() {
    Ok(aside) -> list.length(aside)
    Error(_) -> -1
  }
}

fn run_lane(
  s: Store,
  desk: decisions.Desk(String, decisions.Ordinary, Tx),
  work: fn(backlog.Submitted) -> Result(Nil, decisions.HandlerFailure),
  until: fn() -> Bool,
) -> Bool {
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(desk, settled: runtime.nothing_follows)],
          work:,
        ),
        poll: duration.milliseconds(5),
        attempts: 2,
      ),
    )
  let done = lab.wait_until(until, within: 10_000)
  lab.stop_runtime(tree)
  done
}

/// A trigger whose tries keep failing is set aside after `attempts`, and
/// its expectation is withdrawn in the same transaction: it ends now, with
/// its notice, and keeps every try that ran.
pub fn a_trigger_set_aside_ends_its_expectation_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.aside", None), lab.proceeding())
  let _ = submit(s, desk, "l-2")
  assert run_lane(s, desk, lane(s, desk, fn(_) { down() }), fn() {
    aside_count(s) == 1
  })
  let assert Ok(decisions.NotBegun(pending)) =
    store.transaction(s, decisions.read_record(desk, _, key: "l-2"))
  let assert Some(ending.Withdrawn(reason)) = pending.ended
  assert string.starts_with(reason, "set aside: ")
  assert list.length(pending.attempts) == 2
  assert notices_of(s, "l-2") == 1
}

/// A refusal that sets the trigger aside at once withdraws its
/// expectation too.
pub fn a_trigger_set_aside_at_once_ends_its_expectation_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.aside-now", None), lab.proceeding())
  let _ = submit(s, desk, "l-3")
  let work = fn(_) {
    Error(decisions.DeskRefused(decisions.KeyTaken("another point")))
  }
  assert run_lane(s, desk, work, fn() { aside_count(s) == 1 })
  let assert Ok(decisions.NotBegun(pending)) =
    store.transaction(s, decisions.read_record(desk, _, key: "l-3"))
  let assert Some(ending.Withdrawn(reason)) = pending.ended
  assert string.starts_with(reason, "set aside: ")
  assert notices_of(s, "l-3") == 1
}

/// A trigger whose key nothing expects, such as one decisions 0.5
/// submitted, is set aside after `attempts` like any other; there is no
/// expectation to withdraw, and the record keeps what it held.
pub fn a_trigger_whose_key_nothing_expects_is_set_aside_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("worker.aside-legacy", None), lab.proceeding())
  legacy_failed(s, desk, "l-4")
  let assert Ok(Nil) =
    store.transaction(s, store.backlog(s).submit(_, "l-4", "l-4"))
  let before = store.entries(s, "l-4")
  assert run_lane(s, desk, lane(s, desk, fn(_) { sound() }), fn() {
    aside_count(s) == 1
  })
  assert store.entries(s, "l-4") == before
  assert notices_of(s, "l-4") == 0
}
