//// The owner's round: `expect`, a precondition that can say "could not
//// check", a failed model with its evidence, and a lone worker that does
//// not loop on a redelivered trigger.

import decisions
import decisions/ending
import decisions/entry
import decisions/learning
import decisions/model
import decisions/occurrence
import decisions/store as port_types
import decisions/vocabulary.{
  Manifest, Recommendation, Ref, RuleFired, Rules, Subject, Trigger,
}
import decisions/wire
import decisions_otp/backlog
import decisions_otp/isolated
import decisions_otp/replay
import decisions_otp/runtime
import decisions_otp/store
import decisions_otp/telemetry
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import sinal
import support/lab

fn request(key: String) -> isolated.Request {
  isolated.Request(
    source: "owner_round",
    key: lab.key_of(key),
    trigger: Trigger("lab", key),
    about: Subject("person", key),
    context: Manifest(refs: [], renderer: "lab-1"),
    sources: model.recorded(context: [], reads: []),
  )
}

fn sound() -> model.Model(String) {
  model.new(fn(_, _) { Ok(answer()) })
}

fn answer() -> vocabulary.Recommendation(String) {
  Recommendation("ok", Rules("r", "1"), RuleFired("r"), [], vocabulary.no_reads)
}

fn calls(counter: store.Store, name: String) -> Int {
  lab.within(counter, store.add(_, "calls", name))
  lab.within(counter, store.rows(_, "calls"))
  |> list.count(fn(pair) { pair.1 == name })
}

/// Issue 01. "Skip this" and "could not check" are told apart.
pub fn a_precondition_says_skip_or_could_not_check_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("owner.skip", None), lab.asking("finance"))
  expect(s, desk, "k-1")
  expect(s, desk, "k-2")
  let assert Ok(isolated.Skipped("a later trigger arrived")) =
    isolated.recommend_when(
      desk,
      in: store.transaction(s, _),
      request: request("k-1"),
      model: sound(),
      holds: fn(_) { Error(isolated.Skip("a later trigger arrived")) },
    )
  let assert Error(decisions.StoreFailed(port_types.Contended("busy"))) =
    isolated.recommend_when(
      desk,
      in: store.transaction(s, _),
      request: request("k-2"),
      model: sound(),
      holds: fn(_) {
        Error(isolated.CouldNotCheck(port_types.Contended("busy")))
      },
    )
  // Neither wrote anything after its expectation.
  assert list.map(["k-1", "k-2"], fn(key) {
      list.map(store.entries(s, lab.key_of(key)), fn(stored) { stored.kind })
    })
    == [["expected"], ["expected"]]
}

/// `decisions.expect` for `key`, due within a day, about the request's
/// subject.
fn expect(s: store.Store, desk, key: String) -> Nil {
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key:,
      trigger: Trigger("lab", key),
      about: Subject("person", key),
    ))
  Nil
}

/// Issue 01, in the runtime: a precondition that could not check is
/// delivered again without counting and then recommends; one that says
/// skip ends its trigger as done.
pub fn the_runtime_retries_a_precondition_that_could_not_check_test() {
  let s = lab.start()
  let counter = lab.start()
  let desk = lab.desk(lab.point("owner.check", None), lab.asking("finance"))
  let work = fn(submitted: backlog.Submitted) {
    let holds = fn(_) {
      case submitted.key, calls(counter, submitted.key) {
        "skip-1", _ -> Error(isolated.Skip("not wanted"))
        _, n if n <= 2 ->
          Error(isolated.CouldNotCheck(port_types.Contended("busy")))
        _, _ -> Ok(Nil)
      }
    }
    case
      isolated.recommend_when(
        desk,
        in: store.transaction(s, _),
        request: request(submitted.key),
        model: sound(),
        holds:,
      )
    {
      Ok(_) -> Ok(Nil)
      Error(refusal) -> Error(decisions.DeskRefused(refusal))
    }
  }
  expect(s, desk, "check-1")
  expect(s, desk, "skip-1")
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      use Nil <- result.try(store.backlog(s).submit(tx, "check-1", ""))
      store.backlog(s).submit(tx, "skip-1", "")
    })
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(store.backlog(s), points: [], work:),
        poll: duration.milliseconds(5),
        attempts: 2,
      ),
    )
  assert lab.wait_until(
    fn() {
      list.map(store.entries(s, lab.key_of("check-1")), fn(stored) {
        stored.kind
      })
      |> list.contains("recommended")
      && store.backlog(s).claim_trigger() == Ok(None)
    },
    within: 5000,
  )
  lab.stop_runtime(tree)
  // Two contended checks with two attempts allowed: not counted, so not
  // set aside.
  assert store.backlog(s).aside() == Ok([])
}

/// Issue 02. A failed model's evidence travels to the attempt on the
/// record.
pub fn a_failed_model_s_evidence_is_on_the_attempt_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("owner.evidence", None), lab.asking("finance"))
  let exchange = Ref("provider.exchange", "e-1", "1")
  let undecodable =
    model.new(fn(_, _) {
      Error(model.Failure(
        cause: model.Undecodable("not json"),
        evidence: [exchange],
        reads: vocabulary.no_reads,
      ))
    })
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key: "ev-1",
      trigger: Trigger("lab", "ev-1"),
      about: Subject("person", "ev-1"),
    ))
  let assert Ok(isolated.Failed(failure:, attempts: [attempt])) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: request("ev-1"),
      model: isolated.model(
        undecodable,
        within: duration.seconds(1),
        heap: lab.heap(),
      ),
    )
  assert failure.evidence == [exchange]
  assert attempt.failure.evidence == [exchange]
  let assert Error(decisions.NotRecommended(attempts: [recorded])) =
    store.transaction(s, decisions.read(desk, _, occurrence: lab.key_of("ev-1")))
  assert recorded.failure.evidence == [exchange]
}

/// `expect` with `isolated.recommend`: a key superseded before its model
/// answered is `Superseded`, and nothing is written.
pub fn a_key_superseded_before_it_is_recommended_is_superseded_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("owner.expect", None), lab.asking("finance"))
  let about = Subject("person", "ex-1")
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key: "ex-1",
      trigger: Trigger("lab", "ex-1"),
      about:,
    ))
  let assert Ok(_) =
    store.transaction(s, decisions.happened(desk, _, "superseded", about:))
  let assert Ok(isolated.Ended(ending.Superseded("superseded"))) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: isolated.Request(..request("ex-1"), about:),
      model: sound(),
    )
  assert store.queue(s, "finance") == []
}

/// `expect` with `isolated.recommend`: a newer event supersedes the key
/// while its model runs. The try was taken before, so the settle answers
/// `Ended(Superseded)`, and the model's answer is not recorded: an expired
/// recommendation follows only a lapse, a withdrawal or a give-up.
pub fn a_key_superseded_while_its_model_runs_records_nothing_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("owner.during", None), lab.asking("finance"))
  let about = Subject("person", "sw-1")
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key: "sw-1",
      trigger: Trigger("lab", "sw-1"),
      about:,
    ))
  let superseding =
    model.new(fn(_, _) {
      let assert Ok(_) =
        store.transaction(s, decisions.happened(desk, _, "superseded", about:))
      Ok(answer())
    })
  let assert Ok(isolated.Ended(ending.Superseded("superseded"))) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: isolated.Request(..request("sw-1"), about:),
      model: superseding,
    )
  assert list.map(store.entries(s, lab.key_of("sw-1")), fn(stored) {
      stored.kind
    })
    == ["expected", "expired"]
  assert store.queue(s, "finance") == []
}

/// An expectation with its own deadline, and `isolated.recommend`: after
/// the deadline a failed model is `Ended(DeadlinePassed)`, and only the
/// missing expiry is written, never the failure; a model that answers late
/// is recorded, already expired.
pub fn a_key_past_its_own_deadline_is_lapsed_or_recorded_expired_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("owner.own-deadline", None), lab.asking("finance"))
  let deadline =
    timestamp.add(store.now(s), duration.minutes(1))
    |> wire.milliseconds
    |> wire.from_milliseconds
  list.each(["od-1", "od-2"], fn(key) {
    let assert Ok(Nil) =
      store.transaction(s, lab.expect_by(
        desk,
        _,
        key:,
        trigger: Trigger("lab", key),
        about: Subject("person", key),
        by: deadline,
      ))
  })
  // A model whose try was taken before the deadline and that answers after
  // it: its recommendation is kept, already expired.
  let assert Ok(isolated.Recommended(late)) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: request("od-2"),
      model: model.new(fn(_, _) {
        store.advance(s, duration.minutes(2))
        Ok(answer())
      }),
    )
  assert late.status == occurrence.Expired(ending.DeadlinePassed)
  // Past the deadline the try is never taken, so no model runs: only the
  // expiry the lost wake-up would have written; no failure.
  let before =
    store.transaction(s, decisions.read_record(desk, _, key: lab.key_of("od-1")))
  let ran = process.new_subject()
  let watched =
    model.new(fn(_, _) {
      process.send(ran, Nil)
      Error(model.failure(model.Raised("down")))
    })
  let assert Ok(isolated.Ended(ending.DeadlinePassed)) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: request("od-1"),
      model: watched,
    )
  assert process.receive(ran, 0) == Error(Nil)
  let assert Ok(decisions.NotBegun(was)) = before
  assert store.transaction(s, decisions.read_record(
      desk,
      _,
      key: lab.key_of("od-1"),
    ))
    == Ok(decisions.NotBegun(
      occurrence.Pending(..was, ended: Some(ending.DeadlinePassed)),
    ))
  assert store.queue(s, "finance") == []
}

/// A record shaped expected, expired, recommended (the wake-up came before
/// the late model) exports as an example and replays in parallel: it
/// starts expired, so nothing was let through and it is not judged.
pub fn a_late_recommendation_replays_as_unjudged_test() {
  let s = lab.start()
  let desk =
    lab.desk(lab.point("owner.late-replay", None), lab.asking("finance"))
  let deadline =
    timestamp.add(store.now(s), duration.minutes(1))
    |> wire.milliseconds
    |> wire.from_milliseconds
  let assert Ok(Nil) =
    store.transaction(s, lab.expect_by(
      desk,
      _,
      key: "lr-1",
      trigger: Trigger("lab", "lr-1"),
      about: Subject("person", "lr-1"),
      by: deadline,
    ))
  // The try is taken before the deadline; the wake-up expires the record
  // while the model runs, and the model answers after it.
  let assert Ok(isolated.Recommended(late)) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: request("lr-1"),
      model: model.new(fn(_, _) {
        store.advance(s, duration.minutes(2))
        let assert Ok(decisions.LapsedBefore(_)) =
          store.transaction(s, decisions.wake(
            desk,
            _,
            occurrence: lab.key_of("lr-1"),
          ))
        Ok(answer())
      }),
    )
  let assert ["expected", "expired", "recommended"] =
    list.map(late.entries, fn(e) { entry.kind(e.event) })
  let archive =
    learning.Archive(
      render: fn(_) { Ok("prompt") },
      reads: fn(_) { [] },
      content: fn(_) { Ok("") },
    )
  let assert Ok(example) =
    learning.example(late, as_of: store.now(s), from: archive)
  assert replay.replay(
      [example, example],
      sound(),
      same: fn(a, b) { a == b },
      across: 2,
    )
    == learning.Replay(tally: learning.nothing, unanswered: [])
}

/// A worker on an expected key that a newer event superseded before it was
/// recommended: the shipped helper answers `Ended(Superseded)`, `work`
/// acknowledges it with `Ok(Nil)`, and the trigger is done, neither dropped
/// as refused nor set aside.
pub fn a_worker_acknowledges_a_trigger_superseded_before_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("owner.dropped", None), lab.asking("finance"))
  let about = Subject("person", "dr-1")
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      use Nil <- result.try(
        lab.expect(
          desk,
          tx,
          key: "dr-1",
          trigger: Trigger("lab", "dr-1"),
          about:,
        )
        |> result.map_error(decisions.describe),
      )
      store.backlog(s).submit(tx, "dr-1", "")
      |> result.map_error(port_types.describe)
    })
  let assert Ok(_) =
    store.transaction(s, decisions.happened(desk, _, "superseded", about:))
  let dropped = process.new_subject()
  let attachment =
    sinal.observe(telemetry.job_dropped(), fn(_, metadata) {
      // The superseded record's settlement notice goes to the follower,
      // as `NotBegun`; this test is about the trigger.
      case metadata.queue {
        telemetry.TriggerQueue -> process.send(dropped, metadata)
        _ -> Nil
      }
    })
  let worked = process.new_subject()
  let worked_attachment =
    sinal.observe(telemetry.trigger_worked(), fn(_, about) {
      process.send(worked, about.occurrence)
    })
  let answered = process.new_subject()
  let work = fn(submitted: backlog.Submitted) {
    let attempted =
      isolated.recommend(
        desk,
        in: store.transaction(s, _),
        request: isolated.Request(..request(submitted.key), about:),
        model: sound(),
      )
    process.send(answered, attempted)
    case attempted {
      Ok(isolated.Ended(_)) -> Ok(Nil)
      other -> Error(decisions.ApplicationFailed(string.inspect(other)))
    }
  }
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(desk, settled: runtime.nothing_follows)],
          work:,
        ),
        poll: duration.milliseconds(5),
      ),
    )
  let assert Ok(attempted) = process.receive(answered, 5000)
  // The worker finished the trigger: wait for it before stopping the
  // runtime, which could otherwise kill the worker while it holds the claim.
  let assert Ok("dr-1") = process.receive(worked, 5000)
  lab.stop_runtime(tree)
  let _ = sinal.detach(attachment)
  let _ = sinal.detach(worked_attachment)
  assert attempted == Ok(isolated.Ended(ending.Superseded("superseded")))
  assert process.receive(dropped, 0) == Error(Nil)
  assert store.backlog(s).aside() == Ok([])
  // With no worker left, nothing holds a claim: no trigger remains.
  assert store.backlog(s).claim_trigger() == Ok(None)
}

/// Issue 16. One worker, one trigger that keeps ending `Redeliver`: the
/// other triggers are worked, and the stuck one's deliveries are spaced
/// by at least two polls.
pub fn a_lone_worker_does_not_loop_on_a_redelivered_trigger_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("owner.lone", None), lab.proceeding())
  let tries = process.new_subject()
  let work = fn(submitted: backlog.Submitted) {
    case submitted.key {
      "stuck" -> {
        process.send(tries, monotonic_us() / 1000)
        Error(
          decisions.DeskRefused(
            decisions.StoreFailed(port_types.Contended("busy")),
          ),
        )
      }
      key ->
        store.transaction(s, lab.recommend(
          desk,
          _,
          key,
          about: lab.ana,
          output: "ok",
          by: Rules("r", "1"),
          score: 1.0,
        ))
        |> result.replace(Nil)
        |> result.map_error(decisions.DeskRefused)
    }
  }
  let assert Ok(Nil) =
    store.transaction(s, fn(tx) {
      use Nil <- result.try(store.backlog(s).submit(tx, "stuck", ""))
      list.try_each(lab.numbers(1, 5), fn(n) {
        store.backlog(s).submit(tx, "t-" <> int.to_string(n), "")
      })
    })
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(desk, settled: runtime.nothing_follows)],
          work:,
        ),
        workers: 1,
        poll: duration.milliseconds(20),
      ),
    )
  assert lab.wait_until(fn() { lab.effects(s, desk) == 5 }, within: 5000)
  // Watch a few more redeliveries of the stuck one.
  let times = collect(tries, 4, [])
  lab.stop_runtime(tree)
  assert list.length(times) == 4
  list.window_by_2(list.reverse(times))
  |> list.each(fn(pair) {
    assert pair.1 - pair.0 >= 40
  })
  assert store.backlog(s).aside() == Ok([])
}

fn collect(
  subject: process.Subject(Int),
  count: Int,
  so_far: List(Int),
) -> List(Int) {
  case count {
    0 -> so_far
    _ ->
      case process.receive(subject, 5000) {
        Ok(at) -> collect(subject, count - 1, [at, ..so_far])
        Error(Nil) -> so_far
      }
  }
}

@external(erlang, "decisions_otp_ffi", "monotonic_us")
fn monotonic_us() -> Int
