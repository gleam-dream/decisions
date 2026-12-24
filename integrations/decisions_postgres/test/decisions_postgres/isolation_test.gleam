//// The port requires READ COMMITTED: `happened` reads `waiting` after it
//// takes the subject's lock, and only a new snapshot per statement shows it
//// what the lock's previous holder committed. A transaction at another
//// level is refused by `load` with a conflict that names the level. And a
//// subject lock stores nothing.

import decisions
import decisions/store
import decisions/vocabulary.{Subject}
import decisions_postgres
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import kit
import pog

fn at_level(level: String, body) {
  fn(tx) {
    let assert Ok(_) =
      pog.query("SET TRANSACTION ISOLATION LEVEL " <> level)
      |> pog.execute(decisions_postgres.connection(tx))
    body(tx)
  }
}

pub fn a_transaction_not_read_committed_is_refused_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("isolation"), superseded_by: ["closed"])
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let about = Subject("person", kit.tag("ana"))
  // `happened` reaches `load` first, on the subject's lock.
  let assert Error(decisions.StoreFailed(store.Conflict(detail))) =
    kit.tx(
      env,
      at_level("REPEATABLE READ", fn(tx) {
        decisions.happened(desk, tx, "closed", about:)
      }),
    )
  assert string.contains(detail, "requires READ COMMITTED")
  assert string.contains(detail, "repeatable read")
  // Any verb is refused the same way.
  let assert Error(decisions.StoreFailed(store.Conflict(detail))) =
    kit.tx(
      env,
      at_level("SERIALIZABLE", fn(tx) {
        kit.recommend_once(
          desk,
          tx,
          key: kit.tag("key"),
          proposal: kit.proposal(spec.name, about),
        )
      }),
    )
  assert string.contains(detail, "serializable")
  // At READ COMMITTED it runs.
  let assert Ok(_) =
    kit.tx(
      env,
      at_level("READ COMMITTED", fn(tx) {
        decisions.happened(desk, tx, "closed", about:)
      }),
    )
}

/// A delivery on a pool at another level can never succeed, so each try is
/// counted, and the wake-up is set aside after the last with the reason.
pub fn a_delivery_not_read_committed_is_counted_test() {
  let #(name, store) = kit.store()
  let store = decisions_postgres.with_wake_attempts(store, 2)
  let spec =
    kit.Spec(
      ..kit.spec("isolated_wake"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(1)),
    )
  let desk = kit.desk(store, spec)
  use env <- kit.run_at_repeatable_read(name, store, kit.delivering(), [
    decisions.waker(desk),
  ])
  let assert Ok(held) =
    kit.tx(
      env,
      at_level("READ COMMITTED", fn(tx) {
        kit.recommend(desk, tx, kit.proposal(spec.name, kit.ana))
      }),
    )
  let assert True =
    kit.eventually(10_000, fn() {
      kit.jobs(env, "decisions.wake") == [#("business_failed", 2)]
    })
  let reason =
    kit.scalar(
      env.db,
      "SELECT set_aside_reason FROM decisions_wakes WHERE occurrence_id = $1",
      [pog.text(decisions.key_to_string(held.id))],
      decode.string,
    )
  assert string.contains(reason, "requires READ COMMITTED")
}

/// `load` of a subject lock takes the lock and stores nothing: no head, no
/// entry, no queue row, no wake-up, no notice.
pub fn a_subject_lock_stores_nothing_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("lock_id"), superseded_by: ["closed"])
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let about = Subject("person", kit.tag("ana"))
  let lock = decisions.subject_lock(point: spec.name, subject: about)
  let assert Ok(_) =
    kit.tx(env, fn(tx) { decisions.happened(desk, tx, "closed", about:) })
  let inspect = decisions_postgres.inspection()
  let assert Ok(None) = kit.within(env, inspect.head(_, lock))
  let assert Ok([]) =
    kit.within(env, decisions_postgres.port(store).load(_, lock))
  let assert Ok(wakes) = kit.within(env, inspect.wakes)
  assert !list.any(wakes, fn(w) {
    w.occurrence == decisions.key_to_string(lock)
  })
  let assert Ok(notices) = kit.within(env, inspect.notices)
  assert !list.any(notices, fn(n) {
    n.occurrence == decisions.key_to_string(lock)
  })
  assert kit.scalar(
      env.db,
      "SELECT (SELECT count(*) FROM decisions_entries WHERE occurrence_id = $1)
            + (SELECT count(*) FROM decisions_awaiting WHERE occurrence_id = $1)",
      [pog.text(decisions.key_to_string(lock))],
      decode.int,
    )
    == 0
}
