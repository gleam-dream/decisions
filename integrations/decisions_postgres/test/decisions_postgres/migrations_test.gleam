//// The schema: `migrate` applies it once however often and from however
//// many callers it runs, the SQL shipped in `priv/migrations` is the same
//// statements, and the constraints name exactly the core's entry kinds and
//// head statuses.

import decisions
import decisions/ending
import decisions/entry
import decisions/model
import decisions/store.{type Head, type Stored, Head, Stored}
import decisions/vocabulary
import decisions/wire
import decisions_postgres
import decisions_postgres/internal/migrations
import decisions_postgres/queue
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/timestamp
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
  let assert Ok(last) =
    list.find(migrations.all(), fn(migration) { migration.version == 4 })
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
  assert versions == [1, 2, 3, 4, 5]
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
/// seventeen arguments. From version 2, `migrate` removes them again; from
/// version 5 on, the only `decisions_append` is the stub of fifteen
/// arguments that refuses a node of the release before.
pub fn version_3_removes_the_bundle_state_and_its_down_restores_it_test() {
  let #(name, store) = kit.store()
  {
    use env <- kit.run_in_own_schema_at(name, store, 3)
    assert bundle_state(env.db) == #(0, 0, [15])
    let assert Ok(third) =
      list.find(migrations.all(), fn(migration) { migration.version == 3 })
    run_statements(env.db, third.down)
    assert bundle_state(env.db) == #(2, 2, [15, 17])
  }
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema_at(name, store, 2)
  assert bundle_state(env.db) == #(2, 2, [15, 17])
  assert decisions_postgres.migrate(env.pool) == Ok(Nil)
  assert bundle_state(env.db) == #(0, 0, [15])
}

/// The append of fifteen arguments version 1 defines, as a node of the
/// release before version 5 calls it.
fn append_v1(
  db: pog.Connection,
  id: String,
  head: Head,
  entries: List(Stored),
) -> Result(Nil, pog.QueryError) {
  pog.query(
    "SELECT decisions_append($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15)",
  )
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(head.point))
  |> pog.parameter(pog.text(head.subject.kind))
  |> pog.parameter(pog.text(head.subject.id))
  |> pog.parameter(pog.text(store.status_name(head.status)))
  |> pog.parameter(pog.array(pog.text, head.awaiting))
  |> pog.parameter(pog.array(pog.text, head.approved))
  |> pog.parameter(pog.array(pog.text, head.may_not_decide))
  |> pog.parameter(pog.nullable(at_ms, head.due))
  |> pog.parameter(at_ms(head.arrived))
  |> pog.parameter(pog.bool(head.review_pending))
  |> pog.parameter(pog.array(pog.int, list.map(entries, fn(e) { e.seq })))
  |> pog.parameter(pog.array(at_ms, list.map(entries, fn(e) { e.at })))
  |> pog.parameter(pog.array(pog.text, list.map(entries, fn(e) { e.kind })))
  |> pog.parameter(pog.array(pog.text, list.map(entries, fn(e) { e.event })))
  |> pog.execute(db)
  |> result.replace(Nil)
}

fn at_ms(at: timestamp.Timestamp) -> pog.Value {
  pog.int(wire.milliseconds(at))
}

/// A head written before version 5 reads its new columns as none: no
/// ending, no attempts, no last failure, while its status stays as
/// written. The head the same record gets once it is written again holds
/// them.
pub fn a_head_written_before_version_5_reads_its_new_columns_as_none_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema_at(name, store, 4)
  let id = kit.tag("before_v5")
  let at = wire.from_milliseconds(1_800_000_000_000)
  let written =
    Head(
      point: kit.tag("before_v5_point"),
      subject: kit.ana,
      status: store.Expired,
      awaiting: [],
      due: None,
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      ended: None,
      attempts: 0,
      last_failure: None,
    )
  let assert Ok(Nil) =
    append_v1(env.db, id, written, [Stored(1, at, "expected", "{}")])
  assert decisions_postgres.migrate(env.pool) == Ok(Nil)
  assert decisions_postgres.head(env.pool, id) == Ok(Some(written))
  let ended =
    Head(
      ..written,
      ended: Some(ending.BeforeRecommendation(ending.Withdrawn("dropped"))),
      attempts: 1,
      last_failure: Some(model.Raised("down")),
    )
  let port = decisions_postgres.port(env.store)
  let assert Ok(Nil) =
    kit.within(env, port.append(_, id, ended, [Stored(2, at, "expired", "{}")]))
  assert decisions_postgres.head(env.pool, id) == Ok(Some(ended))
}

/// The SQLSTATE of a query that failed in the database, and its message.
fn refused(result: Result(a, pog.QueryError)) -> #(String, String) {
  case result {
    Error(pog.PostgresqlError(code:, message:, ..)) -> #(code, message)
    other -> #("not refused", string.inspect(other))
  }
}

/// From version 5, a node of the release before can neither write nor
/// read: the append of fifteen arguments it calls raises SQLSTATE 55000,
/// naming the upgrade, and writes nothing. So every head written after
/// version 5 is written by this release, whole.
pub fn the_old_append_raises_55000_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let id = kit.tag("old_append")
  let at = wire.from_milliseconds(1_800_000_000_000)
  let pending =
    Head(
      point: kit.tag("old_append_point"),
      subject: kit.ana,
      status: store.Pending,
      awaiting: [],
      due: None,
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      ended: None,
      attempts: 1,
      last_failure: Some(model.Raised("down")),
    )
  let #(code, message) =
    refused(
      append_v1(env.db, id, pending, [Stored(1, at, "attempt_failed", "{}")]),
    )
  assert code == "55000"
  assert string.contains(message, "decisions 0.6")
  assert decisions_postgres.head(env.pool, id) == Ok(None)
}

/// The same for the read every verb of the release before makes first.
pub fn the_old_load_raises_55000_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let #(code, message) =
    refused(
      pog.query("SELECT * FROM decisions_load($1, NULL)")
      |> pog.parameter(pog.text(kit.tag("old_load")))
      |> pog.execute(env.db),
    )
  assert code == "55000"
  assert string.contains(message, "decisions 0.6")
}

/// Version 5 cannot be undone: its `down` refuses and changes nothing,
/// since a node of the release before would read a split deadline as
/// none and fail on an ending it does not know.
pub fn version_5_has_no_way_down_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let assert [fifth, ..] = list.reverse(migrations.all())
  assert fifth.version == 5
  let #(code, message) =
    refused(
      pog.transaction(env.db, fn(tx) {
        list.try_each(fifth.down, fn(statement) {
          pog.query(statement) |> pog.execute(tx) |> result.replace(Nil)
        })
      })
      |> result.map_error(fn(error) {
        case error {
          pog.TransactionQueryError(error) | pog.TransactionRolledBack(error) ->
            error
        }
      }),
    )
  assert code == "55000"
  assert string.contains(message, "no rollback to 0.5")
  let versions =
    kit.scalar(
      env.db,
      "SELECT array_agg(version ORDER BY version) FROM decisions_schema_migrations",
      [],
      decode.list(decode.int),
    )
  assert versions == [1, 2, 3, 4, 5]
}

/// This release on a schema not migrated to version 5 fails with an error
/// that says to migrate, not with an undefined function.
pub fn a_schema_before_version_5_asks_for_migrate_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema_at(name, store, 4)
  let port = decisions_postgres.port(env.store)
  let assert Error(store.Conflict(detail)) =
    kit.within(env, port.load(_, kit.tag("unmigrated")))
  assert string.contains(detail, "decisions_postgres.migrate")
  let at = wire.from_milliseconds(1_800_000_000_000)
  let head =
    Head(
      point: kit.tag("unmigrated_point"),
      subject: kit.ana,
      status: store.Pending,
      awaiting: [],
      due: None,
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      ended: None,
      attempts: 0,
      last_failure: None,
    )
  let assert Error(store.Conflict(detail)) =
    kit.within(
      env,
      port.append(_, kit.tag("unmigrated"), head, [
        Stored(1, at, "expected", "{}"),
      ]),
    )
  assert string.contains(detail, "decisions_postgres.migrate")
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
  // At version 3, a record written under the check of eighteen kinds, by
  // the append of fifteen arguments a node of that release calls.
  use env <- kit.run_in_own_schema_at(name, store, 3)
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
      ended: None,
      attempts: 0,
      last_failure: None,
    )
  let assert Ok(Nil) =
    append_v1(env.db, id, head, [Stored(1, at, "recommended", "{}")])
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
      due: None,
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      ended: None,
      attempts: 1,
      last_failure: Some(failure.cause),
    )
  let port = decisions_postgres.port(env.store)
  let assert Ok(Nil) =
    kit.within(
      env,
      port.append(_, id, failed, [
        Stored(1, at, "attempt_failed", "{}"),
      ]),
    )
  assert decisions_postgres.head(env.pool, id) == Ok(Some(failed))
  let gave_up =
    Head(
      ..failed,
      status: store.Expired,
      ended: Some(ending.BeforeRecommendation(ending.GaveUp(failure))),
    )
  let assert Ok(Nil) =
    kit.within(
      env,
      port.append(_, id, gave_up, [Stored(2, at, "expired", "{}")]),
    )
  assert decisions_postgres.head(env.pool, id) == Ok(Some(gave_up))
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
    kit.tx(env, decisions.recommend_once(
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
  assert listed.key == key
  assert listed.trigger == Some(trigger)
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
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key:,
      proposal: kit.proposal_of(kit.huge(), trigger:, about: kit.ana),
    ))
  assert kit.scalar(
      env.db,
      "SELECT coalesce(first_trigger, '') FROM decisions_occurrences
        WHERE id = $1",
      [pog.text(key)],
      decode.string,
    )
    == json.to_string(wire.trigger(trigger))
}
