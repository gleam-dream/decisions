//// The schema: `migrate` applies it once however often and from however
//// many callers it runs, the SQL shipped in `priv/migrations` is the same
//// statements, and the constraints name exactly the core's entry kinds and
//// head statuses.

import decisions/ending
import decisions/entry
import decisions/model
import decisions/store.{Head, Stored}
import decisions/vocabulary
import decisions/wire
import decisions_postgres
import decisions_postgres/internal/migrations
import decisions_postgres/queue
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kit
import pog

/// The SQL file a migration ships, as `migrations.all` states it.
fn expected_file(migration: migrations.Migration) -> String {
  let section = fn(statements) {
    list.map(statements, fn(statement) { statement <> ";" })
    |> string.join("\n\n")
  }
  "--- migration:up\n\n"
  <> section(migration.up)
  <> "\n\n--- migration:down\n\n"
  <> section(migration.down)
  <> "\n\n--- migration:end\n"
}

pub fn the_shipped_sql_is_the_statements_migrate_runs_test() {
  list.each(migrations.all(), fn(migration) {
    let expected = expected_file(migration)
    let path = "priv/migrations/" <> migration.file
    case kit.read_file(path) {
      Ok(found) if found == expected -> Nil
      _ -> {
        kit.write_file("build/expected/" <> migration.file, expected)
        panic as {
          path
          <> " differs from migrations.all(); the expected text is in build/expected/"
          <> migration.file
        }
      }
    }
  })
}

pub fn the_schema_accepts_exactly_the_core_entry_kinds_test() {
  assert migrations.kinds == entry.kinds
  let assert [baseline] = migrations.all()
  let quoted =
    list.map(entry.kinds, fn(kind) { "'" <> kind <> "'" })
    |> string.join(", ")
  assert list.any(baseline.up, string.contains(_, "kind IN (" <> quoted <> ")"))
}

pub fn the_schema_accepts_exactly_the_core_statuses_test() {
  assert migrations.statuses == store.status_names
  let assert [baseline] = migrations.all()
  let quoted =
    list.map(migrations.statuses, fn(status) { "'" <> status <> "'" })
    |> string.join(", ")
  assert list.any(baseline.up, string.contains(
    _,
    "status IN (" <> quoted <> ")",
  ))
}

/// `waiting` and its index name the statuses `store.is_waiting` accepts.
pub fn waiting_reads_the_statuses_the_core_calls_waiting_test() {
  let waiting =
    list.filter_map(store.status_names, store.status_of(_, ended: None))
    |> list.filter(store.is_waiting)
    |> list.map(store.status_name)
  assert waiting == ["pending", "recommended", "awaiting", "held"]
  assert !store.is_waiting(
    store.Expired(ending.BeforeRecommendation(ending.DeadlinePassed)),
  )
}

pub fn migrate_again_and_at_once_applies_each_step_once_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let results =
    kit.race(8, 30_000, fn(_) { decisions_postgres.migrate(env.pool) })
  assert list.unique(results) == [Ok(Nil)]
  assert decisions_postgres.migrate(env.pool) == Ok(Nil)
  let versions =
    kit.scalar(
      env.db,
      "SELECT array_agg(version ORDER BY version) FROM decisions_postgres_migrations",
      [],
      decode.list(decode.int),
    )
  assert versions == [1]
}

/// A schema an earlier release made, still on the `search_path`, makes the
/// baseline fail at once: its version table is not the one this release
/// reads, so the baseline runs and meets the old tables.
pub fn a_schema_of_an_earlier_release_on_the_path_fails_the_migration_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let old = "old_" <> int.to_string(kit.unique())
  list.each(
    [
      "CREATE SCHEMA " <> old,
      "CREATE TABLE "
        <> old
        <> ".decisions_schema_migrations (version integer PRIMARY KEY)",
      "INSERT INTO "
        <> old
        <> ".decisions_schema_migrations VALUES (1), (2), (3), (4), (5)",
      "CREATE TABLE " <> old <> ".decisions_occurrences (id text PRIMARY KEY)",
    ],
    fn(sql) {
      let assert Ok(_) = pog.query(sql) |> pog.execute(env.db)
    },
  )
  let config =
    kit.pool_config(1) |> pog.connection_parameter("search_path", old)
  let assert Ok(started) = pog.start(config)
  let migrated =
    decisions_postgres.migrate(decisions_postgres.pool(config.pool_name))
  process.unlink(started.pid)
  process.kill(started.pid)
  let assert Error(decisions_postgres.MigrationFailed(reason)) = migrated
  assert string.contains(reason, "decisions_occurrences")
}

/// Whatever an entry can store, the head can store and read back the same:
/// a failure whose reason holds U+0000, which `jsonb` refuses, is kept on
/// the head as its last failure and on a give-up's ending, and the record
/// takes later appends.
pub fn a_failure_holding_a_nul_is_kept_on_the_head_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let id = kit.tag("nul")
  let at = wire.from_milliseconds(1_800_000_000_000)
  let failure = model.failure(model.Raised("before\u{0000}after"))
  let failed =
    Head(
      point: kit.tag("nul_point"),
      subject: kit.ana,
      status: store.Pending,
      awaiting: [],
      due: Some(at),
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      failures: option.from_result(store.failures(count: 1, last: failure.cause)),
    )
  let port = decisions_postgres.port(env.store)
  let assert Ok(Nil) =
    kit.within(
      env,
      port.append(_, kit.key_of(id), failed, [
        Stored(
          1,
          at,
          "expected",
          "{\"trigger\":{\"kind\":\"test\",\"id\":\"nul\"}}",
        ),
        Stored(2, at, "attempt_failed", "{}"),
      ]),
    )
  assert decisions_postgres.head(env.pool, kit.key_of(id)) == Ok(Some(failed))
  let gave_up =
    Head(
      ..failed,
      status: store.Expired(ending.BeforeRecommendation(ending.GaveUp(failure))),
      due: None,
    )
  let assert Ok(Nil) =
    kit.within(
      env,
      port.append(_, kit.key_of(id), gave_up, [Stored(3, at, "expired", "{}")]),
    )
  assert decisions_postgres.head(env.pool, kit.key_of(id)) == Ok(Some(gave_up))
}

/// Whatever an entry can store, the append takes as a record's first
/// entry: a recommendation whose output holds U+0000 begins its record,
/// and a trigger holding it is kept on the head and read back the same.
pub fn a_first_entry_holding_a_nul_is_appended_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("nul_first")
  let desk = kit.desk(env.store, spec)
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: kit.tag("nul_output"),
      proposal: kit.proposal("before\u{0000}after", about: kit.ana),
    ))
  let trigger = vocabulary.Trigger("te\u{0000}st", "id\u{0000}1")
  let key = kit.tag("nul_trigger")
  let assert Ok(Nil) =
    kit.tx(env, kit.expect(desk, _, key:, trigger:, about: kit.ana))
  let assert Ok([listed]) =
    queue.expectations(env.pool, point: spec.name, limit: 10, after: None)
  assert listed.key == kit.key_of(key)
  assert listed.trigger == trigger
}

/// A first recommendation whose output is an exact number past a float's
/// range (`1e400`) keeps its trigger on the head: the append reads only
/// the trigger, never the output.
pub fn a_first_recommendation_of_an_exact_number_keeps_its_trigger_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("huge_first")
  let desk = kit.number_desk(env.store, spec)
  let trigger = vocabulary.Trigger("test", kit.tag("huge"))
  let key = kit.tag("huge")
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key:,
      proposal: kit.proposal_of(kit.huge(), trigger:, about: kit.ana),
    ))
  assert kit.scalar(
      env.db,
      "SELECT first_trigger FROM decisions_occurrences
        WHERE id = $1",
      [pog.text(key)],
      decode.string,
    )
    == json.to_string(wire.trigger(trigger))
}
