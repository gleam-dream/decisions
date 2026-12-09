//// The thin worker (`decisions_otp/worker`, which knows no store) on
//// PostgreSQL, with `decisions_postgres.refusing` as its transaction; and
//// the Grind recipe: a job that carries the key, admitted with the
//// expectation in one transaction, whose handler is `worker.work` and
//// whose budget is the try's own (`GaveUp` on the last attempt).

import decisions
import decisions/ending
import decisions/model
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Subject}
import decisions_otp/telemetry
import decisions_otp/worker as thin
import decisions_postgres
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import grind
import grind/job
import grind/worker
import kit
import sinal

fn about(key: String) -> vocabulary.Subject {
  Subject("person", key)
}

fn expectation(key: String) -> decisions.Expectation {
  decisions.expectation(
    trigger: vocabulary.Trigger("test", key),
    about: about(key),
    recommend_by: decisions.Within(duration.hours(1)),
  )
}

/// A recommendation whose output names its point, as the kit's effects
/// want.
fn answer(
  desk: decisions.Desk(String, k, tx),
  key: String,
) -> decisions.Outcome(String) {
  decisions.Recommend(decisions.proposal(
    trigger: vocabulary.Trigger("test", key),
    about: about(key),
    context: Manifest(refs: [], renderer: "test-1"),
    recommending: Recommendation(
      output: decisions.name(decisions.point_of(desk)) <> "@" <> key,
      by: Rules("test", "1"),
      explanation: RuleFired("test"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  ))
}

fn down() -> model.Failure {
  model.failure(model.Raised("down"))
}

fn kinds(env: kit.Env, key: String) -> List(String) {
  let assert Ok(stored) =
    kit.within(env, decisions_postgres.port(env.store).load(_, key))
  list.map(stored, fn(entry) { entry.kind })
}

pub fn the_worker_s_paths_on_postgresql_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("thin"), policy: kit.proceed(), superseded_by: [
      "closed",
    ])
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let expect = fn(key) {
    let assert Ok(decisions.Open(_)) =
      kit.tx(env, decisions.expect(desk, _, key:, expectation: expectation(key)))
    Nil
  }
  let work = fn(key, try) {
    thin.work(
      desk,
      in: decisions_postgres.refusing(env.pool, _),
      source: "worker_test",
      key:,
      try:,
    )
  }
  // Fail, then recommend.
  let reports = process.new_subject()
  let attachment =
    sinal.observe(telemetry.model_failed(), fn(_, metadata) {
      process.send(reports, metadata)
    })
  let retried = kit.tag("retried")
  expect(retried)
  let assert Ok(thin.Settled(
    outcome: decisions.Failed(_),
    standing: decisions.Open(next),
    ..,
  )) = work(retried, fn(_) { thin.Ran(decisions.Failed(down())) })
  assert decisions.attempt_number(next) == 2
  let _ = sinal.detach(attachment)
  let assert Ok(report) = process.receive(reports, 1000)
  assert report.occurrence == retried
  assert report.point == spec.name
  assert report.failure == telemetry.ModelRaised
  let assert Ok(thin.Settled(standing: decisions.Recommended(known), ..)) =
    work(retried, fn(_) { thin.Ran(answer(desk, retried)) })
  let assert [_] = known.attempts
  assert kit.effects_of(env.db, retried) == 1
  // Delivered again: found, nothing runs.
  let assert Ok(thin.Found(decisions.Recommended(_))) =
    work(retried, fn(_) { panic as "ran a done key" })
  // Gave up.
  let gave_up = kit.tag("gave_up")
  expect(gave_up)
  let assert Ok(thin.Settled(standing: decisions.Ended(ending.GaveUp(_)), ..)) =
    work(gave_up, fn(_) { thin.Ran(decisions.GaveUp(down())) })
  assert kinds(env, gave_up) == ["expected", "attempt_failed", "expired"]
  // Could not start: nothing written.
  let not_started = kit.tag("not_started")
  expect(not_started)
  assert work(not_started, fn(_) { thin.NotStarted("no input") })
    == Ok(thin.Postponed("no input"))
  assert kinds(env, not_started) == ["expected"]
  // Stopped: the expectation is withdrawn with the reason.
  let stopped = kit.tag("stopped")
  expect(stopped)
  let assert Ok(thin.Stopped(
    standing: decisions.Ended(ending.Withdrawn("the input was deleted")),
    ..,
  )) = work(stopped, fn(_) { thin.Stop("the input was deleted") })
  assert kinds(env, stopped) == ["expected", "expired"]
  // Superseded while the try ran: its recommendation is not kept.
  let superseded = kit.tag("superseded")
  expect(superseded)
  let assert Ok(thin.Settled(
    outcome: decisions.Recommend(_),
    standing: decisions.Ended(ending.Superseded("closed")),
    ..,
  )) =
    work(superseded, fn(_) {
      let assert Ok(_) =
        kit.tx(env, decisions.happened(
          desk,
          _,
          "closed",
          about: about(superseded),
        ))
      thin.Ran(answer(desk, superseded))
    })
  assert kinds(env, superseded) == ["expected", "expired"]
  assert kit.effects_of(env.db, superseded) == 0
  kit.check(env, [desk])
}

// -- The Grind recipe ---------------------------------------------------------------

const attempts = 3

fn text() -> worker.Codec(String) {
  worker.codec(worker.infallible(json.string), decode.string)
}

/// A delivery as Grind wants it: what `decisions.handling` says, as the
/// OTP runtime does.
fn response(handled: Result(Nil, decisions.HandlerFailure)) {
  case handled {
    Ok(Nil) -> worker.Succeeded("done")
    Error(failure) ->
      case decisions.handling(failure) {
        decisions.Redeliver | decisions.Backoff ->
          worker.Failed(string.inspect(failure))
        decisions.SetAside | decisions.Drop ->
          worker.Discarded(string.inspect(failure))
      }
  }
}

/// The registration job: its input is the key. `fails_until` is the try
/// number from which the model answers.
fn register(
  pool: decisions_postgres.Pool,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  fails_until: fn(String) -> Int,
) -> worker.Worker(String, String, String) {
  worker.responding(
    "test.register",
    input: text(),
    output: text(),
    handle: fn(_, key) {
      thin.work(
        desk,
        in: decisions_postgres.refusing(pool, _),
        source: "worker_test",
        key:,
        try: fn(attempt) {
          let number = decisions.attempt_number(attempt)
          thin.Ran(case number >= fails_until(key), number >= attempts {
            True, _ -> answer(desk, key)
            False, False -> decisions.Failed(down())
            // The last attempt Grind gives: give up, so the expectation
            // ends with the failure instead of lapsing.
            False, True -> decisions.GaveUp(down())
          })
        },
      )
      |> thin.handled
      |> response
    },
  )
  |> worker.with_error_codec(text())
  |> worker.with_queue(decisions_postgres.default_queue)
  |> worker.with_max_attempts(attempts)
  |> worker.with_retry_policy(fn(_, _) {
    worker.RetryAfter(duration.milliseconds(10))
  })
}

pub fn a_grind_job_that_carries_the_key_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("grind_thin"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let recovers = kit.tag("recovers")
  let never = kit.tag("never")
  let fails_until = fn(key) {
    case key == recovers {
      True -> 2
      False -> 99
    }
  }
  let config = kit.pool_config(20)
  let pool = decisions_postgres.pool(config.pool_name)
  let registering = register(pool, desk, fails_until)
  let configure = grind.with_worker(_, registering)
  use env <- kit.run_configured_on(
    name,
    store,
    config,
    kit.delivering(),
    configure,
  )
  // Admission: the expectation and its job, in one transaction.
  list.each([recovers, never], fn(key) {
    let assert Ok(_) =
      kit.own(env, fn(tx) {
        use _ <- result.try(
          decisions.expect(desk, tx, key:, expectation: expectation(key))
          |> result.map_error(decisions.describe),
        )
        grind.submit_in(
          env.jobs,
          decisions_postgres.connection(tx),
          job.new(registering, key) |> job.with_id("register:" <> key),
        )
        |> result.map_error(grind.describe_submit_error)
      })
  })
  let assert [#("succeeded", _), #("succeeded", _)] =
    kit.finished_jobs(env, "test.register")
  let assert Ok(decisions.Begun(known)) =
    kit.tx(env, decisions.read_record(desk, _, key: recovers))
  let assert [_] = known.attempts
  assert kit.effects_of(env.db, recovers) == 1
  let assert Ok(decisions.NotBegun(pending)) =
    kit.tx(env, decisions.read_record(desk, _, key: never))
  let assert Some(ending.GaveUp(_)) = pending.ended
  assert list.length(pending.attempts) == attempts
  kit.check(env, [desk])
}
