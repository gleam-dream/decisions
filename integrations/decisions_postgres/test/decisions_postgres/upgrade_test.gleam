//// The upgrade from decisions 0.5 after migration 5: `backfill_heads`
//// fills the heads written before it.

import decisions
import decisions/ending
import decisions/model
import decisions/store
import decisions/vocabulary.{Trigger}
import decisions_postgres
import gleam/list
import gleam/option.{None, Some}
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
