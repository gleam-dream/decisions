//// The schema: `migrate` applies it once however often and from however
//// many callers it runs, the SQL shipped in `priv/migrations` is the same
//// statements, and the constraints name exactly the core's entry kinds and
//// head statuses.

import decisions/entry
import decisions/store.{Head, Stored}
import decisions/wire
import decisions_postgres
import decisions_postgres/internal/migrations
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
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
  assert migrations.kinds_v4 == entry.kinds
  let assert Ok(last) = list.last(migrations.all())
  let quoted = fn(kinds) {
    list.map(kinds, fn(kind) { "'" <> kind <> "'" })
    |> string.join(", ")
  }
  assert list.any(last.up, string.contains(
    _,
    "kind IN (" <> quoted(entry.kinds) <> ")",
  ))
  // Version 1 created the narrower check, and version 4 restores it on the
  // way down.
  let assert [first, ..] = migrations.all()
  assert list.any(first.up, string.contains(
    _,
    "kind IN (" <> quoted(migrations.kinds_v1) <> ")",
  ))
  assert list.any(last.down, string.contains(
    _,
    "kind IN (" <> quoted(migrations.kinds_v1) <> ")",
  ))
}

pub fn the_schema_accepts_exactly_the_core_statuses_test() {
  assert migrations.statuses_v1 == list.map(store.statuses, store.status_name)
  let assert [first, ..] = migrations.all()
  let quoted =
    list.map(migrations.statuses_v1, fn(status) { "'" <> status <> "'" })
    |> string.join(", ")
  assert list.any(first.up, string.contains(_, "status IN (" <> quoted <> ")"))
}

/// `waiting` and its index name the statuses `store.is_waiting` accepts.
pub fn waiting_reads_the_statuses_the_core_calls_waiting_test() {
  let waiting =
    list.filter(store.statuses, store.is_waiting)
    |> list.map(store.status_name)
  assert waiting == ["pending", "recommended", "awaiting", "held"]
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
      "SELECT array_agg(version ORDER BY version) FROM decisions_schema_migrations",
      [],
      decode.list(decode.int),
    )
  assert versions == [1, 2, 3, 4]
}

/// What is left of the bundle state of version 2 in the schema the
/// connection resolves first: the head's bundle columns, the check and
/// index named `decisions_occurrences_bundle`, and the argument counts of
/// every `decisions_append`.
fn bundle_state(db: pog.Connection) -> #(Int, Int, List(Int)) {
  #(
    kit.scalar(
      db,
      "SELECT count(*)::int FROM information_schema.columns
       WHERE table_schema = current_schema()
         AND table_name = 'decisions_occurrences'
         AND column_name IN ('bundle_key', 'bundle_size')",
      [],
      decode.int,
    ),
    kit.scalar(
      db,
      "SELECT (SELECT count(*) FROM pg_constraint c
                WHERE c.connamespace = current_schema()::regnamespace
                  AND c.conname = 'decisions_occurrences_bundle')::int
            + (SELECT count(*) FROM pg_indexes i
                WHERE i.schemaname = current_schema()
                  AND i.indexname = 'decisions_occurrences_bundle')::int",
      [],
      decode.int,
    ),
    kit.scalar(
      db,
      "SELECT coalesce(array_agg(p.pronargs::int ORDER BY p.pronargs), '{}')
         FROM pg_proc p
        WHERE p.pronamespace = current_schema()::regnamespace
          AND p.proname = 'decisions_append'",
      [],
      decode.list(decode.int),
    ),
  )
}

fn run_statements(db: pog.Connection, statements: List(String)) -> Nil {
  let assert Ok(Nil) =
    pog.transaction(db, fn(tx) {
      list.try_each(statements, fn(statement) {
        pog.query(statement) |> pog.execute(tx)
      })
    })
  Nil
}

/// Version 3 removes everything version 2 added, and its `down` puts it
/// back: the columns, their check, their index and the append of
/// seventeen arguments.
pub fn version_3_removes_the_bundle_state_and_its_down_restores_it_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  assert bundle_state(env.db) == #(0, 0, [15])
  // Steps come down in reverse order: version 4 first, then version 3.
  let assert [fourth, third, ..] = list.reverse(migrations.all())
  assert #(fourth.version, third.version) == #(4, 3)
  run_statements(env.db, fourth.down)
  run_statements(env.db, third.down)
  assert bundle_state(env.db) == #(2, 2, [15, 17])
  assert decisions_postgres.migrate(env.pool) == Ok(Nil)
  assert bundle_state(env.db) == #(0, 0, [15])
}

/// Whether the entry-kind check of the schema the connection resolves
/// first is marked valid.
fn kind_check_is_validated(db: pog.Connection) -> Bool {
  kit.scalar(
    db,
    "SELECT c.convalidated FROM pg_constraint c
      WHERE c.connamespace = current_schema()::regnamespace
        AND c.conname = 'decisions_entries_kind'",
    [],
    decode.bool,
  )
}

fn insert_entry(
  db: pog.Connection,
  id: String,
  seq: Int,
  kind: String,
) -> String {
  case
    pog.query(
      "INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event)
       VALUES ($1, $2, clock_timestamp(), $3, '{}')",
    )
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.int(seq))
    |> pog.parameter(pog.text(kind))
    |> pog.execute(db)
  {
    Ok(_) -> "accepted"
    Error(pog.ConstraintViolated(constraint:, ..)) -> constraint
    Error(error) -> string.inspect(error)
  }
}

/// Version 4 leaves the widened entry-kind check `NOT VALID`, so that the
/// migration scans no row under its exclusive lock. That is safe, and this
/// shows why: a row written under the narrower check passes the wider one,
/// every row written afterwards is checked whether or not the constraint
/// is marked valid, and validating it later, in a transaction of its own,
/// finds no row that fails.
pub fn the_widened_kind_check_holds_without_being_validated_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let assert [fourth, ..] = list.reverse(migrations.all())
  assert fourth.version == 4
  // At version 3, a record written under the check of eighteen kinds.
  run_statements(env.db, fourth.down)
  let id = kit.tag("kinds")
  let at = wire.from_milliseconds(1_800_000_000_000)
  let head =
    Head(
      point: kit.tag("kinds_point"),
      subject: kit.ana,
      status: store.Recommended,
      awaiting: [],
      due: None,
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
    )
  let port = decisions_postgres.port(env.store)
  let assert Ok(Nil) =
    kit.within(
      env,
      port.append(_, id, head, [Stored(1, at, "recommended", "{}")]),
    )
  assert insert_entry(env.db, id, 2, "handed_over") == "decisions_entries_kind"
  // Version 4 widens the check and scans nothing.
  assert decisions_postgres.migrate(env.pool) == Ok(Nil)
  assert kind_check_is_validated(env.db) == False
  // Not validated, and enforced all the same on every new row.
  assert insert_entry(env.db, id, 2, "handed_over") == "accepted"
  assert insert_entry(env.db, id, 3, "shadowed") == "decisions_entries_kind"
  // Validating it later reads every row and finds none that fails.
  run_statements(env.db, [
    "ALTER TABLE decisions_entries VALIDATE CONSTRAINT decisions_entries_kind",
  ])
  assert kind_check_is_validated(env.db) == True
}
