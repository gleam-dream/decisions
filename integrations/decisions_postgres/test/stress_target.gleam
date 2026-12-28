//// A `decisions_otp_bench/stress.Target` over PostgreSQL, so the race and crash
//// scenarios written once in `decisions_otp_bench/stress` run against this
//// adapter.
////
//// Each target lives in a schema of its own: its pool's `search_path`
//// names it, and `migrate` creates the tables there. The store's clock is
//// the database's plus an offset that `advance` moves. Production delivery
//// of wake-ups and notices is Grind's (`decisions_postgres.wake_worker`
//// and `settlement_worker`); the `Backlog` here exists only so that the
//// shared scenarios can drive `decisions_otp/runtime` over these tables.
//// Triggers live in a test-only table, `test_triggers`. The columns that
//// the backlog needs beside production's (`version`, `attempts`,
//// `until_ms`) are added to the three tables of jobs in this schema only,
//// with a sequence that gives every insert and every update a version of its
//// own, so that no statement, production's included, can forget it.
////
//// `restart` is not a server restart: it stops the runtime and its pool and
//// opens a new pool over the same schema, so what the scenarios called
//// "restart" checks that nothing lives in the node's processes, not that
//// PostgreSQL recovers; the test script owns the cluster and cannot
//// restart it under a running suite.

import decisions
import decisions/conformance
import decisions/page
import decisions/store.{type StoreError, type Wake, Notice, Wake}
import decisions/vocabulary.{Validator}
import decisions/wire
import decisions_otp/backlog.{
  type Backlog, type Job, type Received, Aside, Backlog, Failed, FailedForGood,
  NotYet, NoticeJob, Pending, Received, Remove, SetAside, Submitted, TriggerJob,
  WakeJob,
}
import decisions_otp_bench/stress.{type Target, Target}
import decisions_postgres
import decisions_postgres/internal/sql
import decisions_postgres/queue
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import kit
import pog

type Claims

@external(erlang, "kit_ffi", "claims_new")
fn claims_new() -> Claims

@external(erlang, "kit_ffi", "claim")
fn claim(claims: Claims, id: Int) -> Bool

@external(erlang, "kit_ffi", "unclaim")
fn unclaim(claims: Claims, id: Int) -> Nil

/// A fresh target in a new schema, over a new Grind runtime (no consumers:
/// the scenarios deliver through `decisions_otp/runtime` and this
/// backlog).
pub fn fresh() -> Result(Target(decisions_postgres.Tx), String) {
  let schema = "stress_" <> int.to_string(kit.unique())
  let offset = kit.offset_new()
  let claims = claims_new()
  over(schema, offset, claims)
}

fn over(
  schema: String,
  offset: kit.Offset,
  claims: Claims,
) -> Result(Target(decisions_postgres.Tx), String) {
  let #(name, store) = kit.store()
  let options = kit.Options(..kit.options(), pool_size: 40)
  let env = kit.start_with(name, store, schema, options, [], [])
  let db = env.db
  use _ <- result.try(
    list.try_each(
      [
        "CREATE TABLE IF NOT EXISTS test_rows (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, tbl text NOT NULL, value text NOT NULL)",
        "CREATE TABLE IF NOT EXISTS test_triggers (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, key text NOT NULL, payload text NOT NULL, set_aside_at timestamptz, set_aside_reason text)",
        "CREATE SEQUENCE IF NOT EXISTS test_versions",
        "CREATE OR REPLACE FUNCTION test_new_version() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.version := nextval('test_versions'); RETURN NEW; END $$",
        ..list.flat_map(
          ["decisions_wakes", "decisions_settled", "test_triggers"],
          fn(table) {
            [
              "ALTER TABLE "
                <> table
                <> " ADD COLUMN IF NOT EXISTS version bigint NOT NULL DEFAULT nextval('test_versions'), ADD COLUMN IF NOT EXISTS attempts integer NOT NULL DEFAULT 0, ADD COLUMN IF NOT EXISTS until_ms bigint NOT NULL DEFAULT 0",
              "CREATE INDEX IF NOT EXISTS "
                <> table
                <> "_version ON "
                <> table
                <> " (version)",
              "CREATE OR REPLACE TRIGGER test_new_version BEFORE UPDATE ON "
                <> table
                <> " FOR EACH ROW EXECUTE FUNCTION test_new_version()",
            ]
          },
        )
      ],
      fn(sql) { pog.query(sql) |> pog.execute(db) |> result.replace(Nil) },
    )
    |> result.map_error(string.inspect),
  )
  let base = decisions_postgres.port(store)
  let clock = fn(tx) {
    base.now(tx)
    |> result.map(timestamp.add(
      _,
      duration.milliseconds(kit.offset_get(offset)),
    ))
  }
  let port = store.Port(..base, now: clock)
  Ok(Target(
    adapter: conformance.Adapter(
      port:,
      inspect: decisions_postgres.inspection(),
      transaction: fn(body) { kit.own_as_text(env, body) },
      cleanup: fn() { kit.stop(env) },
    ),
    backlog: backlog(
      env,
      fn() {
        let assert Ok(now) = kit.within(env, clock)
        now
      },
      claims,
    ),
    add: fn(tx, table, row) {
      pog.query("INSERT INTO test_rows (tbl, value) VALUES ($1, $2)")
      |> pog.parameter(pog.text(table))
      |> pog.parameter(pog.text(row))
      |> pog.execute(decisions_postgres.connection(tx))
      |> result.replace(Nil)
      |> result.map_error(string.inspect)
    },
    rows: fn(tx, table) {
      pog.query("SELECT value FROM test_rows WHERE tbl = $1 ORDER BY id")
      |> pog.parameter(pog.text(table))
      |> pog.returning(decode.at([0], decode.string))
      |> pog.execute(decisions_postgres.connection(tx))
      |> result.map(fn(returned) { returned.rows })
      |> result.map_error(string.inspect)
    },
    queue: fn(set, limit) {
      queue.page(
        env.pool,
        for: Validator("stress-queue-reader", [set]),
        limit: page.size(limit),
        after: None,
      )
      |> result.map(list.map(_, fn(card) { card.occurrence }))
      |> result.map_error(string.inspect)
    },
    advance: fn(by: Duration) {
      kit.offset_add(offset, duration.to_milliseconds(by))
    },
    poison: fn(id) { poison(db, decisions.key_to_string(id)) },
    // The cluster is the test script's own, so nothing else waits in it.
    blocked: fn() {
      pog.query(
        "SELECT count(*) FROM pg_stat_activity
           WHERE cardinality(pg_blocking_pids(pid)) > 0",
      )
      |> pog.returning(decode.at([0], decode.int))
      |> pog.execute(db)
      |> result.map(fn(found) { found.rows != [0] })
      |> result.unwrap(False)
    },
    restart: fn() {
      // A database restart: the runtime and its pool stop; a new pool over
      // the same schema finds what was committed.
      kit.stop(env)
      over(schema, offset, claims)
    },
  ))
}

/// Damage the first entry of an occurrence, as an older codec's record
/// would look. The append-only trigger is disabled for the one statement,
/// as the table's owner can.
fn poison(db: pog.Connection, id: String) -> Result(Nil, String) {
  pog.transaction(db, fn(tx) {
    let run = fn(sql) {
      pog.query(sql)
      |> pog.parameter(pog.text(id))
      |> pog.execute(tx)
      |> result.replace(Nil)
    }
    let plain = fn(sql) {
      pog.query(sql)
      |> pog.execute(tx)
      |> result.replace(Nil)
    }
    use Nil <- result.try(plain(
      "ALTER TABLE decisions_entries DISABLE TRIGGER decisions_entries_append_only",
    ))
    use Nil <- result.try(run(
      "UPDATE decisions_entries SET event = '{not json'
       WHERE occurrence_id = $1 AND seq = 1",
    ))
    plain(
      "ALTER TABLE decisions_entries ENABLE TRIGGER decisions_entries_append_only",
    )
  })
  |> result.map_error(string.inspect)
}

fn backlog(
  env: kit.Env,
  now: fn() -> Timestamp,
  claims: Claims,
) -> Backlog(decisions_postgres.Tx) {
  let db = env.db
  Backlog(
    transaction: fn(body) { kit.own_as_text(env, body) },
    now:,
    due: fn(at, limit) {
      pog.query(
        "SELECT attempts, version, point, occurrence_id, decisions_ms(at)
         FROM decisions_wakes
         WHERE set_aside_at IS NULL AND at <= decisions_at($1) AND until_ms <= $1
         ORDER BY at, id LIMIT $2",
      )
      |> pog.parameter(pog.int(wire.milliseconds(at)))
      |> pog.parameter(pog.int(limit))
      |> pog.returning(received(wake_from(2)))
      |> rows(db)
    },
    add_wake: fn(tx, wake: Wake) {
      pog.query(
        "INSERT INTO decisions_wakes (point, occurrence_id, at)
         VALUES ($1, $2, decisions_at($3))
         ON CONFLICT (point, occurrence_id, at) WHERE set_aside_at IS NULL
         DO NOTHING",
      )
      |> wake_parameters(wake)
      |> fn(write) { write_wakes(tx, wake.occurrence, fn() { write }) }
      |> result.replace(Nil)
    },
    undelivered: fn(limit) {
      pog.query(
        "SELECT attempts, version, id, point, occurrence_id
         FROM decisions_settled
         WHERE delivered_at IS NULL AND set_aside_at IS NULL AND until_ms <= $2
         ORDER BY id LIMIT $1",
      )
      |> pog.parameter(pog.int(limit))
      |> pog.parameter(pog.int(wire.milliseconds(now())))
      |> pog.returning(received(pending_from(2)))
      |> rows(db)
    },
    submit: fn(tx, key, payload) {
      pog.query("INSERT INTO test_triggers (key, payload) VALUES ($1, $2)")
      |> pog.parameter(pog.text(decisions.key_to_string(key)))
      |> pog.parameter(pog.text(payload))
      |> rows(decisions_postgres.connection(tx))
      |> result.replace(Nil)
    },
    claim_trigger: fn() {
      pog.query(
        "SELECT id FROM test_triggers
         WHERE set_aside_at IS NULL AND until_ms <= $1 ORDER BY id LIMIT 256",
      )
      |> pog.parameter(pog.int(wire.milliseconds(now())))
      |> pog.returning(decode.at([0], decode.int))
      |> rows(db)
      |> result.try(claim_first(db, claims, now, _))
    },
    release: fn(submitted: backlog.Submitted) { unclaim(claims, submitted.id) },
    // One statement, over the version the worker received: a write that
    // came first gave the row another.
    move: fn(tx, received, next) {
      let Received(job:, version:, ..) = received
      let #(table, identity, key) = named(job)
      let update = fn(set, parameters) {
        #("UPDATE " <> table <> " SET " <> set, parameters)
      }
      let write = fn() {
        let now = pog.int(wire.milliseconds(now()))
        let aside = "set_aside_at = clock_timestamp(), set_aside_reason = $3"
        let #(write, parameters) = case next, job {
          Remove, NoticeJob(_) -> update("delivered_at = clock_timestamp()", [])
          Remove, _ -> #("DELETE FROM " <> table, [])
          Failed, _ ->
            update(
              "attempts = attempts + 1, until_ms = $3::bigint + "
                <> backoff("attempts"),
              [now],
            )
          NotYet(after_failures:), _ ->
            update("until_ms = $3::bigint + " <> backoff("$4::integer - 1"), [
              now,
              pog.int(after_failures),
            ])
          SetAside(reason:), _ -> update(aside, [pog.text(reason)])
          FailedForGood(reason:), _ ->
            update(aside <> ", attempts = attempts + 1", [pog.text(reason)])
        }
        pog.query(
          write <> " WHERE version = $1 AND " <> identity <> " = $2 RETURNING 1",
        )
        |> pog.parameter(pog.int(version))
        |> pog.parameter(pog.text(key))
        |> list.fold(parameters, _, pog.parameter)
        |> pog.returning(decode.at([0], decode.int))
      }
      case job {
        WakeJob(wake:) -> write_wakes(tx, wake.occurrence, write)
        NoticeJob(_) | TriggerJob(_) ->
          rows(write(), decisions_postgres.connection(tx))
      }
      |> result.map(fn(found) { found != [] })
    },
    // As the package's own wake-up worker does: the head is marked set
    // aside (which `waiting` leaves out), its queue rows go, and its
    // pending wake-ups are set aside.
    set_aside_occurrence: fn(tx, occurrence, reason) {
      pog.query(
        "WITH head AS (
           UPDATE decisions_occurrences
           SET set_aside_at = clock_timestamp(), set_aside_reason = $2
           WHERE id = $1 AND set_aside_at IS NULL
         ), queues AS (
           DELETE FROM decisions_awaiting WHERE occurrence_id = $1
         )
         UPDATE decisions_wakes
         SET set_aside_at = clock_timestamp(), set_aside_reason = $2
         WHERE occurrence_id = $1 AND set_aside_at IS NULL",
      )
      |> pog.parameter(pog.text(occurrence))
      |> pog.parameter(pog.text(reason))
      |> fn(write) { write_wakes(tx, occurrence, fn() { write }) }
      |> result.replace(Nil)
    },
    aside: fn() { aside(db) },
  )
}

fn aside(db: pog.Connection) -> Result(List(backlog.Aside), StoreError) {
  let kept = fn(table, columns, job: fn(Int) -> decode.Decoder(Job)) {
    pog.query(
      "SELECT set_aside_reason, attempts, decisions_ms(set_aside_at), "
      <> columns
      <> " FROM "
      <> table
      <> " WHERE set_aside_at IS NOT NULL",
    )
    |> pog.returning({
      use reason <- decode.field(0, decode.string)
      use attempts <- decode.field(1, decode.int)
      use at <- decode.field(2, decode.int)
      use job <- decode.then(job(3))
      decode.success(Aside(
        job:,
        reason:,
        attempts:,
        at: wire.from_milliseconds(at),
      ))
    })
    |> rows(db)
  }
  use wakes <- result.try(
    kept("decisions_wakes", "point, occurrence_id, decisions_ms(at)", fn(from) {
      decode.map(wake_from(from), WakeJob)
    }),
  )
  use notices <- result.try(
    kept("decisions_settled", "id, point, occurrence_id", fn(from) {
      decode.map(pending_from(from), NoticeJob)
    }),
  )
  use triggers <- result.map(
    kept("test_triggers", "id, key, payload", fn(from) {
      decode.map(submitted_from(from), TriggerJob)
    }),
  )
  list.flatten([wakes, notices, triggers])
  |> list.sort(fn(a, b) { timestamp.compare(a.at, b.at) })
}

/// How long a failed job waits before it is offered again, as the OTP
/// store's default `retry_backoff`.
const retry_backoff_ms = 1000

/// The backoff after one more failure than `earlier`, an SQL expression:
/// doubled for each of them, at most 64 times the first, as in the OTP store.
fn backoff(earlier: String) -> String {
  int.to_string(retry_backoff_ms)
  <> " * (1 << greatest(0, least("
  <> earlier
  <> ", 6)))"
}

/// The first of the triggers that no worker holds, claimed. Claimed, then read:
/// a trigger another worker moved between the first read and the claim is
/// released and skipped, and what is handed out is the row as it is under the
/// claim.
fn claim_first(
  db: pog.Connection,
  claims: Claims,
  now: fn() -> Timestamp,
  ids: List(Int),
) -> Result(Option(Received(backlog.Submitted)), StoreError) {
  case ids {
    [] -> Ok(None)
    [id, ..rest] ->
      case claim(claims, id) {
        False -> claim_first(db, claims, now, rest)
        True ->
          case waiting_trigger(db, id, now()) {
            Ok([received, ..]) -> Ok(Some(received))
            Ok([]) -> {
              unclaim(claims, id)
              claim_first(db, claims, now, rest)
            }
            Error(error) -> {
              unclaim(claims, id)
              Error(error)
            }
          }
      }
  }
}

fn waiting_trigger(
  db: pog.Connection,
  id: Int,
  now: Timestamp,
) -> Result(List(Received(backlog.Submitted)), StoreError) {
  pog.query(
    "SELECT attempts, version, id, key, payload FROM test_triggers
     WHERE id = $1 AND set_aside_at IS NULL AND until_ms <= $2",
  )
  |> pog.parameter(pog.int(id))
  |> pog.parameter(pog.int(wire.milliseconds(now)))
  |> pog.returning(received(submitted_from(2)))
  |> rows(db)
}

/// Write an occurrence's wake-ups. It is the only way this backlog writes
/// them, so the order of the two locks is written once: the occurrence's,
/// taken as the port's `load` takes it, also when it has no record, and then
/// those of the rows `write` changes. `write` is made under the first lock, so
/// a clock it reads is not older than the wait for the lock.
fn write_wakes(
  tx: decisions_postgres.Tx,
  occurrence: String,
  write: fn() -> pog.Query(a),
) -> Result(List(a), StoreError) {
  let connection = decisions_postgres.connection(tx)
  use _ <- result.try(
    pog.query("SELECT count(*) FROM decisions_load($1, NULL)")
    |> pog.parameter(pog.text(occurrence))
    |> rows(connection),
  )
  rows(write(), connection)
}

/// The table a job is in, what names it there, and its name.
fn named(job: Job) -> #(String, String, String) {
  case job {
    WakeJob(wake:) -> #(
      "decisions_wakes",
      "point || '|' || occurrence_id || '|' || decisions_ms(at)",
      wake.point
        <> "|"
        <> wake.occurrence
        <> "|"
        <> int.to_string(wire.milliseconds(wake.at)),
    )
    NoticeJob(pending:) -> #(
      "decisions_settled",
      "id::text",
      int.to_string(pending.id),
    )
    TriggerJob(submitted:) -> #(
      "test_triggers",
      "id::text",
      int.to_string(submitted.id),
    )
  }
}

fn wake_parameters(query: pog.Query(a), wake: Wake) -> pog.Query(a) {
  query
  |> pog.parameter(pog.text(wake.point))
  |> pog.parameter(pog.text(wake.occurrence))
  |> pog.parameter(pog.int(wire.milliseconds(wake.at)))
}

/// A job in the columns after its attempts and its version.
fn received(job: decode.Decoder(a)) -> decode.Decoder(Received(a)) {
  use attempts <- decode.field(0, decode.int)
  use version <- decode.field(1, decode.int)
  use job <- decode.then(job)
  decode.success(Received(job:, attempts:, version:))
}

fn wake_from(column: Int) -> decode.Decoder(Wake) {
  use point <- decode.field(column, decode.string)
  use occurrence <- decode.field(column + 1, decode.string)
  use at <- decode.field(column + 2, decode.int)
  decode.success(Wake(point:, occurrence:, at: wire.from_milliseconds(at)))
}

fn pending_from(column: Int) -> decode.Decoder(backlog.Pending) {
  use id <- decode.field(column, decode.int)
  use point <- decode.field(column + 1, decode.string)
  use occurrence <- decode.field(column + 2, decode.string)
  decode.success(Pending(id:, notice: Notice(point:, occurrence:)))
}

fn submitted_from(column: Int) -> decode.Decoder(backlog.Submitted) {
  use id <- decode.field(column, decode.int)
  use key <- decode.field(column + 1, stored_key())
  use payload <- decode.field(column + 2, decode.string)
  decode.success(Submitted(id:, key:, payload:))
}

fn rows(
  query: pog.Query(a),
  connection: pog.Connection,
) -> Result(List(a), StoreError) {
  pog.execute(query, connection)
  |> result.map(fn(returned) { returned.rows })
  |> result.map_error(sql.store_error)
}

/// A trigger's key as the table stores it: the text of a key it was given.
fn stored_key() -> decode.Decoder(decisions.Key) {
  use text <- decode.then(decode.string)
  case decisions.key(text) {
    Ok(key) -> decode.success(key)
    Error(_) -> {
      let assert Ok(zero) = decisions.key("-")
      decode.failure(zero, "Key")
    }
  }
}
