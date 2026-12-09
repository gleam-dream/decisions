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
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import kit
import pog

/// The trigger each head keeps on its first entry's behalf, as stored,
/// `""` where it is unknown.
fn triggers(env: kit.Env, ids: List(String)) -> List(String) {
  list.map(ids, fn(id) {
    kit.scalar(
      env.db,
      "SELECT coalesce(first_trigger, '') FROM decisions_occurrences
        WHERE id = $1",
      [pog.text(id)],
      decode.string,
    )
  })
}

/// Read the head of every id.
fn heads(env: kit.Env, ids: List(String)) -> List(option.Option(store.Head)) {
  list.map(ids, fn(id) {
    let assert Ok(head) = decisions_postgres.head(env.pool, id)
    head
  })
}

/// The columns migration 5 adds unknown on every head, as on a head
/// written before it.
fn forget_the_new_columns(env: kit.Env) -> Nil {
  let assert Ok(_) =
    pog.query(
      "UPDATE decisions_occurrences
          SET ended = NULL, attempts = NULL, last_failure = NULL,
              first_trigger = NULL",
    )
    |> pog.execute(env.db)
  Nil
}

/// Heads written before migration 5 get their ending, their failed
/// attempts, their last failure and their trigger from their entries, a
/// batch at a time; every other column stays as it was, and a second run
/// finds nothing.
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
  // The append wrote each record's trigger, from its first entry.
  let written = triggers(env, ids)
  assert list.take(written, 3)
    == list.repeat(json.to_string(wire.trigger(trigger)), 3)
  assert !list.contains(written, "")
  let assert [_, Some(failed_head), Some(withdrawn_head), _] = whole
  assert failed_head.attempts == 1
  assert withdrawn_head.ended
    == Some(ending.BeforeRecommendation(ending.Withdrawn("dropped")))
  forget_the_new_columns(env)
  assert triggers(env, ids) == list.repeat("", 4)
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
  assert triggers(env, ids) == written
  assert decisions_postgres.backfill_heads(env.store, env.pool, batch: 3)
    == Ok(0)
}

/// A head written before migration 5 whose record holds an exact number
/// past a float's range (`1e400`) is filled like any other: the backfill
/// never reads the output's numbers as floats.
pub fn backfill_fills_a_head_whose_output_is_an_exact_number_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("backfill_huge")
  let desk = kit.number_desk(env.store, spec)
  let key = kit.tag("huge")
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key:,
      proposal: kit.proposal_of(
        kit.huge(),
        trigger: Trigger("test", kit.tag("trigger")),
        about: kit.ana,
      ),
    ))
  let whole = heads(env, [key])
  let written = triggers(env, [key])
  forget_the_new_columns(env)
  assert decisions_postgres.backfill_heads(env.store, env.pool, batch: 10)
    == Ok(1)
  assert heads(env, [key]) == whole
  assert triggers(env, [key]) == written
}

/// The trigger a head keeps is its record's first entry's: an expectation
/// with one trigger, then a recommendation of the same subject with
/// another, backfills the expectation's, as the append wrote it.
pub fn backfill_keeps_the_first_entry_trigger_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("backfill_first")
  let desk = kit.desk(env.store, spec)
  let key = kit.tag("first")
  let expected = Trigger("test", kit.tag("expected"))
  let recommended = Trigger("test", kit.tag("recommended"))
  let assert Ok(Nil) =
    kit.tx(env, kit.expect(desk, _, key:, trigger: expected, about: kit.ana))
  let assert Ok(_) =
    kit.tx(env, kit.recommend_expected(
      desk,
      _,
      key:,
      proposal: kit.proposal_of(
        spec.name <> "@out",
        trigger: recommended,
        about: kit.ana,
      ),
    ))
  let written = json.to_string(wire.trigger(expected))
  assert triggers(env, [key]) == [written]
  forget_the_new_columns(env)
  assert decisions_postgres.backfill_heads(env.store, env.pool, batch: 10)
    == Ok(1)
  assert triggers(env, [key]) == [written]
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
  kit.legacy(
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
  kit.legacy(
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
  kit.legacy(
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

/// A record dated between the bound's selection and its lock is left as
/// it is. Another transaction holds the record's lock while it dates it;
/// the bound selects the record, still undated as committed, and waits
/// for that lock; the dating commits, and under the lock the bound finds
/// the deadline. A deadline already past does not end it.
pub fn bound_legacy_leaves_a_record_dated_since_its_selection_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("bound_dated")
  let desk = kit.desk(env.store, spec)
  let at = kit.now(env)
  let key = kit.tag("dated_since")
  let trigger = Trigger("test", kit.tag("trigger"))
  kit.legacy(
    env,
    key,
    entry.AttemptFailed(
      point: spec.name,
      trigger:,
      subject: kit.ana,
      failure: model.failure(model.Raised("down")),
    ),
    at,
  )
  // The dating transaction: it locks and dates the record, then waits.
  let dating = process.new_subject()
  process.spawn_unlinked(fn() {
    let _ =
      kit.tx(env, fn(tx) {
        use Nil <- result.try(kit.expect(
          desk,
          tx,
          key:,
          trigger:,
          about: kit.ana,
        ))
        use dated <- result.try(decisions.read_record(desk, tx, key:))
        let pid =
          kit.scalar(
            decisions_postgres.connection(tx),
            "SELECT pg_backend_pid()",
            [],
            decode.int,
          )
        let commit = process.new_subject()
        process.send(dating, #(pid, dated, commit))
        let _ = process.receive(commit, 10_000)
        Ok(Nil)
      })
    Nil
  })
  let assert Ok(#(holder, decisions.NotBegun(dated), commit)) =
    process.receive(dating, 5000)
  assert dated.recommend_by != None
  // The bound, in a process of its own: it selects the record and then
  // waits for the dating transaction's lock.
  let bounded = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      bounded,
      decisions_postgres.bound_legacy(
        env.pool,
        desk,
        recommend_by: decisions.At(timestamp.add(at, duration.minutes(-1))),
        batch: 10,
      ),
    )
  })
  let assert True =
    kit.eventually(5000, fn() {
      kit.scalar(
        env.db,
        "SELECT count(*) FROM pg_stat_activity
          WHERE $1 = ANY(pg_blocking_pids(pid))",
        [pog.int(holder)],
        decode.int,
      )
      == 1
    })
  // The bound selected the record before the dating committed.
  process.send(commit, Nil)
  let assert Ok(answer) = process.receive(bounded, 10_000)
  assert answer == Ok(0)
  assert record(env, desk, key) == dated
}

/// A record whose key is empty is filled and bounded like any other.
pub fn backfill_and_bound_reach_the_empty_key_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("empty_key")
  let desk = kit.desk(env.store, spec)
  let at = kit.now(env)
  kit.legacy(
    env,
    "",
    entry.AttemptFailed(
      point: spec.name,
      trigger: Trigger("test", kit.tag("trigger")),
      subject: kit.ana,
      failure: model.failure(model.Raised("down")),
    ),
    at,
  )
  let whole = heads(env, [""])
  forget_the_new_columns(env)
  assert decisions_postgres.backfill_heads(env.store, env.pool, batch: 10)
    == Ok(1)
  assert heads(env, [""]) == whole
  assert decisions_postgres.bound_legacy(
      env.pool,
      desk,
      recommend_by: decisions.Within(duration.hours(1)),
      batch: 10,
    )
    == Ok(1)
  assert record(env, desk, "").recommend_by != None
}

/// A deadline already past ends every undated record at once, as a lapse.
pub fn bound_legacy_past_the_deadline_ends_the_record_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("bound_past")
  let desk = kit.desk(env.store, spec)
  let at = kit.now(env)
  let key = kit.tag("old")
  kit.legacy(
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
  assert head.ended == Some(ending.BeforeRecommendation(ending.DeadlinePassed))
}
