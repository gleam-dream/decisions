//// The PostgreSQL store for `decisions`: the storage port over the
//// application's own transactions, the migrations that create its tables,
//// the Grind workers that deliver wake-ups and settlement notices after a
//// restart, and a thin transaction helper.
////
//// ```gleam
//// import decisions
//// import decisions_postgres
//// import grind
////
//// // Before the runtime starts: a store, desks over its port, workers.
//// let jobs = grind.named(grind_name)
//// let store = decisions_postgres.new(jobs)
//// let refunds = decisions.desk(refund_point(), drives:, under:, over: decisions_postgres.port(store))
//// let config =
////   grind.new(pool_config)
////   |> grind.with_worker(decisions_postgres.wake_worker(store, [decisions.waker(refunds)]))
////
//// // The application's pool, by the name its `pog.Config` registers.
//// let db = decisions_postgres.pool(pool_config.pool_name)
////
//// // At deploy time, or at start-up where the role may run DDL.
//// let assert Ok(Nil) = decisions_postgres.migrate(db)
////
//// // A request: the verb runs in a transaction of its own.
//// case decisions_postgres.transaction(db, decisions.recommend_once(refunds, _, key:, expectation:, proposal:)) {
////   Ok(standing) -> show(standing)
////   Error(decisions_postgres.Refused(refusal)) -> explain(refusal)
////   Error(decisions_postgres.Conflict(_)) -> retry()
////   Error(_) -> try_later()
//// }
//// ```
////
//// ## Who owns what
////
//// | Piece | Owner |
//// | --- | --- |
//// | The connection pool and the Grind runtime | The application (`grind.supervised`, or a pool it starts) |
//// | The workers' registration | The application: `grind.with_worker(wake_worker(..))`, and `settlement_worker(..)` when a point has followers |
//// | The schema | One migration owner: `migrate` at deploy time, or the SQL in `priv/migrations` through the application's tool |
//// | Grind's own schema, at version 15 or later | The application, through Grind: `grind.migrate`, `grind.with_startup_migration`, or Grind's migration files in its tool |
//// | The tables' rows | This package, through the port and the workers |
////
//// ## Guarantees and what provides them
////
//// | Guarantee | Mechanism |
//// | --- | --- |
//// | Entries are never changed or removed | A statement trigger on `decisions_entries` refuses `UPDATE`, `DELETE` and `TRUNCATE` |
//// | A sequence number is held once | Primary key `decisions_entries_pkey (occurrence_id, seq)` |
//// | Entries follow each other without a gap | Foreign key `decisions_entries_no_gap`: entry `n` references entry `n - 1` of its occurrence |
//// | At most one release per occurrence | Unique index `decisions_entries_one_release` on released entries |
//// | Only known entry kinds | Check `decisions_entries_kind`, equal to `decisions/entry.kinds` |
//// | Only known head statuses | Check `decisions_occurrences_status`, equal to `decisions/store.status_names` |
//// | A head holds how it ended exactly when it is expired, and a last failure exactly when it has failed attempts | Checks `decisions_occurrences_ended` and `decisions_occurrences_last_failure` |
//// | A schema an earlier release made is never taken as this one | The version table, `decisions_postgres_migrations`, has a name no earlier release used, so on such a schema the baseline fails on its existing tables |
//// | One admission per id, under concurrent deliveries | `load` locks the head row, or an advisory lock on the id when there is no row yet |
//// | A tool that writes and refuses leaves nothing | `atomically` is a savepoint |
//// | The store's clock | `clock_timestamp()` at the moment of the call (never `now()`, the transaction's start), truncated to the millisecond that entries keep |
//// | A savepoint whose tool raises leaves nothing | `atomically` rolls back to the savepoint, then raises again |
//// | Wake-ups survive a restart, and a cancelled one does nothing | A row in `decisions_wakes` per wake-up and a Grind job admitted in the same transaction; the job delivers only while its row is pending |
//// | One settlement notice per occurrence | Unique constraint `decisions_settled_once` |
//// | A notice reaches what follows, once per database effect | A Grind job admitted in the settling transaction; the follower runs in the transaction that marks the notice delivered |
//// | A job that fails does not leave its row pending | Each worker's ending (`worker.with_ending`) sets the row aside in the transaction that ends the job. It does not run for a job that a person ends or whose input no longer decodes; `sweep` gives those rows a new job |
//// | A delivery abandoned again and again ends set aside, not pending for ever | Each worker replays an expired lease 10 times, then its declared Grind settlement replays at most `authorized_replay_limit` more times and fails the job |
////
//// ## Only a transaction runs a verb
////
//// The port's transaction value is `Tx`, the connection of a transaction
//// this package opened. Only the transaction helpers (`transaction`,
//// `transaction_with`, `refusing`, `decide`) and the workers make one, so
//// a verb's lock, the gated tool's writes and the entry that records the
//// release always commit together. The helpers take a `Pool`, which is
//// made from the pool's name and is never a transaction's connection, so
//// no helper can be handed a transaction and none commits one early. A
//// helper called inside another's body with the pool runs a separate
//// transaction on another connection, which commits by itself. Inside a
//// body,
//// `connection(tx)` is the transaction's connection for the
//// application's own statements. Reads outside a verb
//// (`decisions_postgres/queue`, `sweep`) take the `Pool`.
////
//// The port reports an integrity violation (SQLSTATE class 23) as
//// `store.Conflict`; a deadlock, a serialization failure, a lock wait
//// that timed out, a cancelled statement, a statement in an aborted
//// transaction and a pool with no connection to give (none of which
//// wrote anything) as `store.Contended`; every other failure as
//// `store.Unavailable`.
////
//// Every transaction that uses the port must run at `READ COMMITTED`, the
//// PostgreSQL default and what Grind's `submit_in` requires. The port
//// relies on it: each statement takes a new snapshot, so a read made after
//// a lock is granted sees what the lock's previous holder committed. That
//// is how `decisions.happened`, after taking the subject's lock, sees a key
//// an earlier admission `expect`ed. Under REPEATABLE READ or SERIALIZABLE
//// the snapshot is the transaction's first, and the second of two
//// admissions about one subject would miss the first. So `load`
//// (`decisions_load`, which every verb reaches first) refuses a transaction
//// at another level with `store.Conflict` naming the level, in the same
//// statement, without a round trip of its own.
////
//// Admitting a trigger: call `decisions.happened` first and
//// `decisions.expect` after, in one transaction, for the reasons
//// `happened` gives. Here the subject's lock is an advisory lock and
//// stores nothing; in the other order PostgreSQL detects the deadlock and
//// one transaction ends `Contended`.
////
//// The tables are created in the schema of the migrating transaction's
//// `search_path` and are named without a schema, so every connection that
//// uses the port must resolve them through its `search_path`.

import decisions.{type Card, type Desk, type Key, type Ordinary, type Refusal}
import decisions/ending
import decisions/key
import decisions/model
import decisions/occurrence.{type Occurrence}
import decisions/store.{
  type Head, type Inspection, type LockTimeout, type Port, type StoreError,
  type Stored, Head, Inspection, Notice, Port, Stored, Wake,
}
import decisions/vocabulary.{
  type Ref, type Stop, type Subject, type Verdict, Subject,
}
import decisions/wire
import decisions_postgres/internal/columns
import decisions_postgres/internal/migrations
import decisions_postgres/internal/sql
import decisions_postgres/telemetry
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import grind
import grind/abandoned.{type Abandoned}
import grind/admin
import grind/ended.{type Ended}
import grind/job
import grind/worker
import json/blueprint/value
import pog
import sinal

// -- The store ------------------------------------------------------------------

/// What the port needs beyond the caller's transaction: the Grind runtime
/// that admits wake-up and settlement jobs, the queue they run in, and the
/// points whose settlements have a follower. Build it with `new` before the
/// runtime starts; `grind.named` gives a handle that is valid before then.
pub opaque type Store {
  Store(
    jobs: grind.Grind,
    queue: String,
    followed: List(String),
    name: String,
    offset: Duration,
    settlement_attempts: Int,
    wake_attempts: Int,
    snooze_limit: Int,
    lock_timeout: Option(LockTimeout),
  )
}

/// The Grind queue the jobs run in unless `with_queue` names another.
pub const default_queue = "decisions"

/// The counted attempts a job gets unless its store or its triggers set
/// another number.
@internal
pub const default_attempts = 20

/// The snoozes a job gets unless its store or its triggers set another
/// limit.
@internal
pub const default_snooze_limit = 1000

/// A store that admits its jobs through `jobs`, in the queue `"decisions"`,
/// and whose settlements have no follower yet.
pub fn new(jobs: grind.Grind) -> Store {
  Store(
    jobs:,
    queue: default_queue,
    followed: [],
    name: default_name,
    offset: duration.milliseconds(0),
    settlement_attempts: default_attempts,
    wake_attempts: default_attempts,
    snooze_limit: default_snooze_limit,
    lock_timeout: Some(store.default_lock_timeout),
  )
}

/// How long `load` waits for an occurrence's lock before the database
/// gives up, which the port reports as `store.Contended` (nothing written,
/// safe to run again); `store.default_lock_timeout` (4 seconds) unless
/// set, `None` to leave the connection's own setting alone. A
/// `store.LockTimeout` is at least one millisecond, so the store never
/// sends PostgreSQL's `0`, which means "wait for ever".
///
/// Why that default: see `store.default_lock_timeout`. A lost connection
/// reaches the caller as `Unavailable`, its outcome unknown.
///
/// `load` sets it with `SET LOCAL` semantics (`set_config(.., true)`), so
/// it applies to the rest of the caller's transaction too, and it
/// **overrides** a `lock_timeout` the caller set earlier in that
/// transaction. With `None`, the caller's setting, or the role's, is
/// respected.
pub fn with_lock_timeout(store: Store, timeout: Option(LockTimeout)) -> Store {
  Store(..store, lock_timeout: timeout)
}

/// How many times a wake-up or a notice may be delivered again without an
/// outcome (a store that stays contended or unavailable, a wake-up that
/// keeps arriving early) before it is set aside and reported with
/// `telemetry.set_aside`; 1 000 unless set, at least 1. Each is a Grind
/// snooze, which uses no attempt. Set on the store whose port admits the
/// jobs.
pub fn with_snooze_limit(store: Store, limit: Int) -> Store {
  Store(..store, snooze_limit: int.max(1, limit))
}

/// How many counted attempts a wake-up gets before it is set aside; 20
/// unless set, at least 1. An attempt is counted when `decisions.handling`
/// says `Backoff`: a conflict, a policy that cannot be read, a consulted
/// point that cannot be asked, a tool that answered `Unsure`. Grind records
/// a job's attempt limit when the job is admitted, so this is set on the
/// store whose port admits the jobs.
pub fn with_wake_attempts(store: Store, attempts: Int) -> Store {
  Store(..store, wake_attempts: int.max(1, attempts))
}

/// How many attempts a settlement delivery whose follower keeps failing
/// with `decisions.ApplicationFailed` gets before its notice is set aside;
/// 20 unless set, at least 1. Grind records a job's attempt limit when the
/// job is admitted, so this is set on the store whose port admits the jobs,
/// not on the registered worker.
pub fn with_settlement_attempts(store: Store, attempts: Int) -> Store {
  Store(..store, settlement_attempts: int.max(1, attempts))
}

/// The name a store's telemetry carries unless `with_name` gives another.
pub const default_name = "decisions"

/// Name the store, so its telemetry events can be told from another
/// store's on the same node: every event's metadata carries it as `source`.
pub fn with_name(store: Store, name: String) -> Store {
  Store(..store, name:)
}

/// The store's name, as its telemetry carries it.
pub fn name(store: Store) -> String {
  store.name
}

/// **For tests.** The store's clock reads the database's clock plus
/// `offset`, so a test can stand an hour later without waiting: build a
/// second store with a larger offset and a desk over its port. The wake-up
/// jobs it admits are scheduled on the database's clock, at the time the
/// store's clock reaches theirs, and the worker built from this store
/// measures an early wake-up on this clock. An application in production
/// leaves it at zero.
pub fn with_clock_offset(store: Store, offset: Duration) -> Store {
  Store(..store, offset:)
}

/// Run the wake-up and settlement jobs in `queue`. The workers built from
/// this store run in the same queue.
pub fn with_queue(store: Store, queue: String) -> Store {
  Store(..store, queue:)
}

/// Settlements of `point` have a follower: the settling transaction admits
/// a job that delivers the notice to it (`settlement_worker`). Without
/// this, a settlement is recorded in `decisions_settled` and nothing is
/// delivered.
pub fn following(store: Store, point: String) -> Store {
  Store(..store, followed: [point, ..store.followed])
}

// -- The pool and the transaction ----------------------------------------------

/// A connection pool of the application's, made with `pool`. Every
/// transaction of this package starts on one.
pub type Pool =
  sql.Pool

/// The pool registered under `name`: the `pool_name` of the `pog.Config`
/// the application, or its Grind runtime, started the pool with.
pub fn pool(name: process.Name(pog.Message)) -> Pool {
  sql.pool(name)
}

/// The connection of a transaction this package opened, or Grind's
/// settlement transaction (`with_settlement`): the transaction value of
/// the port. Only the transaction helpers, the workers and
/// `with_settlement` make one.
pub opaque type Tx {
  Tx(connection: pog.Connection)
}

/// The transaction's connection, for the application's own statements in
/// the same transaction, and for `grind.submit_in`.
pub fn connection(tx: Tx) -> pog.Connection {
  tx.connection
}

/// Run `body` in a transaction of its own on the pool.
///
/// A statement that fails aborts the transaction, and PostgreSQL then answers
/// `COMMIT` with a rollback, which `pog` does not report. So when `body`
/// returns `Ok`, one more statement runs before the commit: it fails in an
/// aborted transaction, and that is the answer.
fn in_transaction(
  pool: Pool,
  body: fn(Tx) -> Result(a, error),
) -> Result(a, pog.TransactionError(error)) {
  let ended =
    pog.transaction(sql.pool_connection(pool), fn(connection) {
      use value <- result.try(
        body(Tx(connection)) |> result.map_error(pog.TransactionRolledBack),
      )
      pog.query("SELECT 1")
      |> pog.execute(connection)
      |> result.replace(value)
      |> result.map_error(pog.TransactionQueryError)
    })
  case ended {
    Ok(value) -> Ok(value)
    Error(pog.TransactionRolledBack(error)) -> Error(error)
    Error(pog.TransactionQueryError(error)) ->
      Error(pog.TransactionQueryError(error))
  }
}

// -- The port --------------------------------------------------------------------

/// The storage port. Every function runs in the caller's transaction, so
/// a verb, the application's own writes and the gated tool's commit or
/// roll back together.
///
/// - `load` is one statement (`decisions_load`): it locks the head row,
///   or, when there is none, an advisory lock on the id and then the row
///   again, and reads the entries after the lock is held. An id with no
///   row, such as `decisions.subject_lock`, is locked and nothing is
///   stored for it. It refuses a transaction that is not READ COMMITTED
///   with `store.Conflict`. It first sets the
///   transaction's `lock_timeout` (`with_lock_timeout`, 4 s by default), so
///   a long lock wait ends as `store.Contended`.
/// - `append` is one statement (`decisions_append`): the head, the entries,
///   the queue rows and a `NOTIFY` on channel `decisions_changed`. The
///   database refuses a repeated sequence number, a gap and a second
///   release, which the port reports as `store.Conflict`. A point name
///   longer than `decisions/key.max_bytes` (255), the longest key, is
///   refused at once with a `store.Conflict` that says so,
///   so that the `NOTIFY` payload, which PostgreSQL limits to 8 000 bytes,
///   stays bounded; so is a first entry that holds no trigger, since every
///   record begins with its expectation. With no entries, the head is
///   replaced. It also writes the head's ending, failed attempts and
///   last failure.
/// - `schedule` keeps the pending wake-ups whose time is still wanted,
///   removes the others, and admits a Grind job for each new one.
/// - `settled` admits the notice, and a Grind job for it when the point
///   has a follower (`following`).
/// - `atomically` is a savepoint.
/// - `now` is the database's clock to the millisecond, or the error of
///   the query that read it.
/// - `new_id` is a UUID version 7 made on this node.
pub fn port(store: Store) -> Port(Tx) {
  Port(
    load: fn(tx: Tx, id) { load(store, tx.connection, key.to_string(id)) },
    append: fn(tx: Tx, id, head, entries) {
      append(tx.connection, key.to_string(id), head, entries)
    },
    waiting: fn(tx: Tx, point, subject) {
      waiting(tx.connection, point, subject)
    },
    schedule: fn(tx: Tx, point, occurrence, times) {
      schedule(store, tx.connection, point, key.to_string(occurrence), times)
    },
    settled: fn(tx: Tx, point, occurrence) {
      settled(store, tx.connection, point, key.to_string(occurrence))
    },
    atomically: fn(tx: Tx, body) {
      atomically(tx.connection, fn(connection) { body(Tx(connection)) })
    },
    now: fn(tx: Tx) { clock(store, tx.connection) },
    new_id: fn(_) { sql.new_id() },
  )
}

/// The store's clock: the database's, plus the store's test offset.
fn clock(store: Store, tx: pog.Connection) -> Result(Timestamp, StoreError) {
  sql.now(tx) |> result.map(timestamp.add(_, store.offset))
}

fn load(
  store: Store,
  tx: pog.Connection,
  id: String,
) -> Result(List(Stored), StoreError) {
  loading(store, "SELECT seq, at_ms, kind, event FROM", id)
  |> pog.returning({
    use seq <- decode.field(0, decode.int)
    use at <- decode.field(1, sql.time())
    use kind <- decode.field(2, decode.string)
    use event <- decode.field(3, decode.string)
    decode.success(Stored(seq:, at:, kind:, event:))
  })
  |> sql.run(tx)
}

/// Take the occurrence's lock as `load` does, without its entries. Verbs
/// and deliveries remove a wake-up's row only under this lock, and take it
/// before the row, so a delivery must take it before it reads the row.
fn lock_occurrence(
  store: Store,
  tx: pog.Connection,
  id: String,
) -> Result(Nil, StoreError) {
  loading(store, "SELECT count(*) FROM", id)
  |> sql.run(tx)
  |> result.replace(Nil)
}

fn loading(store: Store, select: String, id: String) -> pog.Query(Nil) {
  pog.query(select <> " decisions_load($1, $2)")
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.nullable(
    fn(timeout) {
      pog.text(int.to_string(store.lock_timeout_milliseconds(timeout)) <> "ms")
    },
    store.lock_timeout,
  ))
}

fn append(
  tx: pog.Connection,
  id: String,
  head: Head,
  entries: List(Stored),
) -> Result(Nil, StoreError) {
  let too_long = fn(what, value) {
    store.Conflict(
      what
      <> " is "
      <> int.to_string(bit_array.byte_size(bit_array.from_string(value)))
      <> " bytes; the store keeps at most "
      <> int.to_string(key.max_bytes),
    )
  }
  // The id is a key, so never longer than a key may be.
  case
    bit_array.byte_size(bit_array.from_string(head.point)) > key.max_bytes,
    first_trigger(entries)
  {
    True, _ -> Error(too_long("the point name", head.point))
    False, Error(Nil) ->
      Error(store.Conflict("the record's first entry holds no trigger"))
    False, Ok(trigger) ->
      // With no entries the head is still replaced, as the port says.
      pog.query(
        "SELECT decisions_append($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)",
      )
      |> pog.parameter(pog.text(id))
      |> pog.parameter(pog.text(head.point))
      |> pog.parameter(pog.text(head.subject.kind))
      |> pog.parameter(pog.text(head.subject.id))
      |> pog.parameter(pog.text(store.status_name(head.status)))
      |> pog.parameter(pog.array(pog.text, head.awaiting))
      |> pog.parameter(pog.array(pog.text, head.approved))
      |> pog.parameter(pog.array(pog.text, head.may_not_decide))
      |> pog.parameter(pog.nullable(sql.at, head.due))
      |> pog.parameter(sql.at(head.arrived))
      |> pog.parameter(pog.bool(head.review_pending))
      |> pog.parameter(pog.array(pog.int, list.map(entries, fn(e) { e.seq })))
      |> pog.parameter(pog.array(sql.at, list.map(entries, fn(e) { e.at })))
      |> pog.parameter(pog.array(pog.text, list.map(entries, fn(e) { e.kind })))
      |> pog.parameter(pog.array(pog.text, list.map(entries, fn(e) { e.event })))
      |> pog.parameter(pog.nullable(
        fn(ended) { pog.text(json.to_string(ending.to_json(ended))) },
        store.ending_of(head.status),
      ))
      |> pog.parameter(pog.int(store.failed_attempts(head.failures)))
      |> pog.parameter(pog.nullable(
        fn(failures: store.Failures) {
          pog.text(
            json.to_string(model.cause_to_json(store.last_failure(failures))),
          )
        },
        head.failures,
      ))
      |> pog.parameter(pog.nullable(pog.text, trigger))
      |> sql.run(tx)
      |> result.replace(Nil)
  }
}

/// The trigger of a record's first entry, as JSON text, when `entries`
/// begin the record: the append keeps it on the head, for
/// `queue.expectations`. It is read in Gleam, not by PostgreSQL's `json`
/// operators, which refuse an escaped U+0000 anywhere in the event; as
/// JSON text it keeps whatever the trigger holds. The event is parsed as
/// an exact value and only its `trigger` member is decoded, so an output
/// `gleam/json` refuses (a number past a float's range, `1e400`) does not
/// hide it. `Ok(None)` when the entries do not begin the record;
/// `Error(Nil)` when they do and the first holds no trigger.
fn first_trigger(entries: List(Stored)) -> Result(Option(String), Nil) {
  case entries {
    [Stored(seq: 1, event:, ..), ..] ->
      value.parse(event, value.unlimited())
      |> result.replace_error(Nil)
      |> result.try(fn(raw) {
        case raw {
          value.Object(members) -> list.key_find(members, "trigger")
          _ -> Error(Nil)
        }
      })
      |> result.try(fn(trigger) {
        json.parse(value.to_string(trigger), wire.trigger_decoder())
        |> result.replace_error(Nil)
      })
      |> result.map(fn(trigger) { Some(json.to_string(wire.trigger(trigger))) })
    _ -> Ok(None)
  }
}

/// The columns `head_decoder` reads, in its order.
const head_columns =
  "point, subject_kind, subject_id, status, awaiting,
                decisions_ms(due), decisions_ms(arrived), approved,
                may_not_decide, review_pending, ended, attempts,
                last_failure"

fn waiting(
  tx: pog.Connection,
  point: String,
  subject: Subject,
) -> Result(List(String), StoreError) {
  // The statuses `store.is_waiting` accepts, named here so the partial
  // index `decisions_occurrences_waiting` serves the query
  // (`migrations_test` checks the two agree). In id order (the column's
  // collation is "C", byte order), so every transaction that locks several
  // occurrences locks them in one order. Set-aside records are left out.
  pog.query(
    "SELECT id FROM decisions_occurrences
     WHERE point = $1 AND subject_kind = $2 AND subject_id = $3
       AND status IN ('pending', 'recommended', 'awaiting', 'held')
       AND set_aside_at IS NULL
     ORDER BY id",
  )
  |> pog.parameter(pog.text(point))
  |> pog.parameter(pog.text(subject.kind))
  |> pog.parameter(pog.text(subject.id))
  |> pog.returning(decode.at([0], decode.string))
  |> sql.run(tx)
}

fn schedule(
  store: Store,
  tx: pog.Connection,
  point: String,
  occurrence: String,
  times: List(Timestamp),
) -> Result(Nil, StoreError) {
  // Pending wake-ups whose time is still wanted stay with their job; the
  // others are removed, so their jobs find nothing and do nothing.
  use added <- result.try(
    pog.query(
      "WITH gone AS (
         DELETE FROM decisions_wakes
         WHERE point = $1 AND occurrence_id = $2 AND set_aside_at IS NULL
           AND NOT (decisions_ms(at) = ANY ($3::bigint[]))
       )
       INSERT INTO decisions_wakes (point, occurrence_id, at)
       SELECT DISTINCT $1, $2, decisions_at(t) FROM unnest($3::bigint[]) AS t
       ON CONFLICT (point, occurrence_id, at) WHERE set_aside_at IS NULL
       DO NOTHING
       RETURNING id, decisions_ms(at)",
    )
    |> pog.parameter(pog.text(point))
    |> pog.parameter(pog.text(occurrence))
    |> pog.parameter(pog.array(sql.at, times))
    |> pog.returning({
      use id <- decode.field(0, decode.int)
      use at <- decode.field(1, sql.time())
      decode.success(#(id, at))
    })
    |> sql.run(tx),
  )
  list.try_each(added, fn(row) {
    let #(id, at) = row
    admit_wake(
      store,
      tx,
      WakeRow(wake: id, point:, occurrence:, at_ms: wire.milliseconds(at)),
      "decisions.wake:" <> int.to_string(id),
    )
  })
}

fn settled(
  store: Store,
  tx: pog.Connection,
  point: String,
  occurrence: String,
) -> Result(Nil, StoreError) {
  use ids <- result.try(
    pog.query(
      "INSERT INTO decisions_settled (point, occurrence_id) VALUES ($1, $2)
       RETURNING id",
    )
    |> pog.parameter(pog.text(point))
    |> pog.parameter(pog.text(occurrence))
    |> pog.returning(decode.at([0], decode.int))
    |> sql.run(tx),
  )
  case list.contains(store.followed, point), ids {
    True, [id] ->
      admit_notice(
        store,
        tx,
        NoticeRow(notice: id, point:, occurrence:),
        "decisions.settlement:" <> int.to_string(id),
      )
    _, _ -> Ok(Nil)
  }
}

/// Admit a wake-up's job in `tx` and keep its Grind id on the row, so
/// `sweep` can tell a row whose job ended from one whose job waits.
fn admit_wake(
  store: Store,
  tx: pog.Connection,
  input: WakeRow,
  submission: String,
) -> Result(Nil, StoreError) {
  let WakeRow(wake:, point:, occurrence:, at_ms:) = input
  WakeJob(wake:, point:, occurrence:, at_ms:)
  |> job.new(wake_definition(store, never_runs), _)
  |> job.with_id(submission)
  |> job.with_queue(store.queue)
  // Grind waits on the database's clock; the store's may be offset.
  |> job.at(timestamp.add(
    wire.from_milliseconds(input.at_ms),
    duration.milliseconds(0 - duration.to_milliseconds(store.offset)),
  ))
  |> admit(store, tx, _)
  |> result.try(record_job(tx, "decisions_wakes", input.wake, _))
}

fn admit_notice(
  store: Store,
  tx: pog.Connection,
  input: NoticeRow,
  submission: String,
) -> Result(Nil, StoreError) {
  let NoticeRow(notice:, point:, occurrence:) = input
  NoticeJob(notice:, point:, occurrence:)
  |> job.new(settlement_definition(store, never_runs), _)
  |> job.with_id(submission)
  |> job.with_queue(store.queue)
  |> admit(store, tx, _)
  |> result.try(record_job(tx, "decisions_settled", input.notice, _))
}

fn record_job(
  tx: pog.Connection,
  table: String,
  id: Int,
  job_id: Int,
) -> Result(Nil, StoreError) {
  pog.query("UPDATE " <> table <> " SET job_id = $2 WHERE id = $1")
  |> pog.parameter(pog.int(id))
  |> pog.parameter(pog.int(job_id))
  |> sql.run(tx)
  |> result.replace(Nil)
}

fn admit(
  store: Store,
  tx: pog.Connection,
  submitted: job.Job(input, output, error),
) -> Result(Int, StoreError) {
  grind.submit_in(store.jobs, tx, submitted)
  |> result.map(fn(admission) { job.id(grind.handle(admission)) })
  |> result.map_error(fn(error) {
    store.Unavailable(
      "the job was not admitted: " <> grind.describe_submit_error(error),
    )
  })
}

fn atomically(
  tx: pog.Connection,
  body: fn(pog.Connection) -> Result(List(Ref), Stop),
) -> Result(Result(List(Ref), Stop), StoreError) {
  // A name of its own, so a savepoint nested inside another (a tool that
  // drives another point's verb) never rolls back to the wrong one.
  let name = "decisions_tool_" <> int.to_string(sql.unique())
  let statement = fn(text) {
    pog.query(text) |> sql.run(tx) |> result.replace(Nil)
  }
  use Nil <- result.try(statement("SAVEPOINT " <> name))
  // A body that raises is rolled back to the savepoint before the raise
  // goes on, so a caller that catches it keeps a usable transaction
  // without the body's writes.
  let ran =
    sql.on_raise(fn() { body(tx) }, fn() {
      statement("ROLLBACK TO SAVEPOINT " <> name)
    })
  case ran {
    Ok(relied) ->
      statement("RELEASE SAVEPOINT " <> name) |> result.replace(Ok(relied))
    Error(reason) ->
      statement("ROLLBACK TO SAVEPOINT " <> name)
      |> result.replace(Error(reason))
  }
}

// -- Reading a head --------------------------------------------------------------------

/// The committed head of a record, `None` when there is none: where it
/// stands, the sets whose queues it waits in, who may not decide it. One
/// statement on the pool that takes no lock, so a transaction holding the
/// occurrence does not delay it, and what it returns may be out of date a
/// moment later. A verb reads the record again under its lock, and no verb
/// takes a head, so a decision is never made on what this returned.
pub fn head(db: Pool, occurrence id: Key) -> Result(Option(Head), StoreError) {
  head_in(sql.pool_connection(db), key.to_string(id))
}

fn head_in(
  connection: pog.Connection,
  id: String,
) -> Result(Option(Head), StoreError) {
  pog.query(
    "SELECT " <> head_columns <> " FROM decisions_occurrences WHERE id = $1",
  )
  |> pog.parameter(pog.text(id))
  |> pog.returning(head_decoder())
  |> sql.run(connection)
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

// -- Inspection ------------------------------------------------------------------------

/// What `decisions/conformance` and `decisions/testing` read, in a
/// transaction: every record of a point, a head, the pending wake-ups and
/// the settlement notices. The desk never reads through it.
pub fn inspection() -> Inspection(Tx) {
  Inspection(
    occurrences: fn(tx: Tx, point) {
      pog.query("SELECT id FROM decisions_occurrences WHERE point = $1")
      |> pog.parameter(pog.text(point))
      |> pog.returning(decode.at([0], decode.string))
      |> sql.run(tx.connection)
    },
    head: fn(tx: Tx, id) { head_in(tx.connection, key.to_string(id)) },
    wakes: fn(tx: Tx) {
      pog.query(
        "SELECT point, occurrence_id, decisions_ms(at) FROM decisions_wakes
         WHERE set_aside_at IS NULL ORDER BY id",
      )
      |> pog.returning({
        use point <- decode.field(0, decode.string)
        use occurrence <- decode.field(1, decode.string)
        use at <- decode.field(2, sql.time())
        decode.success(Wake(point:, occurrence:, at:))
      })
      |> sql.run(tx.connection)
    },
    notices: fn(tx: Tx) {
      pog.query(
        "SELECT point, occurrence_id FROM decisions_settled ORDER BY id",
      )
      |> pog.returning({
        use point <- decode.field(0, decode.string)
        use occurrence <- decode.field(1, decode.string)
        decode.success(Notice(point:, occurrence:))
      })
      |> sql.run(tx.connection)
    },
  )
}

/// A head from the `head_columns`.
fn head_decoder() -> decode.Decoder(Head) {
  use point <- decode.field(0, decode.string)
  use kind <- decode.field(1, decode.string)
  use id <- decode.field(2, decode.string)
  use awaiting <- decode.field(4, decode.list(decode.string))
  use due <- decode.field(5, decode.optional(sql.time()))
  use arrived <- decode.field(6, sql.time())
  use approved <- decode.field(7, decode.list(decode.string))
  use may_not_decide <- decode.field(8, decode.list(decode.string))
  use review_pending <- decode.field(9, decode.bool)
  use status <- decode.then(columns.status(name: 3, ended: 10))
  use failures <- decode.then(columns.failures(attempts: 11, last: 12))
  decode.success(Head(
    point:,
    subject: Subject(kind:, id:),
    status:,
    awaiting:,
    due:,
    arrived:,
    approved:,
    may_not_decide:,
    review_pending:,
    failures:,
  ))
}

// -- Migrations ------------------------------------------------------------------------

/// Why `migrate` failed.
pub type MigrateError {
  /// The database was unreachable or refused a statement (`reason`). The
  /// migration runs in one transaction, so it applied nothing, unless the
  /// failure was the reply to its commit; running `migrate` again is safe.
  MigrationFailed(reason: String)
}

/// The error as one line, for a log.
pub fn describe_migrate_error(error: MigrateError) -> String {
  case error {
    MigrationFailed(reason:) ->
      "decisions_postgres migration failed: " <> reason
  }
}

/// Bring the tables up to date: apply, in one transaction, each numbered
/// migration not applied yet, and record each in
/// `decisions_postgres_migrations`. Safe to run again and from several nodes
/// at once: an advisory lock serialises them, and a later one finds
/// nothing to do. A database migrated further by a newer version of this
/// package is left as it is.
///
/// It creates tables, indexes, functions and a trigger, so the role that
/// runs it must own DDL. Run it at deploy time, or at start-up only where
/// the application's role may own DDL. The same migrations are in
/// `priv/migrations/` for an application that applies migrations with its
/// own tool; choose one migration owner per database.
pub fn migrate(db: Pool) -> Result(Nil, MigrateError) {
  pog.transaction(sql.pool_connection(db), fn(tx) {
    let run = fn(text) {
      pog.query(text)
      |> pog.timeout(60_000)
      |> pog.execute(tx)
      |> result.replace(Nil)
    }
    use Nil <- result.try(run("SET TRANSACTION ISOLATION LEVEL READ COMMITTED"))
    use Nil <- result.try(run(migrations.lock))
    use marked <- result.try(
      pog.query(
        "SELECT to_regclass('decisions_postgres_migrations') IS NOT NULL",
      )
      |> pog.returning(decode.at([0], decode.bool))
      |> pog.execute(tx)
      |> result.map(fn(returned) { returned.rows == [True] }),
    )
    use applied <- result.try(case marked {
      False -> Ok(0)
      True ->
        pog.query(
          "SELECT coalesce(max(version), 0) FROM decisions_postgres_migrations",
        )
        |> pog.returning(decode.at([0], decode.int))
        |> pog.execute(tx)
        |> result.map(fn(returned) {
          list.first(returned.rows) |> result.unwrap(0)
        })
    })
    migrations.all()
    |> list.filter(fn(migration) { migration.version > applied })
    |> list.try_each(fn(migration) { list.try_each(migration.up, run) })
  })
  |> result.map_error(fn(error) {
    MigrationFailed(case error {
      pog.TransactionQueryError(error) | pog.TransactionRolledBack(error) ->
        sql.describe(error)
    })
  })
}

// -- The transaction helper ----------------------------------------------------------

/// Why a verb run through `transaction` or `decide` did not do what was
/// asked. In every case its transaction rolled back.
pub type Failure {
  /// The verb refused: the occurrence is not waiting, the validator may
  /// not decide it, the gated tool refused, and so on. Retrying the same
  /// call gives the same answer until something else changes.
  Refused(refusal: Refusal)
  /// The verb refused, and the second transaction that keeps the refusal
  /// on the record (`decisions.record_refusal`) failed with `detail`. The
  /// record may not show the attempt; when the failure was the reply to
  /// that transaction's commit, it may. `record_refusal` is safe to repeat
  /// with the same `Rollback`: it appends once.
  RefusedUnrecorded(refusal: Refusal, detail: String)
  /// The database refused a write that breaks the record's rules. Running
  /// the whole call again is safe: it reads the record again. A conflict
  /// that repeats points at a writer that does not take the lock.
  Conflict(detail: String)
  /// Contention, or another failure after which nothing was written: a
  /// deadlock, a serialization failure, a lock wait that timed out, a
  /// statement the server cancelled, a statement in an aborted
  /// transaction, or no connection to be had. Running the call again is
  /// safe.
  Contended(detail: String)
  /// The database could not do it and the outcome may be unknown: a lost
  /// connection, a query timeout, or a failure in the reply to the commit,
  /// after which the commit may have happened. The verbs are safe to send
  /// again on what they find (`recommend_once` finds what it made, the
  /// same verdict on the same card stands); read the record first for
  /// anything else.
  Unavailable(detail: String)
}

/// The failure as one line, for a person or a log.
pub fn describe(failure: Failure) -> String {
  case failure {
    Refused(refusal:) -> decisions.describe(refusal)
    RefusedUnrecorded(refusal:, detail:) ->
      decisions.describe(refusal) <> " (not recorded: " <> detail <> ")"
    Conflict(detail:) -> "conflict: " <> detail
    Contended(detail:) -> "contention, nothing written: " <> detail
    Unavailable(detail:) -> "store unavailable: " <> detail
  }
}

/// Run `body` in a transaction of its own on the pool: commit on `Ok`,
/// roll back on `Error` or a crash. `body` is usually one verb, such as
/// `decisions.recommend_once(desk, _, key:, expectation:, proposal:)`, with any writes of the
/// application's own that must commit with it (run them on
/// `connection(tx)`).
///
/// A failed statement aborts the whole transaction, also when `body` ignores
/// its error and returns `Ok`: the answer is then `Contended`, and nothing
/// was written. Run a statement that may fail in a savepoint of its own, and
/// go back to it. `body` must not send `COMMIT` or `ROLLBACK` for the whole
/// transaction, which this cannot notice. `transaction_with`, `refusing`,
/// `decide` and `decide_with` do the same.
pub fn transaction(
  db: Pool,
  body: fn(Tx) -> Result(a, Refusal),
) -> Result(a, Failure) {
  refusing(db, body) |> result.map_error(failure_of)
}

/// A store failure by its kind, whichever statement met it; any other
/// refusal as it is.
fn failure_of(refusal: Refusal) -> Failure {
  case refusal {
    decisions.StoreFailed(store.Conflict(detail:)) -> Conflict(detail:)
    decisions.StoreFailed(store.Contended(detail:)) -> Contended(detail:)
    decisions.StoreFailed(store.Unavailable(detail:)) -> Unavailable(detail:)
    _ -> Refused(refusal:)
  }
}

/// Why a body run by `transaction_with` ended without committing: a verb
/// of the desk refused, or the application's own work failed with its own
/// error. (Not to be confused with `vocabulary.Stop`, what a guard or a
/// gated tool answers.)
pub type BodyFailure(error) {
  /// A verb refused, or the store failed under it.
  Desk(refusal: Refusal)
  /// The application's own error, kept as its type.
  Own(error: error)
}

/// A verb's result as a step of a `transaction_with` body:
///
/// ```gleam
/// decisions_postgres.transaction_with(db, fn(tx) {
///   let key = decisions.new_key(desk, tx)
///   use standing <- result.try(
///     decisions.recommend_once(desk, tx, key:, expectation:, proposal:)
///     |> decisions_postgres.desk,
///   )
///   let own = decisions_postgres.connection(tx)
///   use Nil <- result.try(
///     save_request(own, decisions.key_to_string(key)) |> result.map_error(Own),
///   )
///   Ok(standing)
/// })
/// ```
pub fn desk(result: Result(a, Refusal)) -> Result(a, BodyFailure(error)) {
  result.map_error(result, Desk)
}

/// Why `transaction_with` did not commit.
pub type Failed(error) {
  /// The library's failure, as `transaction` reports it: a refusal, a
  /// conflict, contention, or an unavailable store.
  LibraryFailed(failure: Failure)
  /// The application's own error. The transaction rolled back.
  OwnFailed(error: error)
}

/// `transaction` for a body that also does the application's own work,
/// such as writing its own rows, and can fail with the application's own
/// error. Both kinds of failure stay typed: a verb's refusal (lift it with
/// `desk`) becomes `LibraryFailed`, classified exactly as `transaction`
/// classifies it; the application's error (`Own`) becomes
/// `OwnFailed`. The transaction commits on `Ok` and rolls back
/// otherwise.
pub fn transaction_with(
  db: Pool,
  body: fn(Tx) -> Result(a, BodyFailure(error)),
) -> Result(a, Failed(error)) {
  case in_transaction(db, body) {
    Ok(value) -> Ok(value)
    Error(pog.TransactionRolledBack(Own(error:))) -> Error(OwnFailed(error:))
    Error(pog.TransactionRolledBack(Desk(refusal:))) ->
      Error(LibraryFailed(failure_of(refusal)))
    Error(pog.TransactionQueryError(error)) ->
      Error(
        LibraryFailed(failure_of(decisions.StoreFailed(sql.store_error(error)))),
      )
  }
}

/// `transaction` in the shape of a verb: its failure is a `Refusal`, as
/// `decisions.work` wants for its `in:`. A refusal the body returns is returned as it is (its
/// transaction rolled back); a failure of the transaction itself becomes
/// `StoreFailed` with its classification kept: contention stays
/// `Contended`, a lost connection or an unknown commit stays `Unavailable`.
///
/// ```gleam
/// decisions.work(desk, in: decisions_postgres.refusing(db, _), key:, try:)
/// ```
pub fn refusing(
  db: Pool,
  body: fn(Tx) -> Result(a, Refusal),
) -> Result(a, Refusal) {
  case in_transaction(db, body) {
    Ok(value) -> Ok(value)
    Error(pog.TransactionRolledBack(refusal)) -> Error(refusal)
    Error(pog.TransactionQueryError(error)) ->
      Error(decisions.StoreFailed(sql.store_error(error)))
  }
}

/// Give a verdict in a transaction of its own: `card` opens or resumes the
/// card in that transaction, then `decisions.decide` runs. When the gated
/// tool or its guard refuses, the transaction rolls back, and a second
/// transaction keeps the refused verdict on the record with
/// `decisions.record_refusal` and the refusal's `Rollback`; the result is
/// then `Error(Refused(ToolRefused(..)))`.
///
/// Resume the card from a `Ticket` (`decisions.resume`) where the card was
/// opened in an earlier request: a card opened inside the transaction that
/// rolled back names a showing the record no longer holds.
///
/// It takes an ordinary point's desk, as `decisions.decide` does. For a
/// bundle point, give the bundle verb to `decide_with`.
pub fn decide(
  db: Pool,
  desk: Desk(o, Ordinary, Tx),
  card: fn(Tx) -> Result(Card(o), Refusal),
  verdict: Verdict(o),
) -> Result(Occurrence(o), Failure) {
  decide_with(db, desk, fn(tx) {
    use card <- result.try(card(tx))
    decisions.decide(desk, tx, card, verdict)
  })
}

/// `decide` for any verdict verb of the desk: `give` runs in a transaction
/// of its own, and a refusal by the gated tool or its guard, or a verdict the
/// policy denies (`PolicyDenies`), is kept on the record in a second one, as
/// `decide` keeps it. It is how a bundle's verdict is given:
///
/// ```gleam
/// decisions_postgres.decide_with(db, desk, fn(tx) {
///   use card <- result.try(decisions.resume(desk, tx, ticket, by: operator))
///   decisions.decide_bundle(desk, tx, card, final:, reasons:)
/// })
/// ```
pub fn decide_with(
  db: Pool,
  desk: Desk(o, k, Tx),
  give: fn(Tx) -> Result(Occurrence(o), Refusal),
) -> Result(Occurrence(o), Failure) {
  case refusing(db, give) {
    Ok(decided) -> Ok(decided)
    Error(decisions.ToolRefused(rollback:, ..) as refusal)
    | Error(decisions.PolicyDenies(rollback:, ..) as refusal) ->
      case transaction(db, decisions.record_refusal(desk, _, rollback)) {
        Ok(_) -> Error(Refused(refusal:))
        Error(failure) ->
          Error(RefusedUnrecorded(refusal:, detail: describe(failure)))
      }
    Error(refusal) -> Error(failure_of(refusal))
  }
}

// -- Setting aside --------------------------------------------------------------------

/// Set aside an occurrence whose entries no longer decode with its point's
/// codec, so it blocks nothing: it leaves every validator's queue
/// (`decisions_awaiting`), `waiting` no longer returns it, and its pending
/// wake-ups are set aside with it. Its entries stay as they are, and
/// `decisions_postgres/queue.set_aside` lists it. The wake-up worker does
/// this by itself when a delivery finds the record unreadable.
///
/// Returns the occurrence's point, or `None` when no such occurrence
/// exists or it was set aside already. It is one statement, which commits
/// by itself.
pub fn set_aside(
  db: Pool,
  occurrence id: Key,
  because reason: String,
) -> Result(Option(String), StoreError) {
  occurrence_aside(sql.pool_connection(db), key.to_string(id), reason)
}

/// `set_aside` in the caller's transaction.
@internal
pub fn occurrence_aside(
  connection: pog.Connection,
  id: String,
  reason: String,
) -> Result(Option(String), StoreError) {
  pog.query(
    "WITH head AS (
       UPDATE decisions_occurrences
       SET set_aside_at = clock_timestamp(), set_aside_reason = $2
       WHERE id = $1 AND set_aside_at IS NULL
       RETURNING point
     ), queues AS (
       DELETE FROM decisions_awaiting WHERE occurrence_id = $1
     ), wakes AS (
       UPDATE decisions_wakes
       SET set_aside_at = clock_timestamp(), set_aside_reason = $2
       WHERE occurrence_id = $1 AND set_aside_at IS NULL
     )
     SELECT point FROM head",
  )
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(reason))
  |> pog.returning(decode.at([0], decode.string))
  |> sql.run(connection)
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

// -- Wake-ups ---------------------------------------------------------------------------

/// A job of the wake-up worker.
pub type WakeJob {
  /// Deliver the wake-up: its row in `decisions_wakes`, its point, its
  /// occurrence and its time.
  WakeJob(wake: Int, point: String, occurrence: String, at_ms: Int)
  /// Emit `telemetry.set_aside` for the wake-up in this row, and with
  /// `record` for its occurrence too. The job that set them aside admits this
  /// one in the same transaction, so the event is sent only once that has
  /// committed. The row holds the rest.
  WakeSetAside(wake: Int, record: Bool)
}

/// A pending row of `decisions_wakes`, as its job names it and as the
/// sweep and `deliver_due` read it.
type WakeRow {
  WakeRow(wake: Int, point: String, occurrence: String, at_ms: Int)
}

/// One point's wake handler, as `decisions.waker(desk)` returns it.
///
/// It runs under the occurrence's lock. A waker of your own that locks a row
/// of yours before it calls the desk's can deadlock with a verb whose
/// transaction locks that row first. PostgreSQL then ends one of the two
/// (`40P01`, after about a second); when that is the delivery, the wake-up
/// stays pending and is delivered again.
pub type Waker =
  #(String, fn(Tx, Key) -> Result(Option(Timestamp), Refusal))

/// The Grind worker that delivers wake-ups. Register it with
/// `grind.with_worker` on every node that should deliver them, with the
/// waker of every point that has holds, validity or escalation steps:
/// `wake_worker(store, [decisions.waker(refunds), decisions.waker(replies)])`.
///
/// One delivery is one transaction on the runtime's pool:
///
/// 1. It takes the occurrence's lock, as every verb does. When the
///    wake-up's row is then no longer pending (it was cancelled, replaced,
///    delivered or set aside), nothing happens.
/// 2. Otherwise the point's waker runs. When it is done (`None`), the row
///    is removed in the same transaction. When it answers `Some(until)`,
///    the wake-up came early; the row stays and the job is delivered again
///    at `until` (a Grind snooze).
///
/// Delivery is at least once. A job delivered twice, or replayed after its
/// worker was killed between the commit and Grind's acknowledgement, finds
/// its row gone and does nothing, and `decisions.wake` itself does nothing
/// when nothing is due.
///
/// An attempt whose lease expires (its node died, or the delivery hung) is
/// replayed up to 10 times (`ReplayAfterLeaseExpiry`). When those replays
/// are used up, Grind holds the job uncertain and runs the worker's
/// declared settlement (`worker.with_settlement`; in Grind's sense: what
/// becomes of an abandoned job, not a decision's settlement or its
/// notice). It reads the wake-up's row and decides, and writes nothing:
///
/// - The row is no longer pending: the job ends succeeded ("nothing
///   pending"), as a delivery that finds it gone does.
/// - A cancellation of the job was requested (Grind declines a replay
///   then): the job ends failed and the row stays pending; `sweep` gives it
///   a new job, since the row, not the Grind job, is the authority.
/// - Otherwise the delivery is replayed, at most `authorized_replay_limit`
///   (3) times per job; delivery is idempotent, so a replay is safe.
/// - After that the settlement ends the job failed, and the row is set
///   aside with the reason as below.
///
/// Grind's schema must be at version 15 or later for this (see the
/// package README).
///
/// A refusal is acted on by `decisions.handling(DeskRefused(refusal))` alone,
/// the same rule as the settlement worker's; `decisions.disposition` says
/// which refusal is which:
///
/// - `Redeliver`: the job is snoozed for 2 seconds and delivered again. A
///   snooze uses no attempt.
/// - `Backoff`: the attempt is counted and retried with Grind's backoff (the
///   registered worker's retry policy); after the last attempt
///   (`with_wake_attempts`, 20 unless set) the wake-up's row is set aside.
/// - `SetAside`: the wake-up's row and the occurrence are set aside
///   (`set_aside`), so they block nothing.
/// - `Drop`: the row is removed and the job succeeds.
///
/// A waker that raises is treated as `Backoff`: counted, and set aside
/// after the last attempt. A wake-up delivered again without an outcome
/// (`Redeliver`, or arriving early) `with_snooze_limit` times (1 000 unless
/// set) is set aside the next time. With no waker for its point, the
/// wake-up's row is set aside.
///
/// However the job fails, its row is set aside in the transaction that ends
/// it (`worker.with_ending`), so neither happens without the other. When the
/// store refuses the write, Grind keeps the job's answer and tries the write
/// again, after one lease and then twice as long each time, up to an hour.
/// The waker does not run again for it. Meanwhile the job is `Executing`, and
/// `[grind, diagnostic, ending_failed]` reports each try.
///
/// The job ends discarded for `SetAside` or a missing waker, and failed after
/// its last attempt, at its snooze limit or by its settlement. A job of this
/// worker's own then emits `telemetry.set_aside`, once the transaction has
/// committed; if that job is replayed, the event may repeat.
///
/// A job that a person ends leaves its row pending: one cancelled in Grind,
/// waiting or running, or resolved through `grind/admin`. So does a job whose
/// input no longer decodes. `sweep` gives a job to any pending row left
/// without one.
///
/// An ending of your own (`worker.with_ending`) runs after this package's, in
/// the same transaction. A settlement of your own
/// (`worker.with_settlement`) replaces the package's: set none.
pub fn wake_worker(
  store: Store,
  wakers: List(Waker),
) -> worker.Worker(WakeJob, String, String) {
  wake_definition(store, fn(context, input) {
    deliver_wake(store, wakers, context, input)
  })
  |> worker.with_ending({
    // Grind copies a worker with every job it runs, so the ending keeps the
    // points served and not their wakers.
    let served = list.map(wakers, fn(waker) { #(waker.0, Nil) })
    fn(tx, job) { end_wake(store, served, tx, job) }
  })
}

/// The worker's definition: its id, version, codecs, queue and policies,
/// which a submitted job records, around `handle`. The port submits jobs
/// with a definition whose handler never runs.
fn wake_definition(
  store: Store,
  handle: fn(worker.Context, WakeJob) -> worker.Response(String, String),
) -> worker.Worker(WakeJob, String, String) {
  worker.responding(
    "decisions.wake",
    input: worker.codec(
      worker.infallible(fn(wake: WakeJob) {
        case wake {
          WakeJob(wake:, point:, occurrence:, at_ms:) ->
            json.object([
              #("wake", json.int(wake)),
              #("point", json.string(point)),
              #("occurrence", json.string(occurrence)),
              #("at_ms", json.int(at_ms)),
            ])
          WakeSetAside(wake:, record:) ->
            set_aside_to_json([
              #("wake", json.int(wake)),
              #("record", json.bool(record)),
            ])
        }
      }),
      {
        let deliver = {
          use wake <- decode.field("wake", decode.int)
          use point <- decode.field("point", decode.string)
          use occurrence <- decode.field("occurrence", decode.string)
          use at_ms <- decode.field("at_ms", decode.int)
          decode.success(WakeJob(wake:, point:, occurrence:, at_ms:))
        }
        decode.one_of(deliver, [
          decode.at(["set_aside"], {
            use wake <- decode.field("wake", decode.int)
            use record <- decode.field("record", decode.bool)
            decode.success(WakeSetAside(wake:, record:))
          }),
        ])
      },
    ),
    output: text_codec(),
    handle:,
  )
  |> worker.with_queue(store.queue)
  |> worker.with_error_codec(text_codec())
  |> worker.with_abandonment(worker.ReplayAfterLeaseExpiry(replays))
  |> worker.with_settlement(settle_wake)
  |> worker.with_max_snoozes(store.snooze_limit)
  |> worker.with_max_attempts(store.wake_attempts)
}

/// A handler for a definition that only submits jobs.
@internal
pub fn never_runs(
  _context: worker.Context,
  _input: input,
) -> worker.Response(String, String) {
  worker.Failed("this definition only submits jobs")
}

/// The codec of a job's output and error, which are text.
@internal
pub fn text_codec() -> worker.Codec(String) {
  worker.codec(worker.infallible(json.string), decode.string)
}

/// The input of a job that reports what was set aside. A node of an earlier
/// release cannot read it and ends the job failed, so that the lost event is
/// seen; the row stays set aside.
@internal
pub fn set_aside_to_json(row: List(#(String, json.Json))) -> json.Json {
  json.object([#("set_aside", json.object(row))])
}

type WakeOutcome {
  NothingPending
  Done(lag_ms: Int)
  Early(until: Timestamp, now: Timestamp)
}

type WakeFailure {
  WakeStore(StoreError)
  WakeRefused(Refusal)
  /// The waker raised; treated as an application failure: counted.
  WakeRaised(String)
}

/// How long a delivery whose store was contended or unavailable waits
/// before it is tried again. It is a Grind snooze, which uses no attempt.
@internal
pub const retry_after_ms = 2000

/// The handler writes nothing for a job that ends without success: `end_wake`
/// does, in the transaction that ends it.
fn deliver_wake(
  store: Store,
  wakers: List(Waker),
  context: worker.Context,
  input: WakeJob,
) -> worker.Response(String, String) {
  case input {
    WakeSetAside(wake:, record:) ->
      report_aside(
        store.name,
        worker.connection(context),
        "SELECT point, occurrence_id, set_aside_reason FROM decisions_wakes
         WHERE id = $1 AND set_aside_at IS NOT NULL",
        pog.int(wake),
        aside_kinds(record:),
      )
    WakeJob(wake:, point:, occurrence:, at_ms:) -> {
      let row = WakeRow(wake:, point:, occurrence:, at_ms:)
      case deliver_one(store, wakers, worker.connection(context), row) {
        WakeDelivered -> worker.Succeeded("delivered")
        WakeNothing -> worker.Succeeded("nothing pending")
        WakeEarly(after_ms:) ->
          worker.Snoozed(
            after: duration.milliseconds(after_ms),
            reason: "nothing is due before the store's clock reaches it",
          )
        WakeRetry(reason:) -> retry_later(reason)
        WakeAside(reason:, ..) -> worker.Discarded(reason)
        WakeDone(reason:) -> worker.Succeeded("done: " <> reason)
        WakeFailed(reason:) -> worker.Failed(reason)
      }
    }
  }
}

/// The wake-up worker's ending (`worker.with_ending`): set the wake-up's row
/// aside, and its record with it when that is what could not be acted on.
fn end_wake(
  store: Store,
  served: List(#(String, Nil)),
  tx: pog.Connection,
  job: Ended(WakeJob, String),
) -> Result(Nil, String) {
  use reason <- end_delivery(store, tx, job)
  case ended.input(job) {
    WakeSetAside(..) -> Ok(None)
    WakeJob(wake:, point:, occurrence:, at_ms:) -> {
      let row = WakeRow(wake:, point:, occurrence:, at_ms:)
      let record = case ended.cause(job) {
        ended.Discarded(_) -> result.is_ok(wake_target(served, row))
        _ -> False
      }
      use kinds <- result.map(aside_wake(tx, row, reason, record:))
      case kinds {
        [] -> None
        _ ->
          Some(job.new(
            wake_definition(store, never_runs),
            WakeSetAside(
              wake:,
              record: list.contains(kinds, telemetry.Occurrence),
            ),
          ))
      }
    }
  }
}

/// The ending of both delivery workers, run by Grind in the transaction that
/// ends a job without success. `set_aside` sets the job's row aside with the
/// reason, and answers the job that reports it, or `None` when the row was no
/// longer pending. All of it commits or none does. It may run more than once,
/// so it does database work only and leaves the event to that job.
///
/// A cancelled job leaves its row pending: the row is the authority, and
/// `sweep` gives it a new job.
fn end_delivery(
  store: Store,
  tx: pog.Connection,
  job: Ended(input, String),
  set_aside: fn(String) ->
    Result(Option(job.Job(input, String, String)), StoreError),
) -> Result(Nil, String) {
  case ended.cause(job), ending_reason(ended.cause(job)) {
    ended.SettledAsFailed(cancellation_requested: True, ..), _ | _, None ->
      Ok(Nil)
    _, Some(reason) ->
      {
        use report <- result.try(set_aside(reason))
        case report {
          None -> Ok(Nil)
          Some(report) ->
            job.with_queue(report, store.queue)
            |> job.with_correlation(ended.correlation(job))
            |> admit(store, tx, _)
            |> result.replace(Nil)
        }
      }
      |> result.map_error(store.describe)
  }
}

/// Why a job failed, for the record it leaves: what its last delivery or its
/// settlement said, and at the snooze limit how many deliveries came before.
/// `None` for a job that was cancelled, which did not fail.
@internal
pub fn ending_reason(cause: ended.Cause(String)) -> Option(String) {
  case cause {
    ended.BudgetExhausted(error)
    | ended.RetryDeclined(error)
    | ended.SettledAsFailed(error:, ..) -> Some(error)
    ended.ResultRefused(reason) | ended.Discarded(reason) -> Some(reason)
    ended.SnoozeLimitReached(snoozes:, reason:) ->
      Some(
        "delivered again "
        <> int.to_string(snoozes)
        <> " times without an outcome; the last: "
        <> reason,
      )
    ended.Cancelled(_) -> None
  }
}

/// What one delivery of a wake-up did. The worker and `deliver_due` share
/// it, so both follow one code path.
type WakeResult {
  WakeDelivered
  WakeNothing
  WakeEarly(after_ms: Int)
  WakeRetry(reason: String)
  /// `record`: the occurrence cannot be acted on and goes aside too.
  WakeAside(reason: String, record: Bool)
  WakeDone(reason: String)
  WakeFailed(reason: String)
}

/// The waker and the occurrence a wake-up is for, or why there is none. A
/// wake-up set aside although it has both is one whose record could not be
/// acted on, so the record is set aside with it (ADR 0070).
fn wake_target(
  wakers: List(#(String, waker)),
  input: WakeRow,
) -> Result(#(waker, Key), String) {
  use waker <- result.try(
    list.key_find(wakers, input.point)
    |> result.replace_error("no desk serves the point " <> input.point),
  )
  // A corrupt row's id is not a key.
  key.from_store(input.occurrence)
  |> result.map(fn(occurrence) { #(waker, occurrence) })
}

/// Deliver a wake-up. One to set aside is only named (`WakeAside`): the
/// caller writes it.
fn deliver_one(
  store: Store,
  wakers: List(Waker),
  db: pog.Connection,
  input: WakeRow,
) -> WakeResult {
  case wake_target(wakers, input) {
    Error(reason) -> WakeAside(reason, record: False)
    Ok(#(waker, occurrence)) -> {
      let outcome =
        pog.transaction(db, fn(tx) {
          use Nil <- result.try(
            lock_occurrence(store, tx, input.occurrence)
            |> result.map_error(fn(error) {
              // A refusal, as the waker's own `load` would answer it: a
              // transaction at the wrong isolation level fails each time,
              // so it is counted, and contention is not.
              WakeRefused(decisions.StoreFailed(error))
            }),
          )
          use pending <- result.try(
            pog.query(
              "SELECT decisions_ms(at) FROM decisions_wakes
               WHERE id = $1 AND set_aside_at IS NULL",
            )
            |> pog.parameter(pog.int(input.wake))
            |> pog.returning(decode.at([0], sql.time()))
            |> sql.run(tx)
            |> result.map_error(WakeStore),
          )
          case pending {
            [] -> Ok(NothingPending)
            [at, ..] ->
              case sql.rescue(fn() { waker(Tx(tx), occurrence) }) {
                Error(raised) -> Error(WakeRaised(raised))
                Ok(Ok(None)) -> {
                  use _ <- result.try(
                    pog.query("DELETE FROM decisions_wakes WHERE id = $1")
                    |> pog.parameter(pog.int(input.wake))
                    |> sql.run(tx)
                    |> result.map_error(WakeStore),
                  )
                  use now <- result.try(
                    clock(store, tx) |> result.map_error(WakeStore),
                  )
                  Ok(Done(
                    lag_ms: wire.milliseconds(now) - wire.milliseconds(at),
                  ))
                }
                // Measured on the store's clock, in the same transaction:
                // the snooze is the time left on that clock, so a store
                // clock ahead of or behind the node's cannot make it a time
                // already past.
                Ok(Ok(Some(until))) ->
                  clock(store, tx)
                  |> result.map(fn(now) { Early(until:, now:) })
                  |> result.map_error(WakeStore)
                Ok(Error(refusal)) -> Error(WakeRefused(refusal))
              }
          }
        })
      case outcome {
        Ok(NothingPending) -> WakeNothing
        Ok(Done(lag_ms:)) -> {
          sinal.emit(
            telemetry.wake_delivered(),
            telemetry.Count(1),
            telemetry.Delivered(
              source: store.name,
              wake: input.wake,
              point: input.point,
              occurrence: input.occurrence,
              lag_ms:,
            ),
          )
          WakeDelivered
        }
        Ok(Early(until:, now:)) -> {
          sinal.emit(
            telemetry.wake_rescheduled(),
            telemetry.Count(1),
            telemetry.Rescheduled(
              source: store.name,
              wake: input.wake,
              point: input.point,
              occurrence: input.occurrence,
              until_ms: wire.milliseconds(until),
            ),
          )
          WakeEarly(after_ms: remaining_ms(until, now))
        }
        Error(pog.TransactionRolledBack(WakeStore(error))) ->
          WakeRetry(store.describe(error))
        Error(pog.TransactionQueryError(error)) ->
          WakeRetry(sql.describe(error))
        Error(pog.TransactionRolledBack(WakeRaised(raised))) ->
          WakeFailed("the waker raised: " <> raised)
        Error(pog.TransactionRolledBack(WakeRefused(refusal))) -> {
          let reason = decisions.describe(refusal)
          case decisions.handling(decisions.DeskRefused(refusal)) {
            decisions.Redeliver -> WakeRetry(reason)
            decisions.SetAside -> WakeAside(reason, record: True)
            decisions.Backoff -> WakeFailed(reason)
            // The record says the wake-up has nothing left to do.
            decisions.Drop ->
              case
                pog.query("DELETE FROM decisions_wakes WHERE id = $1")
                |> pog.parameter(pog.int(input.wake))
                |> pog.execute(db)
              {
                Ok(_) -> WakeDone(reason)
                Error(error) -> WakeRetry(sql.describe(error))
              }
          }
        }
      }
    }
  }
}

/// Deliver now every pending wake-up that is due on the store's clock, at
/// most `limit` of them, the earliest first, through exactly the code path
/// of `wake_worker`: the pending row is the authority, the point's waker
/// runs and the row is removed in one transaction, a waker that answers
/// `Some(until)` leaves its row pending, and poison is set aside. A counted
/// failure is not counted here (the row stays pending for the worker).
/// Returns how many were delivered, or the first refused write that would
/// have set one aside: what came before it stays delivered, and the rest
/// stays pending.
///
/// It is for tests that use `with_clock_offset` (a wake-up's Grind job is
/// scheduled on the database's clock and cannot come due sooner), and for
/// an operator who wants the due wake-ups delivered without waiting for the
/// queue. It is safe beside the worker: each wake-up is delivered in a
/// transaction that locks its occurrence, and the Grind job that arrives
/// later finds the row gone and does nothing. `deliver_notices` does the
/// same for settlement notices.
pub fn deliver_due(
  store: Store,
  db: Pool,
  wakers: List(Waker),
  limit limit: Int,
) -> Result(Int, StoreError) {
  let db = sql.pool_connection(db)
  use now <- result.try(clock(store, db))
  use due <- result.try(
    pog.query(
      "SELECT id, point, occurrence_id, decisions_ms(at) FROM decisions_wakes
       WHERE set_aside_at IS NULL AND at <= decisions_at($1)
       ORDER BY at, id LIMIT $2",
    )
    |> pog.parameter(sql.at(now))
    |> pog.parameter(pog.int(limit))
    |> pog.returning(wake_row())
    |> sql.run(db),
  )
  use delivered, input <- list.try_fold(due, 0)
  case deliver_one(store, wakers, db, input) {
    WakeDelivered -> Ok(delivered + 1)
    WakeAside(reason:, record:) ->
      set_aside_now(store, db, input.point, input.occurrence, reason, fn(tx) {
        aside_wake(tx, input, reason, record:)
      })
      |> result.replace(delivered)
    _ -> Ok(delivered)
  }
}

/// Set aside without a job, in a transaction of its own, and report it. The
/// caller hears a write the store refuses: the row stays pending, and nothing
/// here tries again.
fn set_aside_now(
  store: Store,
  db: pog.Connection,
  point: String,
  occurrence: String,
  reason: String,
  write: fn(pog.Connection) -> Result(List(telemetry.Kind), StoreError),
) -> Result(Nil, StoreError) {
  case pog.transaction(db, write) {
    Ok(kinds) ->
      Ok(emit_set_aside(store.name, kinds, point, occurrence, reason))
    Error(pog.TransactionRolledBack(error)) -> Error(error)
    Error(pog.TransactionQueryError(error)) -> Error(sql.store_error(error))
  }
}

fn wake_row() -> decode.Decoder(WakeRow) {
  use wake <- decode.field(0, decode.int)
  use point <- decode.field(1, decode.string)
  use occurrence <- decode.field(2, decode.string)
  use at_ms <- decode.field(3, decode.int)
  decode.success(WakeRow(wake:, point:, occurrence:, at_ms:))
}

/// What `sweep` admitted.
pub type Swept {
  Swept(
    /// Pending wake-ups that had no live job and got one.
    wakes: Int,
    /// Undelivered notices of followed points that had no live job and
    /// got one.
    notices: Int,
    /// The Grind jobs, held uncertain with no settlement to come (left for
    /// a person), whose pending rows got a new job here. Each still waits
    /// in Grind's list of uncertain jobs: resolve it there with any
    /// decision. Its row stays the authority, so a replay of it delivers
    /// nothing twice.
    left_uncertain: List(Int),
  )
}

/// Admit a Grind job for every pending wake-up, and every undelivered
/// settlement notice of a point the store follows, whose job will not
/// deliver it: a job missing (never admitted, as for a point added to
/// `following` after its occurrences settled, or pruned), ended while its
/// row stayed pending, or held uncertain and left for a person. A job held
/// uncertain whose declared settlement is still due is left to that
/// settlement (see `wake_worker`). Run it once the runtime has started,
/// and whenever an operator wants to; it is safe beside the workers,
/// because the row stays the authority: a job admitted twice delivers
/// once, and the second finds nothing pending.
///
/// It reads the pending rows in batches of 500, those without a
/// recorded job first, then the others in the order of their jobs. A row
/// without a job needs no Grind read. For the other rows of a batch, one
/// listing of the store's queue in Grind reads their jobs, from the first
/// job's id to the last; it reads another page only when more than 10 000
/// jobs of the queue fall between them. So its memory is bounded by a
/// batch, and its reads grow with the batches, not with the rows. A
/// storage failure, Grind's included, is an `Error`, never a row taken for
/// one without a job.
pub fn sweep(store: Store, db: Pool) -> Result(Swept, StoreError) {
  let db = sql.pool_connection(db)
  let wakes =
    Pending(
      from: "decisions_wakes WHERE set_aside_at IS NULL",
      columns: "id, point, occurrence_id, decisions_ms(at), id, job_id",
      parameters: [],
      row: {
        use input <- decode.then(wake_row())
        use id <- decode.field(4, decode.int)
        use job_id <- decode.field(5, decode.optional(decode.int))
        decode.success(Row(input:, id:, job_id:))
      },
      worker: worker.id(wake_definition(store, never_runs)),
      readmit: fn(input: WakeRow) {
        readmit(db, "decisions_wakes", input.wake, fn(tx) {
          admit_wake(
            store,
            tx,
            input,
            "decisions.wake:"
              <> int.to_string(input.wake)
              <> ":"
              <> sql.new_id(),
          )
        })
      },
    )
  let notices =
    Pending(
      from: "decisions_settled
             WHERE delivered_at IS NULL AND set_aside_at IS NULL
               AND point = ANY ($1::text[])",
      columns: "id, point, occurrence_id, job_id",
      parameters: [pog.array(pog.text, store.followed)],
      row: {
        use notice <- decode.field(0, decode.int)
        use point <- decode.field(1, decode.string)
        use occurrence <- decode.field(2, decode.string)
        use job_id <- decode.field(3, decode.optional(decode.int))
        decode.success(Row(
          input: NoticeRow(notice:, point:, occurrence:),
          id: notice,
          job_id:,
        ))
      },
      worker: worker.id(settlement_definition(store, never_runs)),
      readmit: fn(input: NoticeRow) {
        readmit(db, "decisions_settled", input.notice, fn(tx) {
          admit_notice(
            store,
            tx,
            input,
            "decisions.settlement:"
              <> int.to_string(input.notice)
              <> ":"
              <> sql.new_id(),
          )
        })
      },
    )
  use #(woken, left) <- result.try(swept(store, db, wakes, #(0, [])))
  use #(noticed, left) <- result.map(swept(store, db, notices, #(0, left)))
  Swept(wakes: woken, notices: noticed, left_uncertain: list.reverse(left))
}

/// How many pending rows `sweep` reads at once.
const sweep_batch = 500

/// The most jobs one Grind listing returns.
const job_page = 10_000

/// One kind of pending row `sweep` reads: where its rows are, how one is
/// read, the worker its jobs belong to, and how its job is admitted again.
type Pending(input) {
  Pending(
    /// The table and the condition every pending row meets.
    from: String,
    /// The columns `row` reads.
    columns: String,
    /// The parameters `from` names, `$1` onwards.
    parameters: List(pog.Value),
    row: decode.Decoder(Row(input)),
    worker: String,
    readmit: fn(input) -> Result(Int, StoreError),
  )
}

/// A pending row: the job's input, the row's id and its recorded job.
type Row(input) {
  Row(input: input, id: Int, job_id: Option(Int))
}

/// Sweep one kind of row: those without a job, then those with one. A job
/// admitted here has an id above `ceiling`, read first, so its row is not
/// read again.
fn swept(
  store: Store,
  db: pog.Connection,
  kind: Pending(input),
  swept: #(Int, List(Int)),
) -> Result(#(Int, List(Int)), StoreError) {
  use ceiling <- result.try(
    pog.query("SELECT coalesce(max(job_id), 0) FROM " <> kind.from)
    |> parameters(kind.parameters)
    |> pog.returning(decode.at([0], decode.int))
    |> sql.run(db)
    |> result.map(fn(rows) { list.first(rows) |> result.unwrap(0) }),
  )
  use swept <- result.try(without_jobs(db, kind, 0, swept))
  with_jobs(store, db, kind, ceiling, #(0, 0), swept)
}

/// The rows with no recorded job, after the row `after`, a batch at a time.
fn without_jobs(
  db: pog.Connection,
  kind: Pending(input),
  after: Int,
  swept: #(Int, List(Int)),
) -> Result(#(Int, List(Int)), StoreError) {
  let next = list.length(kind.parameters) + 1
  use rows <- result.try(
    pog.query(
      "SELECT "
      <> kind.columns
      <> " FROM "
      <> kind.from
      <> " AND job_id IS NULL AND id > $"
      <> int.to_string(next)
      <> " ORDER BY id LIMIT $"
      <> int.to_string(next + 1),
    )
    |> parameters(
      list.append(kind.parameters, [pog.int(after), pog.int(sweep_batch)]),
    )
    |> pog.returning(kind.row)
    |> sql.run(db),
  )
  use swept <- result.try(
    list.try_fold(rows, swept, fn(swept, row) {
      readmit_unless_live(swept, NoJob, fn() { kind.readmit(row.input) })
    }),
  )
  case list.last(rows) {
    Ok(last) if rows != [] ->
      case list.length(rows) == sweep_batch {
        True -> without_jobs(db, kind, last.id, swept)
        False -> Ok(swept)
      }
    _ -> Ok(swept)
  }
}

/// The rows with a recorded job at or below `ceiling`, after `after` (a
/// job id and a row id), a batch at a time in job order, each batch's jobs
/// read in one listing.
fn with_jobs(
  store: Store,
  db: pog.Connection,
  kind: Pending(input),
  ceiling: Int,
  after: #(Int, Int),
  swept: #(Int, List(Int)),
) -> Result(#(Int, List(Int)), StoreError) {
  let next = list.length(kind.parameters) + 1
  let n = fn(offset) { "$" <> int.to_string(next + offset) }
  use rows <- result.try(
    pog.query(
      "SELECT "
      <> kind.columns
      <> " FROM "
      <> kind.from
      <> " AND job_id IS NOT NULL AND job_id <= "
      <> n(0)
      <> " AND (job_id, id) > ("
      <> n(1)
      <> ", "
      <> n(2)
      <> ") ORDER BY job_id, id LIMIT "
      <> n(3),
    )
    |> parameters(
      list.append(kind.parameters, [
        pog.int(ceiling),
        pog.int(after.0),
        pog.int(after.1),
        pog.int(sweep_batch),
      ]),
    )
    |> pog.returning(kind.row)
    |> sql.run(db),
  )
  let ids = list.filter_map(rows, fn(row) { option.to_result(row.job_id, Nil) })
  case ids, list.last(ids), list.last(rows) {
    [first, ..], Ok(last), Ok(final) -> {
      use jobs <- result.try(jobs_between(store, first, last, dict.new()))
      use swept <- result.try(
        list.try_fold(rows, swept, fn(swept, row) {
          let recorded = recorded(kind.worker, row.job_id, jobs)
          readmit_unless_live(swept, recorded, fn() { kind.readmit(row.input) })
        }),
      )
      case list.length(rows) == sweep_batch {
        True -> with_jobs(store, db, kind, ceiling, #(last, final.id), swept)
        False -> Ok(swept)
      }
    }
    _, _, _ -> Ok(swept)
  }
}

fn parameters(query: pog.Query(a), values: List(pog.Value)) -> pog.Query(a) {
  list.fold(values, query, pog.parameter)
}

/// The jobs of the store's queue with ids from `first` to `last`, by id,
/// read a page of `job_page` at a time.
fn jobs_between(
  store: Store,
  first: Int,
  last: Int,
  jobs: Dict(Int, admin.JobSummary),
) -> Result(Dict(Int, admin.JobSummary), StoreError) {
  use page <- result.try(
    admin.list(
      store.jobs,
      admin.query(limit: job_page)
        |> admin.in_queue(store.queue)
        |> admin.after(first - 1),
    )
    |> result.map_error(fn(error) {
      store.Unavailable(
        "Grind's jobs could not be listed: " <> admin.describe_error(error),
      )
    }),
  )
  let jobs =
    list.fold(page, jobs, fn(jobs, job) {
      case job.id <= last {
        True -> dict.insert(jobs, job.id, job)
        False -> jobs
      }
    })
  case list.last(page) {
    Ok(final) if final.id < last ->
      case list.length(page) == job_page {
        True -> jobs_between(store, final.id + 1, last, jobs)
        False -> Ok(jobs)
      }
    _ -> Ok(jobs)
  }
}

/// What a row's recorded job will do for it, from its listing: the state
/// and the settlement mark are read together, so a job held uncertain is
/// told apart by the mark it had when it was listed.
fn recorded(
  worker_id: String,
  job_id: Option(Int),
  jobs: Dict(Int, admin.JobSummary),
) -> Recorded {
  case option.map(job_id, dict.get(jobs, _)) {
    // The id names no job of this row's worker in this queue: never its
    // job, pruned, or another runtime's.
    None | Some(Error(Nil)) -> NoJob
    Some(Ok(summary)) if summary.worker_id != worker_id -> NoJob
    Some(Ok(summary)) ->
      case summary.state {
        job.Uncertain ->
          case option.then(summary.settlement, admin.mark_due_at) {
            Some(_) -> AwaitingSettlement
            None -> LeftUncertain(job: summary.id)
          }
        state ->
          case job.is_finished(state) {
            True -> Ended
            False -> Live
          }
      }
  }
}

/// What a pending row's recorded Grind job will do for it.
type Recorded {
  /// No job recorded, or none Grind holds as this row's: never admitted,
  /// pruned, or another runtime's.
  NoJob
  /// Waiting or running: it will deliver the row.
  Live
  /// Held uncertain, and its worker's declared settlement is still due: the
  /// settlement decides it.
  AwaitingSettlement
  /// Held uncertain with no settlement to come: left for a person, so it
  /// will not deliver the row by itself.
  LeftUncertain(job: Int)
  /// Finished while its row stayed pending: it will not deliver again.
  Ended
}

fn readmit_unless_live(
  swept: #(Int, List(Int)),
  recorded: Recorded,
  readmit: fn() -> Result(Int, StoreError),
) -> Result(#(Int, List(Int)), StoreError) {
  let #(count, left) = swept
  case recorded {
    Live | AwaitingSettlement -> Ok(swept)
    NoJob | Ended ->
      result.map(readmit(), fn(admitted) { #(count + admitted, left) })
    LeftUncertain(job:) ->
      result.map(readmit(), fn(admitted) {
        case admitted {
          0 -> #(count, left)
          _ -> #(count + admitted, [job, ..left])
        }
      })
  }
}

/// Lock the row (still pending, or skip it), admit its job, commit. A row
/// another transaction holds is skipped, not waited for: a delivery is
/// working on it, and a delivery that hangs must not hold the sweep too.
fn readmit(
  db: pog.Connection,
  table: String,
  id: Int,
  admit: fn(pog.Connection) -> Result(Nil, StoreError),
) -> Result(Int, StoreError) {
  let pending = case table {
    "decisions_wakes" -> "set_aside_at IS NULL"
    _ -> "delivered_at IS NULL AND set_aside_at IS NULL"
  }
  pog.transaction(db, fn(tx) {
    use rows <- result.try(
      pog.query(
        "SELECT id FROM "
        <> table
        <> " WHERE id = $1 AND "
        <> pending
        <> " FOR UPDATE SKIP LOCKED",
      )
      |> pog.parameter(pog.int(id))
      |> pog.returning(decode.at([0], decode.int))
      |> sql.run(tx),
    )
    case rows {
      [] -> Ok(0)
      _ -> admit(tx) |> result.replace(1)
    }
  })
  |> result.map_error(fn(error) {
    case error {
      pog.TransactionRolledBack(error) -> error
      pog.TransactionQueryError(error) -> sql.store_error(error)
    }
  })
}

/// Milliseconds from `now` to `until` on one clock, at least 1.
fn remaining_ms(until: Timestamp, now: Timestamp) -> Int {
  int.max(1, wire.milliseconds(until) - wire.milliseconds(now))
}

fn retry_later(reason: String) -> worker.Response(String, String) {
  worker.Snoozed(after: duration.milliseconds(retry_after_ms), reason:)
}

/// Set a wake-up aside, and with `record` its occurrence too; the kinds it
/// set aside, none when the wake-up was no longer pending. The occurrence is
/// then left alone: another delivery has acted on it since `reason` was
/// given, which can be long ago when the write was refused. It is locked
/// first, as every verb locks it before its wake-ups.
fn aside_wake(
  tx: pog.Connection,
  input: WakeRow,
  reason: String,
  record record: Bool,
) -> Result(List(telemetry.Kind), StoreError) {
  case record {
    False -> {
      use pending <- result.map(wake_aside(tx, input.wake, reason))
      kind_when(pending, telemetry.WakeUp)
    }
    True -> {
      use _ <- result.try(
        pog.query(
          "SELECT 1 FROM decisions_occurrences WHERE id = $1 FOR UPDATE",
        )
        |> pog.parameter(pog.text(input.occurrence))
        |> sql.run(tx),
      )
      use pending <- result.try(wake_aside(tx, input.wake, reason))
      use <- bool.guard(when: !pending, return: Ok([]))
      use point <- result.map(occurrence_aside(tx, input.occurrence, reason))
      aside_kinds(record: option.is_some(point))
    }
  }
}

fn kind_when(set_aside: Bool, kind: telemetry.Kind) -> List(telemetry.Kind) {
  case set_aside {
    True -> [kind]
    False -> []
  }
}

/// Set a pending wake-up's row aside; `False` when it was no longer
/// pending.
fn wake_aside(
  db: pog.Connection,
  wake: Int,
  reason: String,
) -> Result(Bool, StoreError) {
  pog.query(
    "UPDATE decisions_wakes
     SET set_aside_at = clock_timestamp(), set_aside_reason = $2
     WHERE id = $1 AND set_aside_at IS NULL",
  )
  |> pog.parameter(pog.int(wake))
  |> pog.parameter(pog.text(reason))
  |> pog.execute(db)
  |> result.map(fn(returned) { returned.count == 1 })
  |> result.map_error(sql.store_error)
}

fn aside_kinds(record record: Bool) -> List(telemetry.Kind) {
  [telemetry.WakeUp, ..kind_when(record, telemetry.Occurrence)]
}

/// The job that follows a setting aside: read the row, which `select` answers
/// as its point, its occurrence and the reason, and emit an event for each of
/// `kinds`.
@internal
pub fn report_aside(
  source: String,
  db: pog.Connection,
  select: String,
  id: pog.Value,
  kinds: List(telemetry.Kind),
) -> worker.Response(String, String) {
  let found =
    pog.query(select)
    |> pog.parameter(id)
    |> pog.returning({
      use point <- decode.field(0, decode.string)
      use occurrence <- decode.field(1, decode.string)
      use reason <- decode.field(2, decode.string)
      decode.success(#(point, occurrence, reason))
    })
    |> sql.run(db)
  case found {
    Ok([#(point, occurrence, reason), ..]) -> {
      emit_set_aside(source, kinds, point, occurrence, reason)
      worker.Succeeded("reported as set aside")
    }
    Ok([]) -> worker.Succeeded("nothing is set aside")
    Error(error) -> retry_later(store.describe(error))
  }
}

fn emit_set_aside(
  source: String,
  kinds: List(telemetry.Kind),
  point: String,
  occurrence: String,
  reason: String,
) -> Nil {
  list.each(kinds, fn(kind) {
    sinal.emit(
      telemetry.set_aside(),
      telemetry.Count(1),
      telemetry.SetAside(source:, kind:, point:, occurrence:, reason:),
    )
  })
}

// -- Abandoned deliveries ------------------------------------------------------------

/// The lease-expiry replays Grind gives a wake-up or notice job, and a
/// trigger's unless set, before it holds the job uncertain
/// (`worker.ReplayAfterLeaseExpiry`).
@internal
pub const replays = 10

/// How many replays the workers' declared settlement authorises for one
/// abandoned wake-up or notice job once Grind's own replays are used up,
/// before it gives the job up. `AuthorizeReplay` does not give the job
/// its replays back, so each one is a single further delivery.
pub const authorized_replay_limit = 3

/// What becomes of a delivery Grind abandoned (its lease expired with no
/// replay left), decided from its row and the abandoned job alone.
type AbandonedDelivery {
  /// The row is no longer pending: nothing is left to deliver.
  NoLongerPending
  /// The row is pending: deliver it again.
  DeliverAgain
  /// The row is pending, but a cancellation of the job was requested, and
  /// Grind declines a replay then. The job ends failed; the row stays the
  /// authority, so `sweep` gives it a new job.
  CancelRequested
  /// The row is pending and the authorised replays are used up: the job
  /// fails, and its ending sets the row aside.
  GiveUp
}

fn abandoned_delivery(
  pending: Bool,
  job: Abandoned(input),
) -> AbandonedDelivery {
  case
    pending,
    abandoned.cancellation_requested(job),
    abandoned.authorized_replays(job) < authorized_replay_limit
  {
    False, _, _ -> NoLongerPending
    True, True, _ -> CancelRequested
    True, False, True -> DeliverAgain
    True, False, False -> GiveUp
  }
}

/// The wake-up worker's settlement (`worker.with_settlement`), run by Grind
/// in a transaction of its own when a delivery is abandoned for good. It only
/// decides: a job it gives up goes through the worker's ending, as every job
/// that fails does.
fn settle_wake(
  tx: pog.Connection,
  job: Abandoned(WakeJob),
) -> Result(worker.Settlement(String, String), String) {
  case abandoned.input(job) {
    WakeJob(wake:, ..) ->
      pending(
        tx,
        "SELECT count(*) FROM decisions_wakes
         WHERE id = $1 AND set_aside_at IS NULL",
        wake,
      )
    // Its event is all it has left to do, and may be lost.
    WakeSetAside(..) -> Ok(False)
  }
  |> settle_abandoned(job, _)
}

/// The settlement worker's settlement, as `settle_wake`.
fn settle_notice(
  tx: pog.Connection,
  job: Abandoned(NoticeJob),
) -> Result(worker.Settlement(String, String), String) {
  case abandoned.input(job) {
    NoticeJob(notice:, ..) ->
      pending(
        tx,
        "SELECT count(*) FROM decisions_settled
         WHERE id = $1 AND delivered_at IS NULL AND set_aside_at IS NULL",
        notice,
      )
    NoticeSetAside(..) -> Ok(False)
  }
  |> settle_abandoned(job, _)
}

fn pending(
  tx: pog.Connection,
  query: String,
  id: Int,
) -> Result(Bool, StoreError) {
  pog.query(query)
  |> pog.parameter(pog.int(id))
  |> pog.returning(decode.at([0], decode.int))
  |> sql.run(tx)
  |> result.map(fn(counts) { counts != [0] })
}

/// An `Error` asks Grind to try again later; a storage failure is one.
fn settle_abandoned(
  job: Abandoned(input),
  pending: Result(Bool, StoreError),
) -> Result(worker.Settlement(String, String), String) {
  use pending <- result.try(pending |> result.map_error(store.describe))
  case abandoned_delivery(pending, job) {
    NoLongerPending -> Ok(worker.ConfirmSuccess("nothing pending"))
    DeliverAgain -> Ok(worker.AuthorizeReplay)
    CancelRequested ->
      Ok(worker.ConfirmFailure(
        "abandoned with a cancellation requested; its row is still pending, "
        <> "so this job delivered nothing, and sweep gives the row a new job",
      ))
    GiveUp -> Ok(worker.ConfirmFailure(given_up(job)))
  }
}

fn given_up(job: Abandoned(input)) -> String {
  "abandoned after "
  <> int.to_string(abandoned.replays(job))
  <> " replays and "
  <> int.to_string(abandoned.authorized_replays(job))
  <> " authorised replays: each delivery died with its node or outlived "
  <> "its lease; set aside so it blocks nothing"
}

// -- Settlements ---------------------------------------------------------------------------

/// A job of the settlement worker.
pub type NoticeJob {
  /// Deliver the notice: its row in `decisions_settled`, its point and its
  /// occurrence.
  NoticeJob(notice: Int, point: String, occurrence: String)
  /// Emit `telemetry.set_aside` for the notice in this row, as
  /// `WakeSetAside`.
  NoticeSetAside(notice: Int)
}

/// A pending row of `decisions_settled`, as `WakeRow`.
type NoticeRow {
  NoticeRow(notice: Int, point: String, occurrence: String)
}

/// `worker.with_settlement` for a worker of the application's whose
/// settlement runs verbs. Grind settles a job that an abandoned attempt
/// left `uncertain` in a transaction of its own; `settle` receives that
/// transaction as a `Tx`, so a verb (`decisions.report`, say), the
/// application's own writes on `connection(tx)`, a `grind.submit_in` and
/// Grind's decision commit together, or none of them does:
///
/// ```gleam
/// worker.new("payout.pay", input:, output:, perform: pay)
/// |> worker.with_abandonment(worker.ReplayAfterLeaseExpiry(max_replays: 3))
/// |> decisions_postgres.with_settlement(fn(tx, job) {
///   decisions.report(desk, tx, occurrence: abandoned.input(job),
///     effect: Uncertain("the pay attempt was abandoned"))
///   |> result.map_error(decisions.describe)
///   |> result.replace(worker.ConfirmFailure("abandoned"))
/// })
/// ```
///
/// Grind's rules for `settle` hold: short writes only, never a commit or a
/// rollback, and it may run again after it returned, keeping none of its
/// earlier writes. An `Error` rolls everything back and Grind tries again
/// later; return a verb's refusal as its description. The transaction
/// already holds the job's row when `settle` starts, and a verb then
/// locks the occurrence, so do not resolve the same job
/// (`admin.resolve_uncertain_in`) from a transaction that locked the
/// occurrence first; the database would end one of the two as a deadlock.
/// The verb sets the transaction's lock timeout, as in every transaction
/// of this package.
pub fn with_settlement(
  worker: worker.Worker(input, output, error),
  settle: fn(Tx, Abandoned(input)) ->
    Result(worker.Settlement(output, error), String),
) -> worker.Worker(input, output, error) {
  worker.with_settlement(worker, fn(transaction, job) {
    settle(Tx(transaction), job)
  })
}

/// `worker.with_ending` for a worker whose ending runs verbs, as
/// `with_settlement`.
@internal
pub fn with_ending(
  worker: worker.Worker(input, output, error),
  write: fn(Tx, Ended(input, error)) -> Result(Nil, String),
) -> worker.Worker(input, output, error) {
  worker.with_ending(worker, fn(transaction, job) {
    write(Tx(transaction), job)
  })
}

/// What follows a point's settlements: given the transaction and the
/// settled record's id, it starts what comes next, typically by reading the
/// record and calling a verb of another desk or resuming a run. Every
/// notice reaches it, including one for a record that ended before it
/// began. Read it with `decisions.read_record` to get the same
/// `Begun(occurrence)` or `NotBegun(pending)` the OTP runtime hands its
/// followers (ADR 0055); `decisions.read` refuses a record not begun. The
/// outcome of a record not begun is final (a lapsed one may still record
/// a late recommendation, expired, with no second notice): do not wait
/// for it to begin. An
/// `Error` rolls the delivery back; what happens next depends on the
/// failure (see `settlement_worker`). Wrap a verb's refusal
/// in `decisions.DeskRefused`, and the application's own failure, such as
/// a call to another system, in `decisions.ApplicationFailed`.
pub type Follower =
  #(String, fn(Tx, Key) -> Result(Nil, decisions.HandlerFailure))

/// The Grind worker that delivers settlement notices to what follows them.
/// Register it with the follower of every point named with `following`.
///
/// One delivery is one transaction on the runtime's pool: it locks the
/// notice's row, runs the follower, and marks the notice delivered. The
/// follower's own database writes therefore happen once per notice: a job
/// delivered again, or replayed after its worker was killed after the
/// commit, finds the notice delivered and does nothing. An effect outside
/// the database may happen more than once and must be idempotent (key it
/// by the occurrence's id).
///
/// A follower's failure is acted on by `decisions.handling(failure)`
/// alone, the same rule `decisions_otp`'s runtime follows:
///
/// - `Redeliver`: the job is snoozed for 2 seconds and delivered again. A
///   snooze uses no attempt.
/// - `Backoff`: the attempt is counted and retried with Grind's backoff (the
///   registered worker's retry policy); after the last attempt
///   (`with_settlement_attempts`, 20 unless set) the notice is set aside. A
///   follower that raises is counted the same way.
/// - `SetAside`: the notice is set aside at once.
/// - `Drop`: the notice is marked delivered and the job succeeds, with the
///   refusal in its output.
///
/// A notice delivered again without an outcome `with_snooze_limit` times is
/// set aside. With no follower for its point, the notice is set aside at
/// once. The notice is set aside in the transaction that ends its job, and
/// `telemetry.set_aside` follows, by the rules `wake_worker` states. `sweep`
/// gives a job to any undelivered notice of a followed point left without
/// one, such as one that settled before its point was followed.
///
/// An attempt whose lease expires is replayed up to 10 times, and then the
/// job is settled in Grind's sense (`worker.with_settlement`: what becomes of
/// an abandoned job, which is not this worker's settlement notice) by the
/// rule `wake_worker` states, with the notice's row in place of the
/// wake-up's.
///
/// A record superseded before it began (expected, then a newer event), or
/// lapsed at its own deadline before it began (its `recommend_by`), or
/// abandoned or given up,
/// still admits a notice, and its follower is handed it like any other.
/// Reading it (`decisions.read`) is refused with `EndedBefore`, whose handling is `Drop`: return that refusal
/// and the notice ends delivered; `decisions.read_record` tells such a
/// record apart as `NotBegun`. When a late recommendation was recorded
/// before the notice is delivered, `read` returns the expired occurrence
/// instead.
pub fn settlement_worker(
  store: Store,
  followers: List(Follower),
) -> worker.Worker(NoticeJob, String, String) {
  settlement_definition(store, fn(context, input) {
    deliver_notice(store, followers, context, input)
  })
  |> worker.with_ending(fn(tx, job) { end_notice(store, tx, job) })
}

fn settlement_definition(
  store: Store,
  handle: fn(worker.Context, NoticeJob) -> worker.Response(String, String),
) -> worker.Worker(NoticeJob, String, String) {
  worker.responding(
    "decisions.settlement",
    input: worker.codec(
      worker.infallible(fn(notice: NoticeJob) {
        case notice {
          NoticeJob(notice:, point:, occurrence:) ->
            json.object([
              #("notice", json.int(notice)),
              #("point", json.string(point)),
              #("occurrence", json.string(occurrence)),
            ])
          NoticeSetAside(notice:) ->
            set_aside_to_json([#("notice", json.int(notice))])
        }
      }),
      {
        let deliver = {
          use notice <- decode.field("notice", decode.int)
          use point <- decode.field("point", decode.string)
          use occurrence <- decode.field("occurrence", decode.string)
          decode.success(NoticeJob(notice:, point:, occurrence:))
        }
        decode.one_of(deliver, [
          decode.at(["set_aside", "notice"], decode.int)
          |> decode.map(NoticeSetAside),
        ])
      },
    ),
    output: text_codec(),
    handle:,
  )
  |> worker.with_queue(store.queue)
  |> worker.with_error_codec(text_codec())
  |> worker.with_abandonment(worker.ReplayAfterLeaseExpiry(replays))
  |> worker.with_settlement(settle_notice)
  |> worker.with_max_snoozes(store.snooze_limit)
  |> worker.with_max_attempts(store.settlement_attempts)
}

type NoticeFailure {
  NoticeStore(StoreError)
  FollowerFailed(decisions.HandlerFailure)
}

type NoticeOutcome {
  DeliveredBefore
  Delivered
  /// Another delivery holds the notice's row: it is not waited for.
  HeldElsewhere
}

/// What one delivery of a notice did. The worker and `deliver_notices`
/// share it.
type NoticeResult {
  NoticeDelivered
  NoticeBefore
  NoticeRetry(reason: String)
  NoticeAside(reason: String)
  NoticeDone(reason: String)
  NoticeFailed(reason: String)
}

/// The handler writes nothing for a job that ends without success, as
/// `deliver_wake`: `end_notice` does.
fn deliver_notice(
  store: Store,
  followers: List(Follower),
  context: worker.Context,
  input: NoticeJob,
) -> worker.Response(String, String) {
  case input {
    NoticeSetAside(notice:) ->
      report_aside(
        store.name,
        worker.connection(context),
        "SELECT point, occurrence_id, set_aside_reason FROM decisions_settled
         WHERE id = $1 AND set_aside_at IS NOT NULL",
        pog.int(notice),
        [telemetry.Notice],
      )
    NoticeJob(notice:, point:, occurrence:) -> {
      let row = NoticeRow(notice:, point:, occurrence:)
      case notice_one(store, followers, worker.connection(context), row) {
        NoticeDelivered -> worker.Succeeded("delivered")
        NoticeBefore -> worker.Succeeded("delivered before")
        NoticeRetry(reason:) -> retry_later(reason)
        NoticeAside(reason:) -> worker.Discarded(reason)
        NoticeDone(reason:) -> worker.Succeeded("done: " <> reason)
        NoticeFailed(reason:) -> worker.Failed(reason)
      }
    }
  }
}

/// The settlement worker's ending: set the notice's row aside.
fn end_notice(
  store: Store,
  tx: pog.Connection,
  job: Ended(NoticeJob, String),
) -> Result(Nil, String) {
  use reason <- end_delivery(store, tx, job)
  case ended.input(job) {
    NoticeSetAside(..) -> Ok(None)
    NoticeJob(notice:, ..) -> {
      use pending <- result.map(notice_aside(tx, notice, reason))
      case pending {
        False -> None
        True ->
          Some(job.new(
            settlement_definition(store, never_runs),
            NoticeSetAside(notice:),
          ))
      }
    }
  }
}

/// Deliver a notice. One to set aside is only named (`NoticeAside`): the
/// caller writes it.
fn notice_one(
  store: Store,
  followers: List(Follower),
  db: pog.Connection,
  input: NoticeRow,
) -> NoticeResult {
  case list.key_find(followers, input.point), key.from_store(input.occurrence) {
    Error(Nil), _ -> NoticeAside("nothing follows the point " <> input.point)
    // A corrupt row: its id is not a key.
    _, Error(reason) -> NoticeAside(reason)
    Ok(follow), Ok(occurrence) -> {
      let outcome =
        pog.transaction(db, fn(tx) {
          use pending <- result.try(
            lock_notice(tx, input.notice) |> result.map_error(NoticeStore),
          )
          case pending {
            NoticeGone -> Ok(DeliveredBefore)
            NoticeHeld -> Ok(HeldElsewhere)
            NoticeLocked -> {
              // A follower that raises is an application failure.
              let followed = case
                sql.rescue(fn() { follow(Tx(tx), occurrence) })
              {
                Ok(followed) -> followed
                Error(raised) ->
                  Error(decisions.ApplicationFailed(
                    "the follower raised: " <> raised,
                  ))
              }
              use Nil <- result.try(
                followed |> result.map_error(FollowerFailed),
              )
              mark_delivered(tx, input.notice)
              |> result.map_error(NoticeStore)
              |> result.replace(Delivered)
            }
          }
        })
      case outcome {
        Ok(DeliveredBefore) -> NoticeBefore
        Ok(HeldElsewhere) ->
          NoticeRetry("another delivery of the notice is in progress")
        Ok(Delivered) -> {
          sinal.emit(
            telemetry.settlement_delivered(),
            telemetry.Count(1),
            telemetry.Settled(
              source: store.name,
              notice: input.notice,
              point: input.point,
              occurrence: input.occurrence,
            ),
          )
          NoticeDelivered
        }
        Error(pog.TransactionRolledBack(NoticeStore(error))) ->
          NoticeRetry(store.describe(error))
        Error(pog.TransactionQueryError(error)) ->
          NoticeRetry(sql.describe(error))
        Error(pog.TransactionRolledBack(FollowerFailed(failure))) -> {
          let reason = case failure {
            decisions.DeskRefused(refusal:) -> decisions.describe(refusal)
            decisions.ApplicationFailed(reason:) -> reason
          }
          case decisions.handling(failure) {
            decisions.Redeliver -> NoticeRetry(reason)
            decisions.Backoff -> NoticeFailed(reason)
            decisions.SetAside -> NoticeAside(reason)
            // What follows has nothing left to do: the notice is marked
            // delivered in a transaction of its own.
            decisions.Drop ->
              case mark_delivered(db, input.notice) {
                Ok(Nil) -> NoticeDone(reason)
                Error(error) -> NoticeRetry(store.describe(error))
              }
          }
        }
      }
    }
  }
}

/// What `lock_notice` found.
type NoticeLock {
  /// The notice is pending and this transaction holds its row.
  NoticeLocked
  /// The notice is pending and another transaction holds its row.
  NoticeHeld
  /// The notice was delivered or set aside.
  NoticeGone
}

/// Lock a pending notice's row without waiting for it. A delivery whose
/// follower hangs holds the row for as long as it hangs; a replay of its
/// job then snoozes instead of holding a connection of the pool on the
/// same row. The second read, only when the row was skipped, tells a held
/// notice from one that is no longer pending.
fn lock_notice(
  tx: pog.Connection,
  notice: Int,
) -> Result(NoticeLock, StoreError) {
  let pending =
    "FROM decisions_settled
     WHERE id = $1 AND delivered_at IS NULL AND set_aside_at IS NULL"
  use locked <- result.try(
    pog.query("SELECT id " <> pending <> " FOR UPDATE SKIP LOCKED")
    |> pog.parameter(pog.int(notice))
    |> pog.returning(decode.at([0], decode.int))
    |> sql.run(tx),
  )
  case locked {
    [_, ..] -> Ok(NoticeLocked)
    [] ->
      pog.query("SELECT count(*) " <> pending)
      |> pog.parameter(pog.int(notice))
      |> pog.returning(decode.at([0], decode.int))
      |> sql.run(tx)
      |> result.map(fn(counted) {
        case counted {
          [0] | [] -> NoticeGone
          _ -> NoticeHeld
        }
      })
  }
}

/// Deliver now every undelivered settlement notice of a point the store
/// follows, at most `limit`, the oldest first, through exactly the code
/// path of `settlement_worker`. A counted failure is not counted here (the
/// notice stays for the worker). Returns how many were delivered, or the
/// first refused write that would have set one aside, as `deliver_due`. Like
/// `deliver_due`, it is for tests and operators, and safe beside the
/// worker: the notice's row is locked and marked delivered in the
/// follower's transaction.
pub fn deliver_notices(
  store: Store,
  db: Pool,
  followers: List(Follower),
  limit limit: Int,
) -> Result(Int, StoreError) {
  let db = sql.pool_connection(db)
  use pending <- result.try(
    pog.query(
      "SELECT id, point, occurrence_id FROM decisions_settled
       WHERE delivered_at IS NULL AND set_aside_at IS NULL
         AND point = ANY ($1::text[])
       ORDER BY id LIMIT $2",
    )
    |> pog.parameter(pog.array(pog.text, store.followed))
    |> pog.parameter(pog.int(limit))
    |> pog.returning({
      use notice <- decode.field(0, decode.int)
      use point <- decode.field(1, decode.string)
      use occurrence <- decode.field(2, decode.string)
      decode.success(NoticeRow(notice:, point:, occurrence:))
    })
    |> sql.run(db),
  )
  use delivered, input <- list.try_fold(pending, 0)
  case notice_one(store, followers, db, input) {
    NoticeDelivered -> Ok(delivered + 1)
    NoticeAside(reason:) ->
      set_aside_now(store, db, input.point, input.occurrence, reason, fn(tx) {
        notice_aside(tx, input.notice, reason)
        |> result.map(kind_when(_, telemetry.Notice))
      })
      |> result.replace(delivered)
    _ -> Ok(delivered)
  }
}

fn mark_delivered(
  connection: pog.Connection,
  notice: Int,
) -> Result(Nil, StoreError) {
  pog.query(
    "UPDATE decisions_settled SET delivered_at = clock_timestamp()
     WHERE id = $1 AND delivered_at IS NULL",
  )
  |> pog.parameter(pog.int(notice))
  |> sql.run(connection)
  |> result.replace(Nil)
}

/// Set an undelivered notice aside; `False` when it was no longer pending.
fn notice_aside(
  db: pog.Connection,
  notice: Int,
  reason: String,
) -> Result(Bool, StoreError) {
  pog.query(
    "UPDATE decisions_settled
     SET set_aside_at = clock_timestamp(), set_aside_reason = $2
     WHERE id = $1 AND set_aside_at IS NULL AND delivered_at IS NULL",
  )
  |> pog.parameter(pog.int(notice))
  |> pog.parameter(pog.text(reason))
  |> pog.execute(db)
  |> result.map(fn(returned) { returned.count == 1 })
  |> result.map_error(sql.store_error)
}
