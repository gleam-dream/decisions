//// What a delivery job writes when it ends without success, while the
//// database refuses that write. The row set aside and the job's ending
//// commit together or not at all, so a refused write never leaves an ended
//// job beside a row still pending, and nobody told.

import decisions
import decisions/store.{Awaiting, Head, Stored, Unavailable}
import decisions_postgres
import decisions_postgres/queue
import decisions_postgres/telemetry
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import kit
import pog
import sinal

/// Refuse the first update that sets one of `point`'s rows of `table`
/// aside, as a lock timeout would, and accept every later one. Returns the
/// sequence that counts the tries: a rollback does not undo it.
fn refuse_once(env: kit.Env, table: String, point: String) -> String {
  let name = "refuse_aside_" <> int.to_string(kit.unique())
  let run = fn(sql) {
    let assert Ok(_) = pog.query(sql) |> pog.execute(env.db)
    Nil
  }
  run("CREATE SEQUENCE " <> name)
  run("CREATE FUNCTION " <> name <> "_check() RETURNS trigger
         LANGUAGE plpgsql AS $$ BEGIN
         IF nextval('" <> name <> "') = 1 THEN
           RAISE EXCEPTION USING ERRCODE = 'lock_not_available',
             MESSAGE = 'canceling statement due to lock timeout';
         END IF;
         RETURN NEW; END $$")
  run("CREATE TRIGGER " <> name <> " BEFORE UPDATE ON " <> table <> "
         FOR EACH ROW WHEN (NEW.point = '" <> point <> "'
           AND OLD.set_aside_at IS NULL AND NEW.set_aside_at IS NOT NULL)
         EXECUTE FUNCTION " <> name <> "_check()")
  name
}

/// The write was tried twice, the row is aside.
fn aside_on_the_second_try(
  env: kit.Env,
  sequence: String,
  table: String,
  point: String,
) -> Bool {
  kit.scalar(
    env.db,
    "SELECT (SELECT last_value = 2 FROM "
      <> sequence
      <> ") AND count(*) = 1 FROM "
      <> table
      <> " WHERE point = $1 AND set_aside_at IS NOT NULL",
    [pog.text(point)],
    decode.bool,
  )
}

/// Grind tries a refused ending again a third of a lease later, and the
/// lease is four storage deadlines: about 2.7 seconds here.
fn quick() -> kit.Options {
  kit.Options(..kit.delivering(), deadline: duration.seconds(2))
}

/// The events for `point`, once `expected` of them came and no more
/// follow.
fn told(
  aside: process.Subject(telemetry.SetAside),
  expected: Int,
) -> List(telemetry.Kind) {
  let first =
    kit.int_range(expected)
    |> list.filter_map(fn(_) { process.receive(aside, 15_000) })
  let extra = process.receive(aside, 300) |> result.map(list.wrap)
  list.append(first, result.unwrap(extra, []))
  |> list.map(fn(record) { record.kind })
}

pub fn a_wake_up_whose_set_aside_is_refused_once_is_not_dropped_silently_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("refused_wake"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(200)),
    )
  let desk = kit.desk(store, spec)
  let #(aside, watch) = kit.watch_aside(spec.name)
  // No waker for the point: the worker sets its wake-up aside at once.
  use env <- kit.run(name, store, quick(), [], [])
  let sequence = refuse_once(env, "decisions_wakes", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(aside, 1) == [telemetry.WakeUp]
  let _ = sinal.detach(watch)
  assert aside_on_the_second_try(env, sequence, "decisions_wakes", spec.name)
}

/// Also at the last counted attempt: the write is tried again, the follower
/// is not run again.
pub fn a_notice_refused_its_set_aside_at_the_last_attempt_is_aside_later_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("refused_notice"), policy: kit.proceed())
  let store =
    decisions_postgres.following(store, spec.name)
    |> decisions_postgres.with_settlement_attempts(1)
  let desk = kit.desk(store, spec)
  let ran = process.new_subject()
  let follower = #(spec.name, fn(_tx, _id) {
    process.send(ran, Nil)
    Error(decisions.ApplicationFailed("the mail server refused"))
  })
  let #(aside, watch) = kit.watch_aside(spec.name)
  use env <- kit.run(name, store, quick(), [], [follower])
  let sequence = refuse_once(env, "decisions_settled", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(aside, 1) == [telemetry.Notice]
  let _ = sinal.detach(watch)
  assert aside_on_the_second_try(env, sequence, "decisions_settled", spec.name)
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Error(Nil)
}

/// And at the snooze limit.
pub fn a_notice_refused_its_set_aside_at_the_snooze_limit_is_aside_later_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("refused_at_limit"), policy: kit.proceed())
  let store =
    decisions_postgres.following(store, spec.name)
    |> decisions_postgres.with_snooze_limit(1)
  let desk = kit.desk(store, spec)
  let follower = #(spec.name, fn(_tx, _id) {
    Error(decisions.DeskRefused(decisions.StoreFailed(Unavailable("down"))))
  })
  let #(aside, watch) = kit.watch_aside(spec.name)
  use env <- kit.run(name, store, quick(), [], [follower])
  let sequence = refuse_once(env, "decisions_settled", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(aside, 1) == [telemetry.Notice]
  let _ = sinal.detach(watch)
  assert aside_on_the_second_try(env, sequence, "decisions_settled", spec.name)
}

/// A record that no longer decodes is set aside with the wake-up that found
/// it, both or neither: with the wake-up alone aside, the next delivery
/// finds nothing pending and the record stays in its queue.
pub fn a_record_whose_set_aside_is_refused_once_still_leaves_its_queue_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("refused_record")
  let desk = kit.desk(store, spec)
  let bad = kit.key_of(kit.tag("bad"))
  let #(aside, watch) = kit.watch_aside(spec.name)
  use env <- kit.run(name, store, quick(), [decisions.waker(desk)], [])
  let sequence = refuse_once(env, "decisions_occurrences", spec.name)
  let port = decisions_postgres.port(store)
  let now = kit.now(env)
  let soon = timestamp.add(now, duration.milliseconds(200))
  let head =
    Head(
      point: spec.name,
      subject: kit.ana,
      status: Awaiting,
      awaiting: ["finance"],
      due: Some(soon),
      arrived: now,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      failures: None,
    )
  let unreadable =
    Stored(
      1,
      now,
      "recommended",
      "{\"not\":\"a recommendation\",\"trigger\":{\"kind\":\"t\",\"id\":\"t\"}}",
    )
  let assert Ok(Nil) =
    kit.within(env, fn(tx) {
      use Nil <- result.try(port.append(tx, bad, head, [unreadable]))
      port.schedule(tx, spec.name, bad, [soon])
    })
  assert told(aside, 2) == [telemetry.WakeUp, telemetry.Occurrence]
  let _ = sinal.detach(watch)
  assert aside_on_the_second_try(
    env,
    sequence,
    "decisions_occurrences",
    spec.name,
  )
  let assert Ok(page) =
    queue.page_at(
      env.pool,
      point: spec.name,
      for: kit.finance(kit.tag("bia")),
      limit: 10,
      after: None,
    )
  assert page == []
}

/// The ending is tried again with the answer of a delivery that is over. A
/// node that could not read the record found it unusable; before the second
/// try, one that can read it delivers the wake-up. The record it released
/// is sound and stays so, and nothing is reported.
pub fn a_record_delivered_before_the_second_try_is_not_set_aside_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("delivered_between"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(200)),
    )
  let desk = kit.desk(store, spec)
  let older_node = #(spec.name, fn(_tx, _id) {
    Error(decisions.Unreadable("an entry of a newer release"))
  })
  let #(aside, watch) = kit.watch_aside(spec.name)
  // `deliver_due` takes every due wake-up of the schema.
  let env =
    kit.start_with(
      name,
      store,
      "tables_" <> int.to_string(kit.unique()),
      quick(),
      [older_node],
      [],
    )
  let sequence = refuse_once(env, "decisions_occurrences", spec.name)
  let assert Ok(held) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert True =
    kit.eventually(5000, fn() {
      kit.scalar(env.db, "SELECT is_called FROM " <> sequence, [], decode.bool)
    })
  assert decisions_postgres.deliver_due(
      store,
      env.pool,
      [decisions.waker(desk)],
      limit: 10,
    )
    == Ok(1)
  assert kit.finished_jobs(env, "decisions.wake") == [#("discarded", 1)]
  let reported = process.receive(aside, 500)
  let set_aside =
    kit.scalar(
      env.db,
      "SELECT set_aside_reason FROM decisions_occurrences WHERE id = $1",
      [pog.text(decisions.key_to_string(held.id))],
      decode.optional(decode.string),
    )
  let effects = kit.effects(env.db, spec.name)
  let _ = sinal.detach(watch)
  kit.stop(env)
  assert effects == 1
  assert set_aside == None
  assert reported == Error(Nil)
}

/// A follower that waits until the test has cancelled its job, then finds
/// the record unusable.
fn cancelled_midway(
  point: String,
  running: process.Subject(process.Subject(Nil)),
) -> decisions_postgres.Follower {
  #(point, fn(_tx, _id) {
    let go = process.new_subject()
    process.send(running, go)
    let _ = process.receive(go, 5000)
    Error(decisions.DeskRefused(decisions.Unreadable("downstream is broken")))
  })
}

/// Cancelling a job is not a verdict on its row: the row stays pending, and
/// `sweep` gives it a new job.
pub fn a_cancelled_job_leaves_its_row_to_the_sweep_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("cancelled_job"), policy: kit.proceed())
  let store = decisions_postgres.following(store, spec.name)
  let desk = kit.desk(store, spec)
  let running = process.new_subject()
  use env <- kit.run(name, store, kit.delivering(), [], [
    cancelled_midway(spec.name, running),
  ])
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(go) = process.receive(running, 5000)
  request_cancellation(env, "decisions.settlement")
  process.send(go, Nil)
  let assert [#("cancelled", 1)] =
    kit.finished_jobs(env, "decisions.settlement")
  assert kit.scalar(
    env.db,
    "SELECT set_aside_at IS NULL AND delivered_at IS NULL
     FROM decisions_settled WHERE point = $1",
    [pog.text(spec.name)],
    decode.bool,
  )
  let assert Ok(swept) = decisions_postgres.sweep(store, env.pool)
  assert swept.notices == 1
}

fn request_cancellation(env: kit.Env, worker_id: String) -> Nil {
  let assert Ok(pog.Returned(count: 1, ..)) =
    pog.query("UPDATE \"" <> env.schema <> "\".grind_jobs
       SET cancel_requested_at = clock_timestamp()
       WHERE worker_id = $1 AND state = 'executing'")
    |> pog.parameter(pog.text(worker_id))
    |> pog.execute(env.db)
  Nil
}

/// `deliver_due` and `deliver_notices` run without a job, so they set aside
/// and report for themselves.
pub fn a_delivery_without_a_job_sets_aside_and_reports_at_once_test() {
  let #(name, store) = kit.store()
  let settled = kit.Spec(..kit.spec("aside_notice"), policy: kit.proceed())
  let held =
    kit.Spec(
      ..kit.spec("aside_wake"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(1)),
    )
  let store = decisions_postgres.following(store, settled.name)
  let #(notices, watch_notices) = kit.watch_aside(settled.name)
  let #(wakes, watch_wakes) = kit.watch_aside(held.name)
  // `deliver_due` takes every due wake-up of the schema.
  use env <- kit.run_in_own_schema(name, store)
  let recommend = fn(spec: kit.Spec) {
    let assert Ok(_) =
      kit.tx(env, kit.recommend(
        kit.desk(store, spec),
        _,
        kit.proposal(spec.name, kit.ana),
      ))
    Nil
  }
  recommend(settled)
  recommend(held)
  let broken = #(settled.name, fn(_tx, _id) {
    Error(decisions.DeskRefused(decisions.Unreadable("downstream is broken")))
  })
  assert decisions_postgres.deliver_notices(
      store,
      env.pool,
      [broken],
      limit: 100,
    )
    == Ok(0)
  assert told(notices, 1) == [telemetry.Notice]
  let assert True =
    kit.eventually(5000, fn() {
      let assert Ok(0) =
        decisions_postgres.deliver_due(store, env.pool, [], limit: 100)
      kit.scalar(
        env.db,
        "SELECT count(*) = 1 FROM decisions_wakes
         WHERE point = $1 AND set_aside_at IS NOT NULL",
        [pog.text(held.name)],
        decode.bool,
      )
    })
  assert told(wakes, 1) == [telemetry.WakeUp]
  let _ = sinal.detach(watch_notices)
  let _ = sinal.detach(watch_wakes)
}
