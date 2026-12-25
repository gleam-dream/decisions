//// What a delivery job writes when it ends without success, while the
//// database refuses that write. The row set aside and the job's ending
//// commit together or not at all, so a refused write never leaves an ended
//// job beside a row still pending, and nobody told.

import decisions
import decisions/page
import decisions/store.{Awaiting, Contended, Head, Stored, Unavailable}
import decisions_postgres
import decisions_postgres/queue
import decisions_postgres/telemetry
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import kit
import pog
import sinal

/// Refuse the first update that sets one of `point`'s rows of `table`
/// aside, and accept every later one.
fn refuse_once(env: kit.Env, table: String, point: String) -> String {
  refuse(env, table, point, times: 1)
}

/// Refuse the first `times` updates that set one of `point`'s rows of
/// `table` aside, as a lock timeout would, and accept every later one.
/// Returns the sequence that counts the tries: a rollback does not undo it.
fn refuse(
  env: kit.Env,
  table: String,
  point: String,
  times times: Int,
) -> String {
  let name = "refuse_aside_" <> int.to_string(kit.unique())
  let run = fn(sql) {
    let assert Ok(_) = pog.query(sql) |> pog.execute(env.db)
    Nil
  }
  run("CREATE SEQUENCE " <> name)
  run("CREATE FUNCTION " <> name <> "_check() RETURNS trigger
         LANGUAGE plpgsql AS $$ BEGIN
         IF nextval('" <> name <> "') <= " <> int.to_string(times) <> " THEN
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

/// The events for `point`, once `expected` of them came and no more
/// follow. An ending refused meanwhile is tried again at once.
fn told(
  env: kit.Env,
  aside: process.Subject(telemetry.SetAside),
  expected: Int,
) -> List(telemetry.Kind) {
  let first =
    kit.int_range(expected)
    |> list.filter_map(fn(_) { heard(env, aside, tries: 150) })
  let extra = process.receive(aside, 300) |> result.map(list.wrap)
  list.append(first, result.unwrap(extra, []))
  |> list.map(fn(record) { record.kind })
}

fn heard(
  env: kit.Env,
  aside: process.Subject(telemetry.SetAside),
  tries tries: Int,
) -> Result(telemetry.SetAside, Nil) {
  case process.receive(aside, 100) {
    Error(Nil) if tries > 0 -> {
      kit.retry_endings(env)
      heard(env, aside, tries: tries - 1)
    }
    received -> received
  }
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
  use env <- kit.run(name, store, kit.delivering(), [], [])
  let sequence = refuse_once(env, "decisions_wakes", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(env, aside, 1) == [telemetry.WakeUp]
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
  use env <- kit.run(name, store, kit.delivering(), [], [follower])
  let sequence = refuse_once(env, "decisions_settled", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(env, aside, 1) == [telemetry.Notice]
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
  use env <- kit.run(name, store, kit.delivering(), [], [follower])
  let sequence = refuse_once(env, "decisions_settled", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(env, aside, 1) == [telemetry.Notice]
  let _ = sinal.detach(watch)
  assert aside_on_the_second_try(env, sequence, "decisions_settled", spec.name)
}

/// Refused again and again, the write is all that is tried again: the
/// follower does not run, and the reason stays what its last delivery said.
pub fn a_set_aside_refused_three_times_does_not_run_the_follower_again_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("refused_thrice"), policy: kit.proceed())
  let store =
    decisions_postgres.following(store, spec.name)
    |> decisions_postgres.with_snooze_limit(1)
  let desk = kit.desk(store, spec)
  let ran = process.new_subject()
  let follower = #(spec.name, fn(_tx, _id) {
    process.send(ran, Nil)
    Error(decisions.DeskRefused(decisions.StoreFailed(Unavailable("down"))))
  })
  let #(aside, watch) = kit.watch_aside(spec.name)
  use env <- kit.run(name, store, kit.delivering(), [], [follower])
  let sequence = refuse(env, "decisions_settled", spec.name, times: 3)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(env, aside, 1) == [telemetry.Notice]
  let _ = sinal.detach(watch)
  assert kit.scalar(
      env.db,
      "SELECT last_value FROM " <> sequence,
      [],
      decode.int,
    )
    == 4
  // The first delivery and the one the snooze limit allows.
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Error(Nil)
  let reason =
    kit.scalar(
      env.db,
      "SELECT set_aside_reason FROM decisions_settled WHERE point = $1",
      [pog.text(spec.name)],
      decode.string,
    )
  assert string.starts_with(
    reason,
    "delivered again 1 times without an outcome; the last: ",
  )
}

/// The job that reports a row set aside names the row and does not copy the
/// reason, which can fill a payload by itself: Grind would refuse that job
/// every time, and the ending with it.
pub fn a_reason_as_large_as_a_payload_is_still_set_aside_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("large_reason"), policy: kit.proceed())
  let store =
    decisions_postgres.following(store, spec.name)
    |> decisions_postgres.with_settlement_attempts(1)
  let desk = kit.desk(store, spec)
  // Grind's payload limit is 1 MiB, and the error is this text in quotes.
  let large = string.repeat("x", 1_048_576 - 2)
  let follower = #(spec.name, fn(_tx, _id) {
    Error(decisions.ApplicationFailed(large))
  })
  let #(aside, watch) = kit.watch_aside(spec.name)
  use env <- kit.run(name, store, kit.delivering(), [], [follower])
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let heard = heard(env, aside, tries: 50)
  let _ = sinal.detach(watch)
  let assert Ok(event) = heard
  assert event.reason == large
}

/// The job that reports a row set aside carries the correlation of the job
/// that set it aside.
pub fn the_report_keeps_the_correlation_of_its_job_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("correlated"), policy: kit.proceed())
  let store = decisions_postgres.following(store, spec.name)
  let desk = kit.desk(store, spec)
  let #(aside, watch) = kit.watch_aside(spec.name)
  // No follower for the point: the notice is set aside at once.
  use env <- kit.run(name, store, kit.delivering(), [], [])
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  assert told(env, aside, 1) == [telemetry.Notice]
  let _ = sinal.detach(watch)
  assert kit.scalar(env.db, "SELECT ARRAY[count(*), count(DISTINCT correlation)]
       FROM \"" <> env.schema <> "\".grind_jobs
       WHERE worker_id = 'decisions.settlement'", [], decode.list(decode.int)) == [
      2,
      1,
    ]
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
  use env <- kit.run(name, store, kit.delivering(), [decisions.waker(desk)], [])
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
  assert told(env, aside, 2) == [telemetry.WakeUp, telemetry.Occurrence]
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
      limit: page.size(10),
      after: None,
    )
  assert page == []
}

/// A node without a desk for the point sets the wake-up aside, and its
/// record is sound. The second try may run on a node that has the desk: it
/// too leaves the record alone.
pub fn an_unserved_wake_up_ended_by_a_node_with_the_desk_spares_the_record_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("served_elsewhere"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(200)),
    )
  let desk = kit.desk(store, spec)
  let #(aside, watch) = kit.watch_aside(spec.name)
  let without = kit.start(name, store, kit.delivering(), [], [], None)
  let sequence = refuse_once(without, "decisions_wakes", spec.name)
  let assert Ok(held) =
    kit.tx(without, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert True =
    kit.eventually(5000, fn() {
      kit.scalar(
        without.db,
        "SELECT is_called FROM " <> sequence,
        [],
        decode.bool,
      )
    })
  kit.stop(without)

  let #(name, store) = kit.store()
  let desk = kit.desk(store, spec)
  let with =
    kit.start(
      name,
      store,
      kit.delivering(),
      [decisions.waker(desk)],
      [],
      Some(without.schema),
    )
  let reported = told(with, aside, 1)
  let set_aside =
    kit.scalar(
      with.db,
      "SELECT set_aside_reason FROM decisions_occurrences WHERE id = $1",
      [pog.text(decisions.key_to_string(held.id))],
      decode.optional(decode.string),
    )
  let _ = sinal.detach(watch)
  kit.stop(with)
  assert reported == [telemetry.WakeUp]
  assert set_aside == None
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
      kit.delivering(),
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
      limit: page.size(10),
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
      limit: page.size(100),
    )
    == Ok(0)
  assert told(env, notices, 1) == [telemetry.Notice]
  let assert True =
    kit.eventually(5000, fn() {
      let assert Ok(0) =
        decisions_postgres.deliver_due(
          store,
          env.pool,
          [],
          limit: page.size(100),
        )
      kit.scalar(
        env.db,
        "SELECT count(*) = 1 FROM decisions_wakes
         WHERE point = $1 AND set_aside_at IS NOT NULL",
        [pog.text(held.name)],
        decode.bool,
      )
    })
  assert told(env, wakes, 1) == [telemetry.WakeUp]
  let _ = sinal.detach(watch_notices)
  let _ = sinal.detach(watch_wakes)
}

/// Without a job nothing tries a refused write again, so the caller hears
/// it. The row stays pending for its job.
pub fn a_delivery_without_a_job_answers_a_refused_set_aside_test() {
  let #(name, store) = kit.store()
  let settled = kit.Spec(..kit.spec("unheard_notice"), policy: kit.proceed())
  let held =
    kit.Spec(
      ..kit.spec("unheard_wake"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(1)),
    )
  let store = decisions_postgres.following(store, settled.name)
  use env <- kit.run_in_own_schema(name, store)
  list.each([settled, held], fn(spec) {
    let assert Ok(_) =
      kit.tx(env, kit.recommend(
        kit.desk(store, spec),
        _,
        kit.proposal(spec.name, kit.ana),
      ))
  })
  refuse_once(env, "decisions_settled", settled.name)
  refuse_once(env, "decisions_wakes", held.name)
  // No follower and no waker: both rows are to be set aside.
  let assert Error(Contended(_)) =
    decisions_postgres.deliver_notices(
      store,
      env.pool,
      [],
      limit: page.size(100),
    )
  process.sleep(20)
  let assert Error(Contended(_)) =
    decisions_postgres.deliver_due(store, env.pool, [], limit: page.size(100))
}
