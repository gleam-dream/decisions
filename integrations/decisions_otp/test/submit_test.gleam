//// A trigger's door (ADR 0101): `runtime.submit` expects its key and
//// queues its job once; `runtime.handled` says what `decisions.work`
//// answered; a trigger set aside abandons its key; `store.expectations`
//// lists the keys still expected.

import decisions
import decisions/ending
import decisions/model
import decisions/occurrence
import decisions/page
import decisions/store as port_types
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions_otp/backlog
import decisions_otp/runtime
import decisions_otp/store
import decisions_otp/telemetry
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import sinal
import support/lab

fn expectation(key: String) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("lab", key),
    about: lab.ana,
    recommend_by: decisions.Within(duration.hours(1)),
    tries: lab.tries(3),
  )
}

fn submit(s: store.Store, desk, key: String) {
  store.transaction(s, runtime.submit(
    store.backlog(s),
    _,
    desk,
    key: lab.key_of(key),
    expectation: expectation(key),
    payload: "p-" <> key,
  ))
}

fn queued(s: store.Store) -> List(decisions.Key) {
  case store.backlog(s).claim_trigger() {
    Ok(Some(found)) -> {
      store.backlog(s).release(found.job)
      let received = backlog.as_job(found, backlog.TriggerJob)
      let assert Ok(True) =
        store.transaction(s, store.backlog(s).move(_, received, backlog.Remove))
      [found.job.key, ..queued(s)]
    }
    _ -> []
  }
}

pub fn submit_expects_the_key_and_queues_its_job_once_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.once", None), lab.proceeding())
  let assert Ok(decisions.Open(first)) = submit(s, desk, "k-1")
  assert decisions.attempt_number(first) == 1
  // Admitted again, the key is expected already: no second job.
  let assert Ok(decisions.Open(_)) = submit(s, desk, "k-1")
  assert list.map(store.entries(s, lab.key_of("k-1")), fn(stored) {
      stored.kind
    })
    == ["expected"]
  assert queued(s) == [lab.key_of("k-1")]
}

/// Eight processes admit one trigger at once, each in its own
/// transaction: the key's lock lets one of them expect it and queue its
/// job, and the others find it expected.
pub fn submits_racing_on_one_key_queue_one_job_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.race", None), lab.proceeding())
  let ready = process.new_subject()
  let answers = process.new_subject()
  list.each(lab.numbers(1, 8), fn(_) {
    process.spawn(fn() {
      let go = process.new_subject()
      process.send(ready, go)
      let _ = process.receive(go, 5000)
      process.send(answers, submit(s, desk, "k-race"))
    })
  })
  let gates =
    list.map(lab.numbers(1, 8), fn(_) {
      let assert Ok(go) = process.receive(ready, 5000)
      go
    })
  list.each(gates, process.send(_, Nil))
  let answered =
    list.map(lab.numbers(1, 8), fn(_) {
      let assert Ok(answer) = process.receive(answers, 5000)
      answer
    })
  assert list.all(answered, fn(answer) {
    case answer {
      Ok(decisions.Open(_)) -> True
      _ -> False
    }
  })
  assert list.map(store.entries(s, lab.key_of("k-race")), fn(stored) {
      stored.kind
    })
    == ["expected"]
  assert queued(s) == [lab.key_of("k-race")]
}

pub fn submit_queues_nothing_for_a_key_that_is_not_open_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.done", None), lab.proceeding())
  let assert Ok(decisions.Recommended(_)) =
    store.transaction(s, lab.recommend(
      desk,
      _,
      "k-2",
      about: lab.ana,
      output: "done",
      by: Rules("r", "1"),
      score: 1.0,
    ))
    |> fn(made) {
      case made {
        Ok(known) -> Ok(decisions.Recommended(known))
        Error(refusal) -> Error(refusal)
      }
    }
  let assert Ok(decisions.Recommended(_)) = submit(s, desk, "k-2")
  // Another trigger under a key expected for another one is refused, and
  // nothing is queued.
  let assert Ok(decisions.Open(_)) = submit(s, desk, "k-3")
  let _ = queued(s)
  let assert Error(decisions.ExpectedOtherwise(..)) =
    store.transaction(s, runtime.submit(
      store.backlog(s),
      _,
      desk,
      key: lab.key_of("k-3"),
      expectation: decisions.expectation(
        trigger: Trigger("lab", "another"),
        about: lab.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: lab.tries(3),
      ),
      payload: "",
    ))
  assert queued(s) == []
}

pub fn handled_says_what_work_answered_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.handled", None), lab.proceeding())
  let assert Ok(decisions.Open(_)) = submit(s, desk, "k-4")
  let failed =
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: lab.key_of("k-4"),
      try: fn(_) { decisions.Failed(model.failure(model.Raised("down"))) },
    )
  let assert Ok(runtime.Again(failures: 1, reason:)) = runtime.handled(failed)
  assert string.contains(reason, "try 2")
  let recommended =
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: lab.key_of("k-4"),
      try: fn(_) {
        decisions.Recommend(decisions.proposal(
          context: Manifest(refs: [], renderer: "lab-1"),
          recommending: Recommendation(
            "ok",
            Rules("r", "1"),
            RuleFired("r"),
            [],
            vocabulary.no_reads,
          ),
        ))
      },
    )
  let assert Ok(decisions.Made(..)) = recommended
  assert runtime.handled(recommended) == Ok(runtime.Done)
  let abandoned =
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: lab.key_of("nothing-expects-this"),
      try: fn(_) { decisions.Abandon("unreachable") },
    )
  assert runtime.handled(abandoned)
    == Error(decisions.DeskRefused(decisions.NotExpected))
  let assert Ok(decisions.Open(_)) = submit(s, desk, "k-5")
  let ended =
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: lab.key_of("k-5"),
      try: fn(_) { decisions.Abandon("the input is gone") },
    )
  let assert Ok(decisions.Tried(
    standing: decisions.Ended(ending.Abandoned("the input is gone")),
    outcome: decisions.Abandon("the input is gone"),
    ..,
  )) = ended
  assert runtime.handled(ended) == Ok(runtime.Done)
}

/// A trigger whose tries keep failing is delivered again until the
/// expectation's tries are spent, whatever the job's attempts: the key
/// ends given up with the last failure, with one notice, and the job is
/// done, not set aside. The job's attempts count only what is not a try.
pub fn a_failed_try_counts_against_the_tries_not_the_attempts_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.tries", None), lab.proceeding())
  let assert Ok(decisions.Open(_)) = submit(s, desk, "k-7")
  let down = model.failure(model.Raised("down"))
  let work = fn(submitted: backlog.Submitted) {
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: submitted.key,
      try: fn(_) { decisions.Failed(down) },
    )
    |> runtime.handled
  }
  let worked = process.new_subject()
  let attachment =
    sinal.observe(telemetry.trigger_worked(), fn(_, about) {
      process.send(worked, about.occurrence)
    })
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
  // The trigger is finished once the tries gave up.
  let assert Ok("k-7") = process.receive(worked, 5000)
  lab.stop_runtime(tree)
  let _ = sinal.detach(attachment)
  assert queued(s) == []
  let assert Ok(decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.GaveUp(gave_up)),
    attempts:,
    ..,
  ))) =
    store.transaction(s, decisions.read_record(desk, _, key: lab.key_of("k-7")))
  assert gave_up.cause == down.cause
  assert list.length(attempts) == 3
  assert store.backlog(s).aside() == Ok([])
  assert list.length(store.notices(s)) == 1
}

/// A trigger whose work keeps failing outside its try is set aside after
/// its attempts, and its key's expectation is abandoned in the same
/// transaction, with the reason: it ends now, with its notice, instead of
/// lapsing silently.
pub fn a_trigger_set_aside_abandons_its_key_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.aside", None), lab.proceeding())
  let other = lab.desk(lab.point("submit.other", None), lab.proceeding())
  let assert Ok(decisions.Open(_)) = submit(s, desk, "k-6")
  let work = fn(_: backlog.Submitted) {
    Error(decisions.ApplicationFailed("the inbox is down"))
  }
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [
            runtime.point(other, settled: runtime.nothing_follows),
            runtime.point(desk, settled: runtime.nothing_follows),
          ],
          work:,
        ),
        poll: duration.milliseconds(5),
        attempts: 2,
      ),
    )
  assert lab.wait_until(
    fn() {
      case store.backlog(s).aside() {
        Ok([_]) -> True
        _ -> False
      }
    },
    within: 5000,
  )
  lab.stop_runtime(tree)
  let assert Ok(decisions.NotBegun(occurrence.Pending(
    ended: Some(ending.Abandoned(reason)),
    attempts:,
    ..,
  ))) =
    store.transaction(s, decisions.read_record(desk, _, key: lab.key_of("k-6")))
  assert reason == "set aside: the inbox is down"
  assert attempts == []
  assert list.map(store.entries(s, lab.key_of("k-6")), fn(stored) {
      stored.kind
    })
    == ["expected", "expired"]
  assert list.length(store.notices(s)) == 1
}

/// `store.expectations` lists a point's keys that have not begun, the
/// soonest `recommend_by` first, page by page; one recommended or ended
/// leaves the list.
pub fn expectations_lists_the_keys_still_expected_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("submit.listed", None), lab.proceeding())
  let name = decisions.name(decisions.point_of(desk))
  let expect_within = fn(key, minutes) {
    let assert Ok(_) =
      store.transaction(s, decisions.expect(
        desk,
        _,
        key: lab.key_of(key),
        expectation: decisions.expectation(
          trigger: Trigger("lab", key),
          about: lab.ana,
          recommend_by: decisions.Within(duration.minutes(minutes)),
          tries: lab.tries(3),
        ),
      ))
    Nil
  }
  expect_within("late", 30)
  expect_within("soon", 10)
  expect_within("middle", 20)
  expect_within("gone", 15)
  let assert Ok(decisions.Tried(standing: decisions.Open(_), ..)) =
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: lab.key_of("middle"),
      try: fn(_) { decisions.Failed(model.failure(model.Raised("down"))) },
    )
  let assert Ok(decisions.Tried(standing: decisions.Ended(_), ..)) =
    decisions.work(
      desk,
      in: store.transaction(s, _),
      key: lab.key_of("gone"),
      try: fn(_) { decisions.Abandon("moot") },
    )
  let first =
    store.expectations(s, point: name, limit: page.size(2), after: None)
  assert list.map(first, fn(listed) { decisions.key_to_string(listed.key) })
    == ["soon", "middle"]
  let assert [soon, middle] = first
  assert soon.trigger == Some(Trigger("lab", "soon"))
  assert soon.subject == lab.ana
  assert soon.failures == None
  assert middle.failures
    == option.from_result(port_types.failures(
      count: 1,
      last: model.Raised("down"),
    ))
  let next =
    store.expectations(s, point: name, limit: page.size(2), after: Some(middle))
  assert list.map(next, fn(listed) { decisions.key_to_string(listed.key) })
    == ["late"]
  assert store.expectations(
      s,
      point: "submit.elsewhere",
      limit: page.size(5),
      after: None,
    )
    == []
}
