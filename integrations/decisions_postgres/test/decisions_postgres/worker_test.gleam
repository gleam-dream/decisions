//// The thin worker (`decisions_otp/worker`, which knows no store) on
//// PostgreSQL, with `decisions_postgres.refusing` as its transaction; and
//// the Grind recipe: a job that carries the key, admitted with the
//// expectation in one transaction, whose handler is `worker.work` and
//// whose budget is the try's own (`GaveUp` on the last attempt).

import decisions
import decisions/ending
import decisions/model
import decisions/store as decisions_store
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
import pog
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

/// How many times a job is delivered again without an outcome before it is
/// discarded.
const snooze_limit = 2

/// How many times more a job may be snoozed because the withdrawal before
/// its discard did not commit. Grind ends a job snoozed past its
/// `max_snoozes` without asking the handler, so these are kept apart from
/// `snooze_limit`; if every one fails, the expectation lapses at its
/// deadline.
const withdrawal_snoozes = 20

fn text() -> worker.Codec(String) {
  worker.codec(worker.infallible(json.string), decode.string)
}

/// A Grind worker for jobs that carry an expected key: what `work` returns
/// is acted on as `decisions.handling` says, as the OTP runtime does.
/// `Redeliver` snoozes, which uses no attempt; `Backoff` counts the
/// attempt. Every discard (a `SetAside` or `Drop` refusal, the snooze
/// limit, a `Backoff` on the last attempt) first withdraws the key's open
/// expectation with the reason, in a transaction of its own that commits
/// before the job is discarded, so the record ends at once, with its
/// notice, instead of lapsing at its deadline.
fn trigger_worker(
  id: String,
  pool: decisions_postgres.Pool,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  work: fn(String) -> Result(Nil, decisions.HandlerFailure),
) -> worker.Worker(String, String, String) {
  worker.responding(id, input: text(), output: text(), handle: fn(context, key) {
    case work(key) {
      Ok(Nil) -> worker.Succeeded("done")
      Error(failure) -> {
        let reason = string.inspect(failure)
        let last = worker.attempt(context) >= worker.max_attempts(context)
        let snoozed_out = worker.snooze_count(context) >= snooze_limit
        case decisions.handling(failure) {
          decisions.Redeliver if snoozed_out ->
            discard(pool, desk, key, "delivered again without an outcome")
          decisions.Redeliver ->
            worker.Snoozed(after: duration.milliseconds(10), reason:)
          decisions.Backoff if last -> discard(pool, desk, key, reason)
          decisions.Backoff -> worker.Failed(reason)
          decisions.SetAside | decisions.Drop ->
            discard(pool, desk, key, reason)
        }
      }
    }
  })
  |> worker.with_error_codec(text())
  |> worker.with_queue(decisions_postgres.default_queue)
  |> worker.with_max_attempts(attempts)
  // Room past the limit for withdrawals that do not commit, so the handler
  // discards before Grind would end the job.
  |> worker.with_max_snoozes(snooze_limit + withdrawal_snoozes)
  |> worker.with_retry_policy(fn(_, _) {
    worker.RetryAfter(duration.milliseconds(10))
  })
}

/// Withdraw `key`'s open expectation with the reason, then discard the
/// job. A key that is begun, ended or expected by nothing is left as it
/// is. When the withdrawal does not commit, the job is snoozed and
/// delivered again instead.
fn discard(
  pool: decisions_postgres.Pool,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  key: String,
  reason: String,
) -> worker.Response(String, String) {
  let withdrawn =
    decisions_postgres.refusing(pool, fn(tx) {
      case decisions.read_record(desk, tx, key:) {
        Ok(decisions.NotBegun(pending))
          if pending.expected && pending.ended == option.None
        ->
          decisions.withdraw_expectation(
            desk,
            tx,
            key:,
            reason: "set aside: " <> reason,
          )
          |> result.replace(Nil)
        Ok(_) -> Ok(Nil)
        Error(refusal) -> Error(refusal)
      }
    })
  case withdrawn {
    Ok(Nil) -> worker.Discarded(reason)
    Error(failure) ->
      worker.Snoozed(
        after: duration.milliseconds(10),
        reason: "not withdrawn: " <> string.inspect(failure),
      )
  }
}

/// The registration job: its input is the key. `fails_until` is the try
/// number from which the model answers.
fn register(
  pool: decisions_postgres.Pool,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  fails_until: fn(String) -> Int,
) -> worker.Worker(String, String, String) {
  trigger_worker("test.register", pool, desk, fn(key) {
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
  })
}

/// Admit `key`: the expectation and its job, in one transaction.
fn admit(
  env: kit.Env,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  registering: worker.Worker(String, String, String),
  key: String,
) -> Nil {
  let assert Ok(_) =
    kit.own(env, fn(tx) {
      use _ <- result.try(
        decisions.expect(desk, tx, key:, expectation: expectation(key))
        |> result.map_error(decisions.describe),
      )
      grind.submit_in(
        env.jobs,
        decisions_postgres.connection(tx),
        job.new(registering, key)
          |> job.with_id(worker.id(registering) <> ":" <> key),
      )
      |> result.map_error(grind.describe_submit_error)
    })
  Nil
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
  admit(env, desk, registering, recovers)
  admit(env, desk, registering, never)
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

/// Every discard of a job that carries an expected key withdraws the
/// expectation before the job is discarded: a refusal that sets it aside,
/// the snooze limit, and a `Backoff` on the last attempt.
pub fn a_discarded_grind_job_withdraws_its_expectation_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("grind_discard"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let config = kit.pool_config(20)
  let pool = decisions_postgres.pool(config.pool_name)
  let failing = fn(id, failure) {
    trigger_worker(id, pool, desk, fn(_) { Error(failure) })
  }
  let jobs = [
    failing(
      "test.aside",
      decisions.DeskRefused(decisions.KeyTaken("another point")),
    ),
    failing(
      "test.snoozed",
      decisions.DeskRefused(
        decisions.StoreFailed(decisions_store.Contended("busy")),
      ),
    ),
    failing("test.exhausted", decisions.ApplicationFailed("down")),
  ]
  let configure = fn(config) { list.fold(jobs, config, grind.with_worker) }
  use env <- kit.run_configured_on(
    name,
    store,
    config,
    kit.delivering(),
    configure,
  )
  let keyed = list.map(jobs, fn(job) { #(job, kit.tag(worker.id(job))) })
  list.each(keyed, fn(pair) { admit(env, desk, pair.0, pair.1) })
  list.each(keyed, fn(pair) {
    let #(job, key) = pair
    let assert [#("discarded", _)] = kit.finished_jobs(env, worker.id(job))
    let assert Ok(decisions.NotBegun(pending)) =
      kit.tx(env, decisions.read_record(desk, _, key:))
    let assert Some(ending.Withdrawn(reason)) = pending.ended
    assert string.starts_with(reason, "set aside: ")
  })
  kit.check(env, [desk])
}

/// Hold `key`'s row lock until `release` is called, so every withdrawal
/// waits out the store's lock timeout and fails `Contended`.
fn hold(env: kit.Env, key: String) -> fn() -> Nil {
  let tag = kit.tag("hold")
  process.spawn_unlinked(fn() {
    let _ =
      pog.query("SELECT pg_sleep(30)::text /* " <> tag <> " */ FROM (
           SELECT 1 FROM decisions_occurrences WHERE id = $1 FOR UPDATE) AS l")
      |> pog.parameter(pog.text(key))
      |> pog.timeout(35_000)
      |> pog.execute(env.db)
    Nil
  })
  let holding = fn(event) {
    kit.scalar(
      env.db,
      "SELECT count(*) FROM pg_stat_activity
       WHERE wait_event = $2 AND query LIKE $1",
      [pog.text("%" <> tag <> "%"), pog.text(event)],
      decode.int,
    )
  }
  let assert True = kit.eventually(5000, fn() { holding("PgSleep") == 1 })
  fn() {
    let _ =
      kit.scalar(
        env.db,
        "SELECT count(pg_cancel_backend(pid)) FROM pg_stat_activity
         WHERE query LIKE $1 AND pid <> pg_backend_pid()",
        [pog.text("%" <> tag <> "%")],
        decode.int,
      )
    Nil
  }
}

fn snoozes(env: kit.Env, worker_id: String) -> Int {
  kit.scalar(
    env.db,
    "SELECT coalesce(max(snooze_count), 0) FROM \""
      <> env.schema
      <> "\".grind_jobs WHERE worker_id = $1",
    [pog.text(worker_id)],
    decode.int,
  )
}

/// A withdrawal that keeps failing is retried past the snooze limit: the
/// job is not ended by Grind's own limit while the expectation is open,
/// and it is discarded once the withdrawal commits.
pub fn a_failed_withdrawal_is_retried_past_the_snooze_limit_test() {
  let #(name, store) = kit.store()
  let store =
    decisions_postgres.with_lock_timeout(store, Some(kit.lock_timeout(50)))
  let spec = kit.Spec(..kit.spec("grind_withdraw"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let config = kit.pool_config(20)
  let pool = decisions_postgres.pool(config.pool_name)
  let busy =
    trigger_worker("test.withdraw_retried", pool, desk, fn(_) {
      Error(
        decisions.DeskRefused(
          decisions.StoreFailed(decisions_store.Contended("busy")),
        ),
      )
    })
  use env <- kit.run_configured_on(
    name,
    store,
    config,
    kit.delivering(),
    grind.with_worker(_, busy),
  )
  let key = kit.tag("withdraw_retried")
  let assert Ok(decisions.Open(_)) =
    kit.tx(env, decisions.expect(desk, _, key:, expectation: expectation(key)))
  let release = hold(env, key)
  let assert Ok(_) =
    kit.own(env, fn(tx) {
      grind.submit_in(
        env.jobs,
        decisions_postgres.connection(tx),
        job.new(busy, key) |> job.with_id(worker.id(busy) <> ":" <> key),
      )
    })
  // Past the limit, and past one withdrawal snooze more than the limit.
  let assert True =
    kit.eventually(10_000, fn() {
      snoozes(env, worker.id(busy)) >= snooze_limit + 2
      || kit.jobs(env, worker.id(busy))
      |> list.any(fn(job) {
        !list.contains(["queued", "scheduled", "retryable", "executing"], job.0)
      })
    })
  release()
  let assert [#("discarded", _)] = kit.finished_jobs(env, worker.id(busy))
  let assert Ok(decisions.NotBegun(pending)) =
    kit.tx(env, decisions.read_record(desk, _, key:))
  let assert Some(ending.Withdrawn(reason)) = pending.ended
  assert string.starts_with(reason, "set aside: ")
}
