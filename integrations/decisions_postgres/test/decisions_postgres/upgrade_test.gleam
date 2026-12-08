//// The upgrade from decisions 0.5 after migration 5: `backfill_heads`
//// fills the heads written before it, and `bound_legacy` gives every
//// record of a point that has no deadline one.

import decisions
import decisions/ending
import decisions/entry
import decisions/model
import decisions/occurrence
import decisions/store
import decisions/vocabulary.{Trigger}
import decisions/wire
import decisions_postgres
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/time/duration
import gleam/time/timestamp
import kit
import pog

/// Read the head of every id.
fn heads(env: kit.Env, ids: List(String)) -> List(option.Option(store.Head)) {
  list.map(ids, fn(id) {
    let assert Ok(head) = decisions_postgres.head(env.pool, id)
    head
  })
}

/// The three columns of every head unknown, as on a head written before
/// migration 5.
fn forget_the_new_columns(env: kit.Env) -> Nil {
  let assert Ok(_) =
    pog.query(
      "UPDATE decisions_occurrences
          SET ended = NULL, attempts = NULL, last_failure = NULL",
    )
    |> pog.execute(env.db)
  Nil
}

/// Heads written before migration 5 get their ending, their failed
/// attempts and their last failure from their entries, a batch at a time;
/// every other column stays as it was, and a second run finds nothing.
pub fn backfill_fills_every_head_written_before_version_5_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("backfill")
  let desk = kit.desk(env.store, spec)
  let trigger = Trigger("test", kit.tag("trigger"))
  let expected = kit.tag("expected")
  let failed = kit.tag("failed")
  let withdrawn = kit.tag("withdrawn")
  let recommended = kit.tag("recommended")
  let assert Ok(Nil) =
    kit.tx(env, kit.expect(desk, _, key: expected, trigger:, about: kit.ana))
  let assert Ok(Nil) =
    kit.tx(env, kit.expect(desk, _, key: failed, trigger:, about: kit.ana))
  let assert Ok(_) =
    kit.tx(env, kit.fail_next(
      desk,
      _,
      key: failed,
      failure: model.failure(model.Raised("down")),
    ))
  let assert Ok(Nil) =
    kit.tx(env, kit.expect(desk, _, key: withdrawn, trigger:, about: kit.ana))
  let assert Ok(_) =
    kit.tx(env, kit.fail_next(
      desk,
      _,
      key: withdrawn,
      failure: model.failure(model.Raised("once")),
    ))
  let assert Ok(decisions.Ended(_)) =
    kit.tx(env, decisions.withdraw_expectation(
      desk,
      _,
      key: withdrawn,
      reason: "dropped",
    ))
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: recommended,
      proposal: kit.proposal(spec.name, about: kit.ana),
    ))
  let ids = [expected, failed, withdrawn, recommended]
  let whole = heads(env, ids)
  let assert [_, Some(failed_head), Some(withdrawn_head), _] = whole
  assert failed_head.attempts == 1
  assert withdrawn_head.ended
    == Some(ending.BeforeRecommendation(ending.Withdrawn("dropped")))
  forget_the_new_columns(env)
  let unknown = heads(env, ids)
  assert unknown != whole
  assert list.all(unknown, fn(head) {
    case head {
      Some(head) ->
        head.ended == None && head.attempts == 0 && head.last_failure == None
      None -> False
    }
  })
  assert decisions_postgres.backfill_heads(env.store, env.pool, batch: 3)
    == Ok(4)
  assert heads(env, ids) == whole
  assert decisions_postgres.backfill_heads(env.store, env.pool, batch: 3)
    == Ok(0)
}

/// A record of decisions 0.5 with no deadline, as the store holds it: its
/// first entry `event`, its head the one the desk would write.
fn legacy(
  env: kit.Env,
  key: String,
  event: entry.Event(String),
  at: timestamp.Timestamp,
) -> Nil {
  let written = entry.Entry(seq: 1, at:, event:)
  let assert Ok(stored) = entry.to_stored(written, wire.text())
  let assert Error(occurrence.NotYet(pending)) =
    occurrence.fold(key, [written])
  let head = occurrence.pending_head(pending)
  assert head.due == None
  let port = decisions_postgres.port(env.store)
  let assert Ok(Nil) = kit.within(env, port.append(_, key, head, [stored]))
  Nil
}

fn record(
  env: kit.Env,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  key: String,
) -> occurrence.Pending {
  let assert Ok(decisions.NotBegun(pending)) =
    kit.tx(env, decisions.read_record(desk, _, key:))
  pending
}

/// Every record of the point with no deadline (one holding failed
/// attempts only, one expected with no deadline) is expected again, with
/// its own trigger and subject, by the deadline given; a record with a
/// deadline, and one of another point, are left as they are. A second
/// run finds nothing.
pub fn bound_legacy_gives_every_undated_record_the_deadline_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("bound")
  let desk = kit.desk(env.store, spec)
  let other = kit.desk(env.store, kit.spec("bound_other"))
  let at = kit.now(env)
  let attempts_only = kit.tag("attempts_only")
  let undated = kit.tag("undated")
  let dated = kit.tag("dated")
  let elsewhere = kit.tag("elsewhere")
  let first = Trigger("test", kit.tag("first"))
  let second = Trigger("test", kit.tag("second"))
  let bob = vocabulary.Subject(kind: "person", id: "bob")
  legacy(
    env,
    attempts_only,
    entry.AttemptFailed(
      point: spec.name,
      trigger: first,
      subject: kit.ana,
      failure: model.failure(model.Raised("down")),
    ),
    at,
  )
  legacy(
    env,
    undated,
    entry.Expected(
      point: spec.name,
      trigger: second,
      subject: bob,
      recommend_by: None,
      decide_by: None,
    ),
    at,
  )
  legacy(
    env,
    elsewhere,
    entry.Expected(
      point: decisions.name(decisions.point_of(other)),
      trigger: second,
      subject: bob,
      recommend_by: None,
      decide_by: None,
    ),
    at,
  )
  let assert Ok(Nil) =
    kit.tx(env, kit.expect(desk, _, key: dated, trigger: first, about: kit.ana))
  let before_dated = record(env, desk, dated)
  assert decisions_postgres.bound_legacy(
      env.pool,
      desk,
      recommend_by: decisions.Within(duration.hours(1)),
      batch: 1,
    )
    == Ok(2)
  let bounded = record(env, desk, attempts_only)
  assert bounded.expected
  assert bounded.trigger == first
  assert bounded.subject == kit.ana
  assert list.length(bounded.attempts) == 1
  assert bounded.ended == None
  let assert Some(by) = bounded.recommend_by
  assert timestamp.compare(by, timestamp.add(at, duration.minutes(59)))
    == order.Gt
  let bounded = record(env, desk, undated)
  assert bounded.expected
  assert bounded.trigger == second
  assert bounded.subject == bob
  assert bounded.recommend_by != None
  assert record(env, desk, dated) == before_dated
  assert record(env, other, elsewhere).recommend_by == None
  assert decisions_postgres.bound_legacy(
      env.pool,
      desk,
      recommend_by: decisions.Within(duration.hours(1)),
      batch: 1,
    )
    == Ok(0)
}

/// A deadline already past ends every undated record at once, as a lapse.
pub fn bound_legacy_past_the_deadline_ends_the_record_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("bound_past")
  let desk = kit.desk(env.store, spec)
  let at = kit.now(env)
  let key = kit.tag("old")
  legacy(
    env,
    key,
    entry.AttemptFailed(
      point: spec.name,
      trigger: Trigger("test", kit.tag("trigger")),
      subject: kit.ana,
      failure: model.failure(model.Raised("down")),
    ),
    at,
  )
  assert decisions_postgres.bound_legacy(
      env.pool,
      desk,
      recommend_by: decisions.At(timestamp.add(at, duration.minutes(-1))),
      batch: 10,
    )
    == Ok(1)
  assert record(env, desk, key).ended == Some(ending.DeadlinePassed)
  let assert Ok(Some(head)) = decisions_postgres.head(env.pool, key)
  assert head.status == store.Expired
  assert head.ended
    == Some(ending.BeforeRecommendation(ending.DeadlinePassed))
}
