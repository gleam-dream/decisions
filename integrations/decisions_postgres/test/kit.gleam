//// Test support: the throwaway cluster `scripts/test-postgres.sh` starts,
//// a Grind runtime per test in a Grind schema of its own, a desk builder
//// over the PostgreSQL port, a gated tool that writes an effect row, real
//// processes and the invariant checker.

import decisions.{type Desk, type Gated, type Ordinary, type Released, Gated}
import decisions/model
import decisions/occurrence
import decisions/policy.{type Policy, AnyoneHolding, Never, Proceed}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Subject, type Validator, Manifest, OwnAct, Person, Recommendation,
  RuleFired, Rules, Subject, Trigger, Validator,
}
import decisions/wire
import decisions_postgres.{
  type Follower, type Pool, type Store, type Tx, type Waker,
}
import decisions_postgres/telemetry
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp
import grind
import grind/admin
import grind/queue
import grind/worker
import json/blueprint/codec
import json/blueprint/number.{type Number}
import pog
import sinal
import support/policies

@external(erlang, "kit_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "kit_ffi", "unique")
pub fn unique() -> Int

@external(erlang, "kit_ffi", "monotonic_us")
pub fn monotonic_us() -> Int

/// The reductions `pid` has run so far: a measure of its work.
@external(erlang, "kit_ffi", "reductions")
pub fn reductions(pid: process.Pid) -> Int

@external(erlang, "kit_ffi", "ensure")
fn ensure(body: fn() -> a, cleanup: fn() -> b) -> a

@external(erlang, "kit_ffi", "read_file")
pub fn read_file(path: String) -> Result(String, Nil)

/// True the first time it is called with `key` on this node.
@external(erlang, "kit_ffi", "once")
pub fn once(key: String) -> Bool

@external(erlang, "kit_ffi", "write_file")
pub fn write_file(path: String, text: String) -> Nil

@external(erlang, "kit_ffi", "quiet_pool_shutdown")
fn quiet_pool_shutdown() -> Nil

@external(erlang, "kit_ffi", "rescue")
pub fn rescue(body: fn() -> a) -> Result(a, String)

/// Milliseconds a test moves its store's clock by, shared between
/// processes.
pub type Offset

@external(erlang, "kit_ffi", "offset_new")
pub fn offset_new() -> Offset

@external(erlang, "kit_ffi", "offset_get")
pub fn offset_get(offset: Offset) -> Int

@external(erlang, "kit_ffi", "offset_add")
pub fn offset_add(offset: Offset, ms: Int) -> Nil

/// The throwaway cluster's URL. These tests run only through
/// `scripts/test-postgres.sh`, which sets it; without it they fail rather
/// than pass untested.
pub fn url() -> String {
  case getenv("DECISIONS_TEST_DATABASE_URL") {
    Ok(url) -> url
    Error(Nil) ->
      panic as "DECISIONS_TEST_DATABASE_URL is unset: run these tests with scripts/test-postgres.sh"
  }
}

/// A name no other test uses, for points, sets, keys and subjects.
pub fn tag(prefix: String) -> String {
  prefix <> "-" <> int.to_string(unique())
}

// -- The runtime -------------------------------------------------------------------

pub type Options {
  Options(
    pool_size: Int,
    /// `False`: nothing delivers jobs.
    consumers: Bool,
    concurrency: Int,
    /// Grind's storage deadline; the attempt lease is four times it.
    deadline: Duration,
  )
}

pub fn options() -> Options {
  Options(
    pool_size: 20,
    consumers: False,
    concurrency: 10,
    deadline: duration.seconds(4),
  )
}

pub fn delivering() -> Options {
  Options(..options(), consumers: True)
}

pub type Env {
  Env(
    jobs: grind.Grind,
    name: process.Name(grind.Message),
    /// The pool, for the package's transactions and reads.
    pool: Pool,
    /// The same pool as a pog connection, for the tests' own statements.
    db: pog.Connection,
    store: Store,
    config: pog.Config,
    schema: String,
  )
}

/// A Grind handle valid before its runtime starts, and a store over it, so
/// desks and their wakers can be built first.
pub fn store() -> #(process.Name(grind.Message), Store) {
  let name = process.new_name("decisions_test_grind")
  #(name, decisions_postgres.new(grind.named(name)))
}

pub fn pool_config(size: Int) -> pog.Config {
  let assert Ok(config) =
    pog.url_config(process.new_name("decisions_test_pool"), url())
  // A checkout waits in line instead of being dropped when every
  // connection is busy.
  config |> pog.pool_size(size) |> pog.queue_target(20_000)
}

/// Start a Grind runtime (which owns the pool) with the workers for these
/// wakers and followers, migrate, run `body`, and stop the runtime.
pub fn run(
  name: process.Name(grind.Message),
  store: Store,
  options: Options,
  wakers: List(Waker),
  followers: List(Follower),
  body: fn(Env) -> a,
) -> a {
  let env = start(name, store, options, wakers, followers, None)
  ensure(fn() { body(env) }, fn() { stop(env) })
}

/// `run` with the package's tables in a new schema of their own, for a
/// test that changes the schema itself.
pub fn run_in_own_schema(
  name: process.Name(grind.Message),
  store: Store,
  body: fn(Env) -> a,
) -> a {
  let tables = "tables_" <> int.to_string(unique())
  let env = start_with(name, store, tables, options(), [], [])
  ensure(fn() { body(env) }, fn() { stop(env) })
}

/// `run` on a pool whose transactions are REPEATABLE READ unless they say
/// otherwise, a host's mistake that the store refuses.
pub fn run_at_repeatable_read(
  name: process.Name(grind.Message),
  store: Store,
  options: Options,
  wakers: List(Waker),
  body: fn(Env) -> a,
) -> a {
  let config =
    pool_config(options.pool_size)
    |> pog.connection_parameter(
      "default_transaction_isolation",
      "repeatable read",
    )
  let env =
    start_in(name, store, config, options, wakers, [], None, None, fn(config) {
      config
    })
  ensure(fn() { body(env) }, fn() { stop(env) })
}

/// `run` with workers of the test's own: `configure` adds them to the
/// Grind configuration before the runtime starts.
pub fn run_configured(
  name: process.Name(grind.Message),
  store: Store,
  options: Options,
  configure: fn(grind.Config) -> grind.Config,
  body: fn(Env) -> a,
) -> a {
  let env =
    start_in(
      name,
      store,
      pool_config(options.pool_size),
      options,
      [],
      [],
      None,
      None,
      configure,
    )
  ensure(fn() { body(env) }, fn() { stop(env) })
}

/// `run` without the cleanup, in a Grind schema that may be reused, for a
/// restart.
pub fn start(
  name: process.Name(grind.Message),
  store: Store,
  options: Options,
  wakers: List(Waker),
  followers: List(Follower),
  schema: Option(String),
) -> Env {
  start_in(
    name,
    store,
    pool_config(options.pool_size),
    options,
    wakers,
    followers,
    schema,
    None,
    fn(config) { config },
  )
}

/// `start` with the package's tables in a schema of their own: the pool's
/// `search_path` names it, and it is created before `migrate` runs.
pub fn start_with(
  name: process.Name(grind.Message),
  store: Store,
  tables: String,
  options: Options,
  wakers: List(Waker),
  followers: List(Follower),
) -> Env {
  let config =
    pool_config(options.pool_size)
    |> pog.connection_parameter("search_path", tables)
  start_in(
    name,
    store,
    config,
    options,
    wakers,
    followers,
    None,
    Some(tables),
    fn(config) { config },
  )
}

fn start_in(
  name: process.Name(grind.Message),
  store: Store,
  config: pog.Config,
  options: Options,
  wakers: List(Waker),
  followers: List(Follower),
  schema: Option(String),
  tables: Option(String),
  configure: fn(grind.Config) -> grind.Config,
) -> Env {
  quiet_pool_shutdown()
  let schema = option.unwrap(schema, "grind_" <> int.to_string(unique()))
  let lease =
    duration.milliseconds(4 * duration.to_milliseconds(options.deadline))
  let configured =
    grind.new(config)
    |> grind.with_schema(schema)
    |> grind.with_statement_deadline(options.deadline)
    |> grind.with_unique_lock_wait(duration.milliseconds(100))
    |> grind.with_worker(
      decisions_postgres.wake_worker(store, wakers)
      |> worker.with_retry_policy(fn(_, _) {
        worker.RetryAfter(duration.milliseconds(50))
      }),
    )
    |> grind.with_worker(
      decisions_postgres.settlement_worker(store, followers)
      |> worker.with_retry_policy(fn(_, _) {
        worker.RetryAfter(duration.milliseconds(50))
      }),
    )
    |> grind.with_queue(
      queue.new(decisions_postgres.default_queue)
      |> queue.with_concurrency(options.concurrency)
      |> queue.with_poll_interval(duration.milliseconds(50))
      |> queue.with_lease(lease)
      |> queue.with_shutdown_grace(duration.seconds(2)),
    )
    |> grind.with_startup_migration
    |> grind.without_pruner
    |> configure
  let configured = case options.consumers {
    True -> configured
    False -> grind.without_consumers(configured)
  }
  let assert Ok(jobs) = grind.start(configured, name)
  let db = grind.connection(jobs)
  case tables {
    Some(tables) -> {
      let assert Ok(_) =
        pog.query("CREATE SCHEMA IF NOT EXISTS \"" <> tables <> "\"")
        |> pog.execute(db)
      Nil
    }
    None -> Nil
  }
  let pool = decisions_postgres.pool(config.pool_name)
  let assert Ok(Nil) = decisions_postgres.migrate(pool)
  let assert Ok(_) =
    pog.query(
      "CREATE TABLE IF NOT EXISTS test_effects (
         point text NOT NULL, occurrence text NOT NULL, key text NOT NULL,
         written_at timestamptz NOT NULL DEFAULT clock_timestamp())",
    )
    |> pog.execute(db)
  Env(jobs:, name:, pool:, db:, store:, config:, schema:)
}

/// The jobs of a worker in this runtime's Grind schema, as
/// `#(state, delivery_count)`, oldest first, without the jobs that report a
/// row set aside.
pub fn jobs(env: Env, worker_id: String) -> List(#(String, Int)) {
  let assert Ok(returned) =
    pog.query(
      "SELECT state, delivery_count FROM \""
      <> env.schema
      <> "\".grind_jobs WHERE worker_id = $1
           AND input->'set_aside' IS NULL ORDER BY id",
    )
    |> pog.parameter(pog.text(worker_id))
    |> pog.returning({
      use state <- decode.field(0, decode.string)
      use count <- decode.field(1, decode.int)
      decode.success(#(state, count))
    })
    |> pog.execute(env.db)
  returned.rows
}

/// Claim `job` for a node that never runs it, with its lease already
/// expired, and let Grind move the attempt to its abandonment outcome.
pub fn expire_lease(env: Env, job: Int) -> Nil {
  let schema = "\"" <> env.schema <> "\""
  let assert Ok(pog.Returned(count: 1, ..)) =
    pog.query("UPDATE " <> schema <> ".grind_jobs
       SET state = 'executing',
           attempt_id = nextval('" <> schema <> ".grind_attempts_id_seq'),
           attempt_epoch = attempt_epoch + 1,
           attempt_owner = 'a node that died',
           lease_expires_at = clock_timestamp() - interval '1 millisecond',
           attempt_count = attempt_count + 1,
           delivery_count = delivery_count + 1
       WHERE id = $1 AND state IN ('queued', 'scheduled', 'retryable')")
    |> pog.parameter(pog.int(job))
    |> pog.execute(env.db)
  let assert Ok(_) = admin.quarantine_expired(env.jobs, limit: 100)
  Nil
}

/// One settlement try for each due job of the store's queue.
pub fn settle_due(env: Env) -> Nil {
  let assert Ok(_) =
    admin.settle_due(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 100,
    )
  Nil
}

/// Make every refused ending due again now. Grind waits a lease before it
/// tries one again, twice as long each time, and no test waits for that.
pub fn retry_endings(env: Env) -> Nil {
  let assert Ok(_) =
    pog.query("UPDATE \"" <> env.schema <> "\".grind_jobs
       SET settle_at = clock_timestamp()
       WHERE state = 'executing' AND attempt_owner IS NULL
         AND settle_at > clock_timestamp()")
    |> pog.execute(env.db)
  Nil
}

/// The counted attempts of a worker's one job, as `jobs` lists them.
pub fn attempts_of(env: Env, worker_id: String) -> Int {
  scalar(env.db, "SELECT attempt_count FROM \"" <> env.schema <> "\".grind_jobs
     WHERE worker_id = $1 AND input->'set_aside' IS NULL", [pog.text(worker_id)], decode.int)
}

/// Every `set_aside` event about `point`, sent to the returned subject
/// until the attachment is detached.
pub fn watch_aside(
  point: String,
) -> #(process.Subject(telemetry.SetAside), sinal.Attachment) {
  let aside = process.new_subject()
  let attachment =
    sinal.observe(telemetry.set_aside(), fn(_, record) {
      case record.point == point {
        True -> process.send(aside, record)
        False -> Nil
      }
    })
  #(aside, attachment)
}

pub fn stop(env: Env) -> Nil {
  let _ = grind.stop(env.jobs)
  Nil
}

// -- Desks -------------------------------------------------------------------------

pub const ana = Subject(kind: "person", id: "ana")

pub fn finance(subject: String) -> Validator {
  Validator(subject:, holds: ["finance"])
}

pub fn ask() -> Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("finance"))
}

pub fn proceed() -> Policy {
  policies.checked(
    version: 1,
    rules: [policy.When(policy.Always, Proceed(sample: Never, hold: None))],
    otherwise: policy.AnyoneHolding("nobody"),
  )
}

pub type Spec {
  Spec(
    name: String,
    policy: Policy,
    hold: Option(Duration),
    validity: Option(Duration),
    superseded_by: List(String),
    /// What the gated tool's executor does.
    execute: fn(Tx, Released(String)) -> Result(Nil, vocabulary.Stop),
  )
}

/// A point that asks finance, with no hold and no validity, whose tool
/// records one effect row per release.
pub fn spec(prefix: String) -> Spec {
  Spec(
    name: tag(prefix),
    policy: ask(),
    hold: None,
    validity: None,
    superseded_by: [],
    execute: record_effect,
  )
}

pub fn desk(store: Store, spec: Spec) -> Desk(String, Ordinary, Tx) {
  desk_over(decisions_postgres.port(store), spec)
}

/// A desk whose outputs are exact numbers, which a float cannot hold
/// (`1e400`); its tool does nothing.
pub fn number_desk(store: Store, spec: Spec) -> Desk(Number, Ordinary, Tx) {
  decisions.desk(
    decisions.point(spec.name, wire.codec(codec.number())),
    drives: fn(_) {
      Gated(name: "number_tool", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(spec.policy) },
    over: decisions_postgres.port(store),
  )
}

/// A number past a float's range, which `gleam/json` refuses on Erlang.
pub fn huge() -> Number {
  let assert Ok(parsed) = number.parse("1e400", number.default_limits())
  parsed
}

/// A proposal of `output` with its own trigger.
pub fn proposal_of(
  output: o,
  trigger trigger: vocabulary.Trigger,
  about subject: Subject,
) -> Proposed(o) {
  propose(
    trigger:,
    about: subject,
    context: Manifest(refs: [], renderer: "test-1"),
    recommending: Recommendation(
      output:,
      by: Rules("test", "1"),
      explanation: RuleFired("test"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

/// A desk over a port a test changed, such as one with a skewed clock.
pub fn desk_over(
  port: store.Port(Tx),
  spec: Spec,
) -> Desk(String, Ordinary, Tx) {
  let point = decisions.point(spec.name, wire.text())
  let point = case spec.hold {
    Some(hold) -> decisions.with_hold(point, hold)
    None -> point
  }
  let point = case spec.validity {
    Some(validity) -> decisions.valid_for(point, validity)
    None -> point
  }
  let point =
    list.fold(spec.superseded_by, point, fn(point, event) {
      decisions.superseded_by(point, event)
    })
  decisions.desk(
    point,
    drives: fn(_) { tool(spec) },
    under: fn(_) { Ok(spec.policy) },
    over: port,
  )
}

fn tool(spec: Spec) -> Gated(String, Tx) {
  Gated(name: "test_tool", guard: fn(_, _) { Ok([]) }, execute: spec.execute)
}

/// The executor of most test points: one row in `test_effects`.
pub fn record_effect(
  tx: Tx,
  released: Released(String),
) -> Result(Nil, vocabulary.Stop) {
  pog.query(
    "INSERT INTO test_effects (occurrence, key, point) VALUES ($1, $2, $3)",
  )
  |> pog.parameter(
    pog.text(decisions.key_to_string(decisions.occurrence_of(released))),
  )
  |> pog.parameter(pog.text(decisions.release_key(released)))
  |> pog.parameter(pog.text(point_of_key(released)))
  |> pog.execute(decisions_postgres.connection(tx))
  |> result.replace(Nil)
  |> result.map_error(fn(error) {
    vocabulary.Refuse(decisions_postgres_describe(error))
  })
}

fn point_of_key(released: Released(String)) -> String {
  // The output text carries the point name in these tests.
  case string.split_once(decisions.output(released), "@") {
    Ok(#(point, _)) -> point
    Error(Nil) -> ""
  }
}

fn decisions_postgres_describe(error: pog.QueryError) -> String {
  string.inspect(error)
}

/// A proposal whose output names the point, so the tool can file its
/// effect under it.
pub fn proposal(point: String, about subject: Subject) -> Proposed(String) {
  propose(
    trigger: Trigger("test", tag("trigger")),
    about: subject,
    context: Manifest(refs: [], renderer: "test-1"),
    recommending: Recommendation(
      output: point <> "@" <> tag("output"),
      by: Rules("test", "1"),
      explanation: RuleFired("test"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

/// A proposal that is `person`'s own act, so they may withdraw it while
/// it is held.
pub fn own_act(
  point: String,
  by person: String,
  about subject: Subject,
) -> Proposed(String) {
  propose(
    trigger: Trigger("test", tag("trigger")),
    about: subject,
    context: Manifest(refs: [], renderer: "test-1"),
    recommending: Recommendation(
      output: point <> "@" <> tag("output"),
      by: Person(person),
      explanation: OwnAct,
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

/// What a follower does in most tests: one row in `test_effects`, filed
/// under `"follow:" <> point`, beside the released tool's own.
pub fn record_followed(
  tx: Tx,
  point: String,
  id: decisions.Key,
) -> Result(Nil, decisions.HandlerFailure) {
  pog.query(
    "INSERT INTO test_effects (point, occurrence, key) VALUES ($1, $2, 'followed')",
  )
  |> pog.parameter(pog.text("follow:" <> point))
  |> pog.parameter(pog.text(decisions.key_to_string(id)))
  |> pog.execute(decisions_postgres.connection(tx))
  |> result.replace(Nil)
  |> result.map_error(fn(_) { decisions.ApplicationFailed("insert failed") })
}

/// How many effect rows a point's tool wrote.
pub fn effects(db: pog.Connection, point: String) -> Int {
  let assert Ok(pog.Returned(rows: [count], ..)) =
    pog.query("SELECT count(*) FROM test_effects WHERE point = $1")
    |> pog.parameter(pog.text(point))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db)
  count
}

/// The effect rows of one occurrence.
pub fn effects_of(db: pog.Connection, occurrence: String) -> Int {
  let assert Ok(pog.Returned(rows: [count], ..)) =
    pog.query("SELECT count(*) FROM test_effects WHERE occurrence = $1")
    |> pog.parameter(pog.text(occurrence))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db)
  count
}

/// I1 to I9 over these desks, counting each point's effect rows.
pub fn check(
  env: Env,
  desks: List(Desk(String, Ordinary, Tx)),
) -> testing.Summary {
  let audits =
    list.map(desks, fn(desk) {
      let point = decisions.name(decisions.point_of(desk))
      testing.audit(desk, effects: fn(tx) {
        Ok(effects(decisions_postgres.connection(tx), point))
      })
    })
  let checked =
    decisions_postgres.transaction_with(env.pool, fn(tx) {
      testing.check(tx, decisions_postgres.inspection(), audits)
      |> result.map_error(decisions_postgres.Own)
    })
  case checked {
    Ok(summary) -> summary
    Error(failed) -> panic as string.inspect(failed)
  }
}

/// Run `body` in a transaction on the pool.
pub fn tx(
  env: Env,
  body: fn(Tx) -> Result(a, decisions.Refusal),
) -> Result(a, decisions_postgres.Failure) {
  decisions_postgres.transaction(env.pool, body)
}

/// Open and decide in one transaction.
pub fn open_and_decide(
  desk: Desk(String, Ordinary, Tx),
  tx: Tx,
  id: String,
  validator: Validator,
  verdict: vocabulary.Verdict(String),
) {
  use card <- result.try(
    decisions.open(
      desk,
      tx,
      occurrence: key_of(id),
      by: validator,
      latest: fn(ref) { ref.revision },
    ),
  )
  decisions.decide(desk, tx, card, verdict)
}

/// Run `work` in `count` processes started at once, and collect their
/// results in any order, waiting at most `within` milliseconds for each.
pub fn race(count: Int, within: Int, work: fn(Int) -> a) -> List(a) {
  let results = process.new_subject()
  let ready = process.new_subject()
  list.each(int_range(count), fn(n) {
    process.spawn(fn() {
      let go = process.new_subject()
      process.send(ready, go)
      let _ = process.receive(go, 60_000)
      process.send(results, work(n))
    })
  })
  let gates =
    list.map(int_range(count), fn(_) {
      let assert Ok(go) = process.receive(ready, 10_000)
      go
    })
  list.each(gates, fn(go) { process.send(go, Nil) })
  list.map(gates, fn(_) {
    let assert Ok(result) = process.receive(results, within)
    result
  })
}

/// 0, 1, ..., count - 1.
pub fn int_range(count: Int) -> List(Int) {
  int.range(from: 0, to: count, with: [], run: fn(acc, n) { [n, ..acc] })
  |> list.reverse
}

/// Wait until `ready` holds, checking every 20 ms, at most `within` ms.
pub fn eventually(within: Int, ready: fn() -> Bool) -> Bool {
  until(monotonic_us() + within * 1000, ready)
}

fn until(deadline_us: Int, ready: fn() -> Bool) -> Bool {
  case ready() {
    True -> True
    False ->
      case monotonic_us() >= deadline_us {
        True -> False
        False -> {
          process.sleep(20)
          until(deadline_us, ready)
        }
      }
  }
}

/// Wait until the store's clock (`port.now`) reaches `at`: the positive
/// observation a test makes before a hold or a deadline is over, instead
/// of sleeping for a guessed time.
pub fn wait_for_store_clock(env: Env, at: timestamp.Timestamp) -> Nil {
  let port = decisions_postgres.port(env.store)
  let assert True =
    eventually(10_000, fn() {
      let assert Ok(now) = within(env, port.now)
      timestamp.compare(now, at) != order.Lt
    })
  Nil
}

/// Wait until every job of `worker_id` has left the pending states
/// (Grind acknowledges a job after the handler's own transaction
/// committed), then return them.
pub fn finished_jobs(env: Env, worker_id: String) -> List(#(String, Int)) {
  let finished = fn(state) {
    state == "succeeded"
    || state == "discarded"
    || state == "cancelled"
    || state == "business_failed"
    || state == "runtime_failed"
  }
  let assert True =
    eventually(10_000, fn() {
      retry_endings(env)
      list.all(jobs(env, worker_id), fn(job) { finished(job.0) })
    })
  jobs(env, worker_id)
}

/// Wait until a transaction waits for a lock that another one holds. A test
/// about two that meet asks it, so that it fails when they do not. The
/// cluster is the test script's own, and its tests run one at a time.
pub fn await_blocked(env: Env) -> Nil {
  let blocked =
    eventually(5000, fn() {
      scalar(
        env.db,
        "SELECT count(*) FROM pg_stat_activity
         WHERE cardinality(pg_blocking_pids(pid)) > 0",
        [],
        decode.int,
      )
      > 0
    })
  assert blocked as "no transaction waited for another"
}

/// Hold the row `id` of `table` locked for `seconds` in one statement on
/// the pool (a `pog.transaction` would itself lose its connection after
/// 5 s), and return once the holder is seen sleeping with the lock.
pub fn hold_row(
  env: Env,
  table: String,
  id: pog.Value,
  seconds seconds: Int,
) -> Nil {
  let tag = tag("hold")
  process.spawn_unlinked(fn() {
    let _ =
      pog.query("SELECT pg_sleep($2)::text /* " <> tag <> " */ FROM (
           SELECT 1 FROM " <> table <> " WHERE id = $1 FOR UPDATE) AS l")
      |> pog.parameter(id)
      |> pog.parameter(pog.int(seconds))
      |> pog.timeout({ seconds + 5 } * 1000)
      |> pog.execute(env.db)
    Nil
  })
  let assert True =
    eventually(5000, fn() {
      scalar(
        env.db,
        "SELECT count(*) FROM pg_stat_activity
         WHERE wait_event = 'PgSleep' AND query LIKE $1",
        [pog.text("%" <> tag <> "%")],
        decode.int,
      )
      == 1
    })
  Nil
}

/// One scalar from a query.
pub fn scalar(
  db: pog.Connection,
  sql: String,
  parameters: List(pog.Value),
  decoder: decode.Decoder(a),
) -> a {
  let query =
    list.fold(parameters, pog.query(sql), fn(query, value) {
      pog.parameter(query, value)
    })
  let assert Ok(pog.Returned(rows: [value], ..)) =
    query |> pog.returning(decode.at([0], decoder)) |> pog.execute(db)
  value
}

/// A lock timeout of `milliseconds`, at least one.
pub fn lock_timeout(milliseconds: Int) -> store.LockTimeout {
  let assert Ok(timeout) = store.lock_timeout(milliseconds:)
  timeout
}

/// The store's clock (`port.now`), read in a transaction of its own.
pub fn now(env: Env) -> timestamp.Timestamp {
  let port = decisions_postgres.port(env.store)
  let assert Ok(now) = within(env, port.now)
  now
}

/// Run `body` in a transaction of its own and return what it returned: a
/// port call or an inspection a test makes outside a verb.
pub fn within(env: Env, body: fn(Tx) -> a) -> a {
  let assert Ok(value) =
    decisions_postgres.transaction(env.pool, fn(tx) { Ok(body(tx)) })
  value
}

/// Run `body`, whose error is the test's own, in a transaction on the
/// pool: commit on `Ok`, roll back on `Error`.
pub fn own(
  env: Env,
  body: fn(Tx) -> Result(a, e),
) -> Result(a, decisions_postgres.Failed(e)) {
  decisions_postgres.transaction_with(env.pool, fn(tx) {
    body(tx) |> result.map_error(decisions_postgres.Own)
  })
}

/// `own` with every failure as text, as `decisions/conformance` wants its
/// adapter's transaction.
pub fn own_as_text(
  env: Env,
  body: fn(Tx) -> Result(a, String),
) -> Result(a, String) {
  case own(env, body) {
    Ok(value) -> Ok(value)
    Error(decisions_postgres.OwnFailed(reason)) -> Error(reason)
    Error(decisions_postgres.LibraryFailed(failure)) ->
      Error(decisions_postgres.describe(failure))
  }
}

/// `decisions.expect`, due within a day; nothing is decided by it.
pub fn expect(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  trigger trigger: vocabulary.Trigger,
  about subject: vocabulary.Subject,
) -> Result(Nil, decisions.Refusal) {
  decisions.expect(
    desk,
    tx,
    key: key_of(key),
    expectation: decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: tries(20),
    ),
  )
  |> result.replace(Nil)
}

/// `decisions.expect` with one deadline that ends the expectation and
/// bounds the decision.
pub fn expect_by(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  trigger trigger: vocabulary.Trigger,
  about subject: vocabulary.Subject,
  by deadline: timestamp.Timestamp,
) -> Result(Nil, decisions.Refusal) {
  decisions.expect(
    desk,
    tx,
    key: key_of(key),
    expectation: decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.At(deadline),
      tries: tries(20),
    )
      |> decisions.decided_by(at: deadline),
  )
  |> result.replace(Nil)
}

/// The key's next try, failed: `attempt`, then `settle` with the failure.
/// A key that is not open answers its standing, and nothing is written.
pub fn fail_next(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  failure failure: model.Failure,
) -> Result(decisions.Standing(o), decisions.Refusal) {
  case decisions.attempt(desk, tx, key: key_of(key)) {
    Ok(decisions.Open(try)) ->
      decisions.settle(desk, tx, attempt: try, with: decisions.Failed(failure))
    other -> other
  }
}

/// The key's next try, taken now and settled later.
pub fn take_try(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
) -> Result(decisions.Attempt, decisions.Refusal) {
  case decisions.attempt(desk, tx, key: key_of(key)) {
    Ok(decisions.Open(try)) -> Ok(try)
    Ok(_) -> Error(decisions.NotAwaiting)
    Error(refusal) -> Error(refusal)
  }
}

/// Recommend under an expected key as one try: `attempt`, then `settle`
/// with `Recommend`; the occurrence, or `EndedBefore(cause)` when the
/// expectation had ended.
pub fn recommend_expected(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  proposal proposal: decisions.Proposal(o),
) -> Result(occurrence.Occurrence(o), decisions.Refusal) {
  let standing = case decisions.attempt(desk, tx, key: key_of(key)) {
    Ok(decisions.Open(try)) ->
      decisions.settle(
        desk,
        tx,
        attempt: try,
        with: decisions.Recommend(proposal),
      )
    other -> other
  }
  case standing {
    Ok(decisions.Recommended(known)) -> Ok(known)
    Ok(decisions.Ended(cause)) -> Error(decisions.EndedBefore(cause))
    Ok(decisions.Open(_)) -> Error(decisions.NotAwaiting)
    Error(refusal) -> Error(refusal)
  }
}

/// A proposal kept with the trigger and the subject its key's expectation
/// names: `recommend` and `recommend_once` expect the key for a day and
/// recommend it in one `decisions.recommend_once`.
pub type Proposed(output) {
  Proposed(
    trigger: vocabulary.Trigger,
    about: Subject,
    proposal: decisions.Proposal(output),
  )
}

pub fn propose(
  trigger trigger: vocabulary.Trigger,
  about about: Subject,
  context context: vocabulary.Manifest,
  recommending recommendation: vocabulary.Recommendation(o),
) -> Proposed(o) {
  Proposed(
    trigger:,
    about:,
    proposal: decisions.proposal(context:, recommending: recommendation),
  )
}

pub fn asked_by(proposed: Proposed(o), requester: String) -> Proposed(o) {
  Proposed(
    ..proposed,
    proposal: decisions.asked_by(proposed.proposal, requester),
  )
}

/// The proposal alone, as `settle` takes it.
pub fn bare(proposed: Proposed(o)) -> decisions.Proposal(o) {
  proposed.proposal
}

/// `decisions.recommend_once` under a fresh key.
pub fn recommend(
  desk: Desk(o, k, Tx),
  tx: Tx,
  proposed: Proposed(o),
) -> Result(occurrence.Occurrence(o), decisions.Refusal) {
  use key <- result.try(decisions.new_key(desk, tx))
  recommend_under(desk, tx, key, proposed)
}

/// `decisions.recommend_once` under `key`.
pub fn recommend_once(
  desk: Desk(o, k, Tx),
  tx: Tx,
  key key: String,
  proposal proposed: Proposed(o),
) -> Result(occurrence.Occurrence(o), decisions.Refusal) {
  recommend_under(desk, tx, key_of(key), proposed)
}

fn recommend_under(
  desk: Desk(o, k, Tx),
  tx: Tx,
  key: decisions.Key,
  proposed: Proposed(o),
) -> Result(occurrence.Occurrence(o), decisions.Refusal) {
  decisions.recommend_once(
    desk,
    tx,
    key:,
    expectation: decisions.expectation(
      trigger: proposed.trigger,
      about: proposed.about,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: tries(20),
    ),
    proposal: proposed.proposal,
  )
  |> result.try(decisions.once_occurrence)
}

/// A key a test names. Crashes on text that is not one: it is set-up.
pub fn key_of(text: String) -> decisions.Key {
  let assert Ok(key) = decisions.key(text) as "a test's key is a key"
  key
}

/// `n` tries, which must be at least one.
pub fn tries(n: Int) -> decisions.Tries {
  let assert Ok(tries) = decisions.tries(n)
  tries
}
