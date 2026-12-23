//// How the port reports a failure in which nothing was written: a
//// statement in a transaction that an earlier statement aborted, a
//// statement the server cancelled, and a pool with no connection to give
//// are all contention (roll back and run again), not an unknown outcome.
//// A transaction that PostgreSQL rolled back never answers `Ok`, also when
//// its body does.

import decisions
import decisions/occurrence
import decisions/store
import decisions/vocabulary.{Approve}
import decisions_postgres
import decisions_postgres/internal/sql
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kit
import pog

fn made(env: kit.Env, desk, spec: kit.Spec) -> String {
  let assert Ok(made) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  decisions.key_to_string(made.id)
}

/// The application's own statement fails and the verb runs after it in
/// the same transaction: nothing can be written any more.
pub fn a_verb_in_an_aborted_transaction_is_contention_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("aborted")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = made(env, desk, spec)
  let assert Error(decisions.StoreFailed(store.Contended(detail))) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      let assert Error(_) =
        pog.query("SELECT 1 / 0")
        |> pog.execute(decisions_postgres.connection(tx))
      decisions.read(desk, tx, occurrence: kit.key_of(id))
    })
  assert string.contains(detail, "25P02")
}

/// The server cancels the verb's statement (`statement_timeout`): the
/// transaction is aborted and nothing was written.
pub fn a_cancelled_statement_is_contention_test() {
  let #(name, store) = kit.store()
  let store = decisions_postgres.with_lock_timeout(store, None)
  let spec = kit.spec("cancelled")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = made(env, desk, spec)
  kit.hold_row(env, "decisions_occurrences", pog.text(id), seconds: 2)
  let assert Error(decisions.StoreFailed(store.Contended(detail))) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      let assert Ok(_) =
        pog.query("SET LOCAL statement_timeout = '100ms'")
        |> pog.execute(decisions_postgres.connection(tx))
      decisions.read(desk, tx, occurrence: kit.key_of(id))
    })
  assert string.contains(detail, "57014")
}

/// No connection was checked out, so nothing was sent.
pub fn no_connection_is_contention_test() {
  let assert store.Contended(_) = sql.store_error(pog.ConnectionUnavailable)
}

/// A statement of the application's own that fails. PostgreSQL then rolls
/// the transaction back whatever its end says.
fn fails(tx: decisions_postgres.Tx) -> Nil {
  let assert Error(_) =
    pog.query("SELECT 1 / 0") |> pog.execute(decisions_postgres.connection(tx))
  Nil
}

/// The body makes a record, then ignores a failed statement of its own and
/// returns `Ok`. PostgreSQL answers the commit with a rollback: the caller
/// hears that nothing was written, and there is no record.
pub fn a_transaction_whose_body_ignored_an_error_is_no_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("ignored")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = kit.tag("ignored")
  let assert Error(decisions.StoreFailed(store.Contended(detail))) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      use made <- result.map(kit.recommend_once(
        desk,
        tx,
        key: id,
        proposal: kit.proposal(spec.name, kit.ana),
      ))
      fails(tx)
      made
    })
  assert string.contains(detail, "25P02")
  assert decisions_postgres.head(env.pool, occurrence: kit.key_of(id))
    == Ok(None)
}

type Own {
  Refused(refusal: decisions.Refusal)
  NotCommitted(error: store.StoreError)
}

/// The same for a body with an error of the application's own.
pub fn a_transaction_with_an_ignored_error_is_no_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("ignored_with")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = kit.tag("ignored_with")
  let answer: Result(Nil, Own) =
    decisions_postgres.transaction_with(
      env.pool,
      lift: NotCommitted,
      body: fn(tx) {
        use _ <- result.map(
          kit.recommend_once(
            desk,
            tx,
            key: id,
            proposal: kit.proposal(spec.name, kit.ana),
          )
          |> result.map_error(Refused),
        )
        fails(tx)
      },
    )
  let assert Error(NotCommitted(store.Contended(_))) = answer
  assert decisions_postgres.head(env.pool, occurrence: kit.key_of(id))
    == Ok(None)
}

/// A verdict that did not commit is no verdict. The same verdict given
/// again, with nothing in the way, releases.
pub fn a_verdict_whose_transaction_rolled_back_is_no_success_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("ignored_verdict")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = made(env, desk, spec)
  let give = fn(then) {
    decisions.give(
      desk,
      // The verdict is taken, and what follows it in the transaction fails.
      in: fn(body) {
        decisions_postgres.transaction(env.pool, fn(tx) {
          use given <- result.map(body(tx))
          then(tx)
          given
        })
      },
      lift: fn(refusal) { refusal },
      act: fn(tx) {
        decisions.open(
          desk,
          tx,
          occurrence: kit.key_of(id),
          by: kit.finance("bia"),
          latest: fn(ref) { ref.revision },
        )
        |> result.map(decisions.with_verdict(_, Approve))
      },
    )
  }
  let assert Error(decisions.StoreFailed(store.Contended(_))) = give(fails)
  let effects = fn() { kit.effects_of(env.db, id) }
  assert effects() == 0
  let assert Ok(decided) = give(fn(_) { Nil })
  let assert occurrence.Released(..) = decided.status
  assert effects() == 1
}

/// A body that expects a statement to fail runs it in a savepoint and goes
/// back to it: the transaction is whole, and it commits.
pub fn an_error_undone_by_a_savepoint_commits_test() {
  let #(name, store) = kit.store()
  let spec = kit.spec("savepoint")
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = kit.tag("savepoint")
  let assert Ok(_) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      use made <- result.map(kit.recommend_once(
        desk,
        tx,
        key: id,
        proposal: kit.proposal(spec.name, kit.ana),
      ))
      let run = fn(text) {
        pog.query(text) |> pog.execute(decisions_postgres.connection(tx))
      }
      let assert Ok(_) = run("SAVEPOINT own")
      fails(tx)
      let assert Ok(_) = run("ROLLBACK TO SAVEPOINT own")
      made
    })
  let assert Ok(Some(_)) =
    decisions_postgres.head(env.pool, occurrence: kit.key_of(id))
}
