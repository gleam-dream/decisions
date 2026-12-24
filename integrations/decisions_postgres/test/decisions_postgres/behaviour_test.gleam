//// What one transaction at a time must show over PostgreSQL: a tool that
//// writes and then refuses leaves nothing, a verdict after the deadline is
//// refused before any wake-up arrives, a store clock behind the job
//// queue's is waited for, the store's clock is the database's, and a
//// transaction keeps the application's own error typed.

import decisions
import decisions/ending
import decisions/entry
import decisions/model
import decisions/occurrence
import decisions/page
import decisions/store
import decisions/vocabulary.{Approve}
import decisions/wire
import decisions_postgres
import decisions_postgres/queue
import decisions_postgres/telemetry
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import kit
import pog
import sinal

fn writes_then_refuses(
  tx: decisions_postgres.Tx,
  released: decisions.Released(String),
) -> Result(Nil, vocabulary.Stop) {
  use Nil <- result.try(kit.record_effect(tx, released))
  Error(vocabulary.Refuse("the registry refuses"))
}

/// One transaction holds the application's own row, the card and the
/// verdict. The tool writes a row, one of its statements fails, and it
/// refuses. The commit keeps the application's row, the showing and the
/// refused verdict; only the tool's row is undone.
pub fn a_refused_verdict_commits_with_the_hosts_earlier_rows_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("refuses"), execute: fn(tx, released) {
      use Nil <- result.try(kit.record_effect(tx, released))
      let assert Error(_) =
        pog.query("SELECT 1 / 0")
        |> pog.execute(decisions_postgres.connection(tx))
      Error(vocabulary.Refuse("the registry refuses"))
    })
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let id = decisions.key_to_string(waiting.id)
  let assert Ok(#(ticket, decisions.VerdictRefused(refusal:, occurrence: told))) =
    kit.tx(env, fn(tx) {
      let assert Ok(Nil) = kit.record_followed(tx, spec.name, waiting.id)
      use card <- result.try(open_by_bia(desk, tx, waiting.id))
      decisions.decide(desk, tx, decisions.through(card, "desk"), Approve)
      |> result.map(fn(answer) { #(decisions.ticket(card), answer) })
    })
  assert refusal == decisions.ToolRefused("the registry refuses")
  assert kit.effects(env.db, spec.name) == 0
  assert kit.effects(env.db, "follow:" <> spec.name) == 1
  let assert Ok(known) =
    kit.tx(env, decisions.read(desk, _, occurrence: waiting.id))
  assert known.entries == told.entries
  let assert occurrence.Awaiting(_) = known.status
  let assert Ok(last) = list.last(known.entries)
  let assert entry.VerdictRefused(
    by: "bia",
    verdict: Approve,
    seen:,
    reason: "the registry refuses",
    denied_by: None,
    surface: Some(_),
  ) = last.event
  assert seen == ticket.seen
  // Sent again from the ticket in a later request: nothing is appended.
  let assert Ok(decisions.VerdictRefused(occurrence: again, ..)) =
    kit.tx(env, fn(tx) {
      use card <- result.try(decisions.resume(
        desk,
        tx,
        ticket,
        by: kit.finance("bia"),
      ))
      decisions.decide(desk, tx, card, Approve)
    })
  assert again.entries == known.entries
  assert kit.effects_of(env.db, id) == 1
  kit.check(env, [desk])
}

fn open_by_bia(
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  tx: decisions_postgres.Tx,
  id: decisions.Key,
) -> Result(decisions.Card(String), decisions.Refusal) {
  decisions.open(
    desk,
    tx,
    occurrence: id,
    by: kit.finance("bia"),
    latest: fn(ref) { ref.revision },
  )
}

/// Undoing the tool's rows does not give the record's lock back: a second
/// verdict waits until the first transaction commits its refusal, and finds
/// it on the record.
pub fn no_verdict_comes_between_a_refusal_and_its_record_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("between")
  let refusing = kit.desk(store, kit.Spec(..spec, execute: writes_then_refuses))
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let second = process.new_subject()
  let assert Ok(decisions.VerdictRefused(..)) =
    kit.tx(env, fn(tx) {
      use card <- result.try(open_by_bia(refusing, tx, waiting.id))
      use answer <- result.map(decisions.decide(refusing, tx, card, Approve))
      process.spawn(fn() {
        process.send(
          second,
          kit.tx(env, kit.open_and_decide(
            desk,
            _,
            decisions.key_to_string(waiting.id),
            kit.finance("caio"),
            Approve,
          )),
        )
      })
      kit.await_blocked(env)
      answer
    })
  let assert Ok(Ok(decisions.VerdictStands(released))) =
    process.receive(second, 5000)
  assert list.map(released.entries, fn(e) { entry.kind(e.event) })
    |> list.drop(3)
    == ["opened", "verdict_refused", "opened", "decided", "released"]
  kit.check(env, [desk])
}

/// After a hold nobody waits on the release, so a refusal ends the
/// occurrence `refused`; the savepoint takes the tool's write back.
pub fn a_tool_that_writes_then_refuses_after_a_hold_leaves_nothing_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("refuses_held"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(50)),
      execute: writes_then_refuses,
    )
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(held) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert occurrence.Held(until:, ..) = held.status
  kit.wait_for_store_clock(env, until)
  let assert Ok(decisions.Woken(woken)) =
    kit.tx(env, decisions.wake(desk, _, occurrence: held.id))
  assert woken.status == occurrence.Refused("the registry refuses")
  assert kit.effects_of(env.db, decisions.key_to_string(held.id)) == 0
  kit.check(env, [desk])
}

/// A tool whose statement fails aborts nothing but its savepoint: the
/// refusal is appended and committed, with the SQLSTATE in its reason.
pub fn a_tool_whose_statement_fails_after_a_hold_ends_refused_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("fails_held"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(50)),
      execute: fn(tx, released) {
        use Nil <- result.try(kit.record_effect(tx, released))
        pog.query("SELECT 1 / 0")
        |> pog.execute(decisions_postgres.connection(tx))
        |> result.replace(Nil)
        |> result.map_error(fn(error) {
          vocabulary.Refuse(string.inspect(error))
        })
      },
    )
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(held) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert occurrence.Held(until:, ..) = held.status
  kit.wait_for_store_clock(env, until)
  let assert Ok(decisions.Woken(woken)) =
    kit.tx(env, decisions.wake(desk, _, occurrence: held.id))
  let assert occurrence.Refused(reason) = woken.status
  assert string.contains(reason, "22012")
  assert kit.effects_of(env.db, decisions.key_to_string(held.id)) == 0
  kit.check(env, [desk])
}

/// A verdict given after the validity ended is refused although the
/// wake-up that expires the occurrence has not been delivered; no tool
/// runs. The wake-up, delivered later, expires it.
pub fn a_verdict_after_the_deadline_is_refused_before_any_wake_up_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("deadline"), validity: Some(duration.milliseconds(300)))
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Some(deadline) = waiting.valid_until
  kit.wait_for_store_clock(env, deadline)
  let assert Error(decisions.NotAwaiting(..)) =
    kit.tx(env, kit.open_and_decide(
      desk,
      _,
      decisions.key_to_string(waiting.id),
      kit.finance("bia"),
      Approve,
    ))
  assert kit.effects_of(env.db, decisions.key_to_string(waiting.id)) == 0
  // Its wake-up is still pending: nothing has delivered it.
  let assert Ok(wakes) = kit.within(env, decisions_postgres.inspection().wakes)
  assert list.any(wakes, fn(wake) {
    wake.occurrence == decisions.key_to_string(waiting.id)
  })
  let assert Ok(decisions.Woken(expired)) =
    kit.tx(env, decisions.wake(desk, _, occurrence: waiting.id))
  let assert occurrence.Expired(_) = expired.status
  kit.check(env, [desk])
}

/// Two keys expected with their own deadline (`recommend_by`) an hour
/// ahead, one whose model failed: the pending queue shows the deadline, a
/// wake-up before it is not due (`wake` answers `NotDue`), and
/// a store whose clock stands past the deadline expires both through the
/// wake worker's code path. A late recommendation commits expired after the
/// expiry, with the one notice the expiry admitted, and a late failure is
/// refused without writing.
pub fn an_expected_record_expires_at_its_own_deadline_test() {
  let #(name, pg) = kit.store()
  let later = decisions_postgres.with_clock_offset(pg, duration.hours(2))
  let spec = kit.spec("own-deadline")
  let desk = kit.desk(pg, spec)
  let late_desk = kit.desk(later, spec)
  let late_wakers = [decisions.waker(late_desk)]
  use env <- kit.run(name, pg, kit.options(), [], [])
  let deadline = hour_ahead(env)
  let failing = kit.tag("failing")
  let late = kit.tag("late")
  let assert Ok(Nil) =
    kit.tx(env, fn(tx) {
      use Nil <- result.try(expect_by(desk, tx, failing, deadline))
      expect_by(desk, tx, late, deadline)
    })
  let fail = fn(desk, tx) {
    kit.fail_next(
      desk,
      tx,
      key: failing,
      failure: model.failure(model.Raised("down")),
    )
  }
  let assert Ok(decisions.Open(_)) = kit.tx(env, fail(desk, _))
  let assert Ok(pending) =
    queue.pending(env.pool, point: spec.name, limit: page.size(10), after: None)
  assert list.map(pending, fn(summary) { summary.due })
    == [Some(deadline), Some(deadline)]
  // The late key's try is taken now; its model answers after the deadline.
  let assert Ok(late_try) = kit.tx(env, kit.take_try(desk, _, key: late))
  // Before the deadline the wake-up says when to come back, and nothing is
  // due on the store's clock.
  assert kit.tx(env, decisions.wake(desk, _, occurrence: kit.key_of(failing)))
    == Ok(decisions.NotDue(deadline))
  let assert Ok(0) =
    decisions_postgres.deliver_due(
      pg,
      env.pool,
      [decisions.waker(desk)],
      limit: page.size(10),
    )
  // Past the deadline on the store's clock.
  let assert Ok(2) =
    decisions_postgres.deliver_due(
      later,
      env.pool,
      late_wakers,
      limit: page.size(10),
    )
  let assert Ok(Some(head)) =
    kit.within(env, decisions_postgres.inspection().head(_, kit.key_of(failing)))
  assert store.status_name(head.status) == "expired"
  let assert Ok(decisions.Recommended(recorded)) =
    kit.tx(env, decisions.settle(
      late_desk,
      _,
      attempt: late_try,
      with: decisions.Recommend(kit.bare(kit.proposal(spec.name, kit.ana))),
    ))
  assert recorded.status == occurrence.Expired(ending.DeadlinePassed)
  assert recorded.valid_until == Some(deadline)
  assert kinds(recorded) == ["expected", "expired", "recommended"]
  // A late failure answers how the key ended, and nothing is written.
  let read = fn() {
    kit.tx(env, decisions.read_record(late_desk, _, key: kit.key_of(failing)))
  }
  let before = read()
  let assert Ok(decisions.Ended(ending.DeadlinePassed)) =
    kit.tx(env, fail(late_desk, _))
  assert read() == before
  assert kit.effects_of(env.db, late) == 0
  kit.check(env, [late_desk])
}

/// Grind itself delivers a record's own deadline: the job admitted with the
/// expectation runs at the deadline and expires the record.
pub fn grind_delivers_a_record_s_own_deadline_test() {
  let #(name, pg) = kit.store()
  let spec = kit.spec("own-deadline-grind")
  let desk = kit.desk(pg, spec)
  use env <- kit.run(name, pg, kit.delivering(), [decisions.waker(desk)], [])
  let deadline =
    timestamp.add(kit.now(env), duration.seconds(2))
    |> wire.milliseconds
    |> wire.from_milliseconds
  let key = kit.tag("grind")
  let assert Ok(Nil) = kit.tx(env, expect_by(desk, _, key, deadline))
  let assert [#("succeeded", 1)] = kit.finished_jobs(env, "decisions.wake")
  let assert Ok(decisions.NotBegun(pending)) =
    kit.tx(env, decisions.read_record(desk, _, key: kit.key_of(key)))
  assert pending.ended == Some(ending.DeadlinePassed)
  kit.check(env, [desk])
}

/// An hour after the store's clock, in whole milliseconds.
fn hour_ahead(env: kit.Env) -> timestamp.Timestamp {
  timestamp.add(kit.now(env), duration.hours(1))
  |> wire.milliseconds
  |> wire.from_milliseconds
}

fn expect_by(desk, tx, key: String, deadline: timestamp.Timestamp) {
  kit.expect_by(
    desk,
    tx,
    key:,
    trigger: vocabulary.Trigger("test", key),
    about: kit.ana,
    by: deadline,
  )
}

fn kinds(known: occurrence.Occurrence(o)) -> List(String) {
  list.map(known.entries, fn(e) { entry.kind(e.event) })
}

/// The application's port reads a store clock behind the database's,
/// which Grind delivers by. The hold's job arrives before the hold ends on
/// the store's clock: the wake-up says when to come back, the worker
/// reschedules it by the time left on that clock, and once the store's
/// clock reaches the hold's end the wake-up releases it once.
///
/// The store's clock is ten minutes behind until the test moves it, so
/// every delivery before that is early by construction.
pub fn a_store_clock_behind_the_job_queue_is_waited_for_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("skew"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(300)),
    )
  let base = decisions_postgres.port(store)
  let behind = kit.offset_new()
  kit.offset_add(behind, -600_000)
  let skewed =
    store.Port(..base, now: fn(tx) {
      base.now(tx)
      |> result.map(timestamp.add(
        _,
        duration.milliseconds(kit.offset_get(behind)),
      ))
    })
  let desk = kit.desk_over(skewed, spec)
  let rescheduled = process.new_subject()
  let watch =
    sinal.observe(telemetry.wake_rescheduled(), fn(_, early) {
      case early.point == spec.name {
        True -> process.send(rescheduled, early)
        False -> Nil
      }
    })
  let wakers = [decisions.waker(desk)]
  use env <- kit.run(name, store, kit.delivering(), wakers, [])
  let assert Ok(held) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert occurrence.Held(until:, ..) = held.status
  // The wake-up is due on the database's clock (ten minutes past), so its
  // delivery now, through the worker's code path, comes before the hold's
  // end on the store's clock: it is rescheduled, and nothing is released.
  // (Grind's own delivery of the job, whenever it comes, is early in the
  // same way and is snoozed.)
  let assert Ok(0) =
    decisions_postgres.deliver_due(
      store,
      env.pool,
      wakers,
      limit: page.size(10),
    )
  let assert Ok(early) = process.receive(rescheduled, 5000)
  let _ = sinal.detach(watch)
  assert early.occurrence == decisions.key_to_string(held.id)
  assert early.until_ms == wire.milliseconds(until)
  assert kit.effects_of(env.db, decisions.key_to_string(held.id)) == 0
  // The store's clock catches up; the wake-up, delivered now through the
  // worker's code path, releases it once.
  kit.offset_add(behind, 600_000)
  kit.wait_for_store_clock(env, until)
  let assert Ok(1) =
    decisions_postgres.deliver_due(
      store,
      env.pool,
      wakers,
      limit: page.size(10),
    )
  assert kit.effects_of(env.db, decisions.key_to_string(held.id)) == 1
  let assert Ok(known) =
    kit.tx(env, decisions.read(desk, _, occurrence: held.id))
  let assert occurrence.Released(..) = known.status
  let assert Ok(last) = list.last(known.entries)
  assert timestamp.compare(last.at, until) != order.Lt
  // The snoozed job, when it comes back, finds nothing pending.
  let assert Ok(0) =
    decisions_postgres.deliver_due(
      store,
      env.pool,
      wakers,
      limit: page.size(10),
    )
  kit.check(env, [desk])
}

/// The port's clock is the database's, read when it is called, and entries
/// carry it.
pub fn the_store_clock_is_the_database_clock_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("clock")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let database = fn() {
    kit.scalar(env.db, "SELECT decisions_ms(clock_timestamp())", [], decode.int)
  }
  let before = database()
  let assert Ok(made) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let after = database()
  let assert [first, ..] = made.entries
  let at = wire.milliseconds(first.at)
  assert before <= at && at <= after
  // Inside one transaction the clock moves: it is not the transaction's
  // start time.
  let assert Ok(#(a, b)) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      let port = decisions_postgres.port(store)
      let assert Ok(a) = port.now(tx)
      process.sleep(20)
      let assert Ok(b) = port.now(tx)
      Ok(#(a, b))
    })
    |> result.map_error(fn(_: decisions.Refusal) { Nil })
  assert wire.milliseconds(b) - wire.milliseconds(a) >= 20
}

/// A verb that waited for another transaction's lock is stamped with when
/// it ran, not when its transaction began: the clock is read after the
/// lock, on a clock that moves while a transaction is open.
pub fn a_verb_that_waited_for_the_lock_is_stamped_after_it_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("lock_clock")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let port = decisions_postgres.port(store)
  let holding = process.new_subject()
  process.spawn(fn() {
    let _ =
      decisions_postgres.transaction(env.pool, fn(tx) {
        let _ = port.load(tx, waiting.id)
        process.send(holding, Nil)
        process.sleep(300)
        Ok(Nil)
      })
      |> result.map_error(fn(_: decisions.Refusal) { Nil })
    Nil
  })
  let assert Ok(Nil) = process.receive(holding, 5000)
  let begun =
    kit.scalar(env.db, "SELECT decisions_ms(clock_timestamp())", [], decode.int)
  // This transaction starts now, then waits about 300 ms for the lock.
  let assert Ok(decisions.VerdictStands(decided)) =
    kit.tx(env, kit.open_and_decide(
      desk,
      _,
      decisions.key_to_string(waiting.id),
      kit.finance("bia"),
      Approve,
    ))
  let assert Ok(last) = list.last(decided.entries)
  assert wire.milliseconds(last.at) - begun >= 250
  kit.check(env, [desk])
}

/// A transaction that writes the application's own rows keeps both kinds
/// of failure typed: the verb's refusal as the library's failure, the
/// application's error as itself; and either rolls everything back.
pub fn a_transaction_keeps_the_application_error_typed_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("own_error")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let save = fn(tx, id) {
    pog.query(
      "INSERT INTO test_effects (point, occurrence, key) VALUES ($1, $2, 'own')",
    )
    |> pog.parameter(pog.text("own:" <> spec.name))
    |> pog.parameter(pog.text(id))
    |> pog.execute(decisions_postgres.connection(tx))
    |> result.replace(Nil)
    |> result.map_error(fn(_) { OwnRowRefused })
  }
  let lift = fn(error) { Desk(decisions.StoreFailed(error)) }
  // Both writes commit together.
  let assert Ok(made) =
    decisions_postgres.transaction_with(env.pool, lift:, body: fn(tx) {
      use made <- result.try(
        kit.recommend(desk, tx, kit.proposal(spec.name, kit.ana))
        |> result.map_error(Desk),
      )
      use Nil <- result.try(save(tx, decisions.key_to_string(made.id)))
      Ok(made)
    })
  assert kit.effects(env.db, "own:" <> spec.name) == 1
  // The application's error comes back as its own type, and the verb's
  // write rolled back with it.
  let assert Error(OwnRowRefused) =
    decisions_postgres.transaction_with(env.pool, lift:, body: fn(tx) {
      use _ <- result.try(
        kit.recommend(desk, tx, kit.proposal(spec.name, kit.ana))
        |> result.map_error(Desk),
      )
      Error(OwnRowRefused)
    })
  // So does the verb's refusal, as the body gave it.
  let assert Error(Desk(decisions.UnknownOccurrence)) =
    decisions_postgres.transaction_with(env.pool, lift:, body: fn(tx) {
      use _ <- result.try(save(tx, decisions.key_to_string(made.id)))
      decisions.read(desk, tx, occurrence: kit.key_of(kit.tag("absent")))
      |> result.map_error(Desk)
    })
  assert kit.effects(env.db, "own:" <> spec.name) == 1
  let assert Ok(occurrences) =
    kit.within(env, decisions_postgres.inspection().occurrences(_, spec.name))
  assert list.length(occurrences) == 1
  kit.check(env, [desk])
}

type OwnError {
  Desk(refusal: decisions.Refusal)
  OwnRowRefused
}

/// The store's test clock offset: a test stands an hour later by building
/// a second store with a larger offset, without wrapping the port. The
/// first store's deadline is past on the second store's clock.
pub fn a_store_clock_offset_stands_an_hour_later_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("hour"), validity: Some(duration.hours(1)))
  let now_desk = kit.desk(store, spec)
  let later =
    decisions_postgres.with_clock_offset(
      store,
      duration.add(duration.hours(1), duration.seconds(1)),
    )
  let later_desk = kit.desk(later, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(now_desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(decisions.NotDue(_)) =
    kit.tx(env, decisions.wake(now_desk, _, occurrence: waiting.id))
  let assert Ok(decisions.Woken(expired)) =
    kit.tx(env, decisions.wake(later_desk, _, occurrence: waiting.id))
  let assert occurrence.Expired(_) = expired.status
  kit.check(env, [now_desk])
}

/// A store whose clock is an hour ahead schedules its wake-up jobs on the
/// database's clock, so a 300 ms hold is released in about 300 ms, not an
/// hour later, and the worker measures it on the store's own clock.
pub fn an_offset_store_delivers_its_wake_ups_on_time_test() {
  let #(name, store) = kit.store()
  let store = decisions_postgres.with_clock_offset(store, duration.hours(1))
  let spec =
    kit.Spec(
      ..kit.spec("ahead"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(300)),
    )
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.delivering(), [decisions.waker(desk)], [])
  let assert Ok(held) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  // Wait for Grind to acknowledge the job (it records the outcome after the
  // handler's transaction committed), then claim everything about it: one
  // delivery, and one release.
  let assert [#("succeeded", 1)] = kit.finished_jobs(env, "decisions.wake")
  assert kit.effects_of(env.db, decisions.key_to_string(held.id)) == 1
  kit.check(env, [desk])
}
