# decisions_postgres

[![CI](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

> decisions_postgres 0.9.1 also accepts Grind 0.4; nothing else changed.
>
> **Breaking:** decisions_postgres 0.9.0 requires decisions 0.8 and
> json_blueprint 4. Its own API and its schema are unchanged from 0.8.0, so
> a 0.8.0 deployment upgrades in place. From 0.7.0, `trigger.submit` takes
> `job:` in place of `payload:`, and `trigger.worker` takes `observe:`. See the
> [migration guide](https://github.com/gleam-dream/decisions/blob/main/docs/MIGRATION.md#migrating-to-decisions-07).

The PostgreSQL store for [`decisions`](https://github.com/gleam-dream/decisions/blob/main/README.md): the storage port over
the application's own transactions, the migrations that create its tables, the
Grind workers that deliver wake-ups and settlement notices, `NOTIFY` on every
append, and queue queries that never decode an entry. The detailed contract is
the module documentation of `decisions_postgres`, `decisions_postgres/queue`,
`decisions_postgres/live` and `decisions_postgres/telemetry`, and the storage
and runtime contexts of the [design layer](https://github.com/gleam-dream/decisions/blob/main/docs/design/design-layer.pdf).

## Install

`decisions_postgres` is released by Git tag of this repository, not on Hex.
The `pog` and `pgo` ranges must equal Grind's.

```toml
[dependencies]
decisions = ">= 0.8.0 and < 0.9.0"
decisions_postgres = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_postgres-v0.9.1", path = "integrations/decisions_postgres" }
grind = ">= 0.3.0 and < 0.5.0"
pog = ">= 4.1.0 and < 4.2.0"
pgo = ">= 0.20.0 and < 0.21.0"
```

## Wire it

The application owns the pool and the Grind runtime. The package reaches the
pool by its name: `decisions_postgres.pool(config.pool_name)`, with the
`pog.Config` the application (or its Grind runtime) starts the pool from. In
this order:

1. Run `migrate(db)` at deploy time with a role that may own DDL, or apply the
   SQL in `priv/migrations` with the application's tool, before any worker
   polls. Choose one migration owner per schema. Grind's own schema is
   Grind's to migrate, and must be at version 15 or later (Grind 0.3):
   `grind.migrate`, `grind.with_startup_migration`, or Grind's migration
   files in the application's tool.
2. Build a store with `decisions_postgres.new(grind.named(name))`; the handle
   is valid before Grind runs. Add `following(point)` for each point whose
   settlements have a follower; without it a settlement is recorded and
   nothing is delivered. `with_name` names the store in its telemetry
   (`source`); `with_wake_attempts`, `with_settlement_attempts` and
   `with_snooze_limit` bound retries; `with_clock_offset` is for tests.
3. Build each desk over `decisions_postgres.port(store)`.
4. Put `wake_worker(store, [decisions.waker(desk), ..])`, with the waker of
   every point that has holds, validity or escalation steps, and
   `settlement_worker` with the follower of every followed point on Grind's
   configuration (`grind.with_worker`). Workers must be registered before
   Grind starts.
5. Start Grind in the application's supervision tree.
6. Run `sweep(store, db)`, so that every pending wake-up and every
   undelivered notice of a followed point has a job.
7. Run each verb through `transaction`, `transaction_with` (a body that also
   fails with the application's own error), `decide` (or `decide_with`, for
   a bundle's verdict), or `refusing` (the same
   transaction in the shape of a verb, for `decisions.work`'s `in:`). They take the pool and
   hand the body a `Tx`, the only value the port accepts: a verb never runs
   outside a transaction, and no helper can be handed a transaction, so none
   commits one early. A helper called inside another's body with the pool
   runs a separate transaction on another connection, which commits by
   itself.
   The application's own statements in that transaction run on
   `connection(tx)`. The transaction runs at `READ COMMITTED`, the PostgreSQL
   default; the port refuses another level with `Conflict`. To admit a trigger, call `decisions.happened` and then
   `decisions.expect` in the transaction that receives it: `happened` takes
   the subject's lock, so two admissions about one subject run one after the
   other and the second supersedes the first's expectation. In the other
   order PostgreSQL detects the deadlock between two admissions and one ends
   `Contended`.

`test/wiring/postgres_wiring.gleam` holds this order as compiled code
(region `postgres-wiring`), and `wiring_test` runs it.

The tables are named without a schema and resolved through the connection's
`search_path`. An occurrence id and a point name are at most 255 bytes
(`decisions/key.max_bytes`); a longer point name is refused with `Conflict`.
A record's key is a `decisions.Key`, which already holds no more than that
and no NUL, and every row of `decisions_postgres/queue` and every live change
names its record by one.

### Lock waits and pog's 5-second checkout

`pog.transaction` (pog 4.1) checks a connection out of the pool for at most 5
seconds and offers no other value: a transaction still open then loses its
connection, which reaches the caller as `Unavailable` (outcome unknown).
`transaction`, `transaction_with`, `decide`, `decide_with`, `refusing` and the workers use
it. So that a long wait for a contended occurrence ends as `Contended`
(nothing written, safe to retry) instead, the port's `load` sets the
transaction's `lock_timeout` to 4 seconds before it locks
(`with_lock_timeout(store, Some(timeout))` changes it, with a
`decisions/store.LockTimeout` of at least one millisecond, so PostgreSQL's
`0`, "wait for ever", cannot be sent; `None` leaves the connection's own
setting). It is set with `SET LOCAL` semantics, so it
applies to the rest of the caller's transaction too, and it overrides a
`lock_timeout` the caller set earlier in that transaction; pass `None` to keep
the caller's. A transaction that does more than wait can still reach the 5
second limit.

### Roles and grants

The append-only rule, the one-release index and the other constraints hold
against every role that does not own the tables; the owner can disable a
trigger or drop a constraint. Run the application as a role that does not own
them, with these grants (the suite runs verbs as such a role and checks that
it cannot rewrite or unprotect an entry):

```sql
GRANT SELECT, INSERT, UPDATE, DELETE
  ON decisions_occurrences, decisions_awaiting, decisions_wakes, decisions_settled
  TO app_role;
GRANT SELECT, INSERT ON decisions_entries TO app_role;
```

The functions `decisions_load`, `decisions_append`, `decisions_at` and
`decisions_ms` are executable by every role unless the schema's owner revoked
that from `PUBLIC`.

## What the database guarantees

| Guarantee                                                     | Mechanism                                                                                                                          |
| ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| Two deliveries of one trigger admit one occurrence            | `decisions_load` locks the head row, or takes an advisory lock on an id that has no row yet (the absence lock), then reads entries |
| A tool that writes and then refuses or raises leaves nothing  | `atomically` is a savepoint                                                                                                        |
| At most one release per occurrence                            | Unique index `decisions_entries_one_release`                                                                                       |
| Entries are never changed and follow each other without a gap | Trigger `decisions_entries_append_only`; foreign key `decisions_entries_no_gap`                                                    |
| One settlement notice per occurrence                          | Unique constraint `decisions_settled_once`                                                                                         |
| The store clock                                               | `clock_timestamp()` at the moment of the call, never `now()`, truncated to the millisecond                                         |

The port reports an integrity violation (SQLSTATE class 23) as `Conflict`; a
deadlock, a serialization failure, a lock wait that timed out, a statement the
server cancelled (`57014`), a statement in a transaction an earlier statement
aborted (`25P02`) and a pool with no connection to give, none of which wrote
anything, as `Contended`; and every other failure as `Unavailable`. A clock
read that fails returns its error; no other clock stands in. A settlement
delivery that finds its notice held by another delivery snoozes instead of
waiting for it. `transaction`,
`decide` and `decide_with` return `Refused(refusal)`, `RefusedUnrecorded(refusal, detail)` when
the second transaction that keeps a refused verdict on the record failed,
`Conflict`, `Contended` or `Unavailable`; in every case the transaction rolled
back.

## Delivery

One delivery is one transaction. A wake-up job acts only while its row in
`decisions_wakes` is pending, so a cancelled or delivered wake-up does nothing
when its job arrives; a wake-up that came early is snoozed to the time the
waker names. A settlement job runs the follower and marks the notice delivered
in one transaction, so the follower's database writes happen once per notice;
a follower is `#(point name, fn(connection, occurrence id) -> Result(Nil,
decisions.HandlerFailure))`. Every notice reaches it, including one for a
record that ended before it began; reading with `decisions.read_record` gives
the same `Begun` or `NotBegun` the OTP runtime hands its followers, while
`decisions.read` refuses a record not begun.

Both workers act on `decisions.handling(failure)` alone (a wake-up's
refusal as `DeskRefused`, a waker or follower that raises as an application
failure):

- `Redeliver` (a contended or unavailable store) snoozes the job for 2
  seconds, which uses no attempt. After `with_snooze_limit` such deliveries
  without an outcome (1 000 unless set; an early wake-up counts too) the
  wake-up or notice is set aside.
- `Backoff` (an application's own failure, a conflict, an unreadable policy,
  a failed consult, a tool that answered `Unsure`) is counted and retried
  after Grind's backoff (15 seconds doubling, unless the registered worker
  sets a retry policy); after the last attempt (`with_wake_attempts`,
  `with_settlement_attempts`, 20 each unless set) it is set aside.
- `SetAside` (an unreadable record, an unpublishable policy, undeclared
  facts, an output that does not encode, a key another point holds) sets it
  aside at once.
- `Drop` finishes the job.

Setting aside emits `telemetry.set_aside`; no job is dropped silently. An
early wake-up is snoozed by the time left on the store's clock. `sweep(store,
db)` gives a job to every pending wake-up and undelivered notice of a followed
point that has none (run it at start). `deliver_due` and `deliver_notices`
deliver what is due now through the same code paths, for tests with a clock
offset and for an operator; both are safe beside the workers.

### Abandoned deliveries

A delivery whose node dies, or that hangs past its lease, is replayed by Grind
up to 10 times. After that Grind holds the job uncertain and runs the
settlement each worker declares with `worker.with_settlement`. That is Grind's
word for deciding what becomes of an abandoned job; it is unrelated to a
decision's settlement and the settlement notice the `settlement_worker`
delivers. The declared settlement reads the job's row in Grind's transaction:

- Row no longer pending: the job ends succeeded, "nothing pending".
- Row pending, a cancellation of the job requested: the job ends failed and
  the row stays pending, for `sweep` to give a new job. The row, not the Grind
  job, is the authority: stop the work through the record (its desk, or
  `set_aside`), not by cancelling its Grind job.
- Row pending: the delivery is replayed, at most `authorized_replay_limit` (3)
  times per job. Delivery is idempotent, so this is safe.
- Past that bound: the row is set aside with the reason, in the same
  transaction, and the job ends failed with it. This one setting aside emits
  no `telemetry.set_aside`: the settlement may run more than once and keeps to
  database work. Grind reports the committed settlement as
  `[grind, job, resolved]` and keeps the reason on the job.

`sweep` leaves a job held uncertain whose settlement is still due, and gives a
new job to a row whose job is held uncertain with no settlement to come (left
for a person). `Swept.left_uncertain` lists those Grind jobs; resolve each in
Grind with any decision, since a replay finds its row taken.

An application's own worker settles its abandoned jobs the same way with
`decisions_postgres.with_settlement`, in place of `worker.with_settlement`.
Its `settle` receives Grind's settlement transaction as a `Tx`, so a verb
such as `decisions.report`, the application's own writes, a follow-up
`grind.submit_in` and Grind's decision commit together, or none of them does.

## Triggers

`decisions_postgres/trigger` admits and works triggers on Grind, so every
trigger worked has an expectation and every expectation has its end:

```gleam
let triggers = trigger.new(grind.named(name)) // trigger.with_attempts(n)

// Where the trigger arrives, in the transaction that learnt of it: expect
// the key and admit its job, once. The job's id and correlation are
// optional.
trigger.submit(triggers, tx, desk, key:, expectation:, job: trigger.job(payload)
  |> trigger.with_job_id("refund:" <> order_id)
  |> trigger.with_correlation(correlation))

// On every node that works the point's triggers, before Grind starts:
grind.with_worker(config, trigger.worker(triggers, desk:, try: fn(submitted) {
  fn(attempt) { decisions.Recommend(..) } // or Failed, GaveUp, Abandon
}, observe: trigger.unobserved))
```

`trigger.job(payload)` is the job `submit` admits; `with_job_id` gives it
Grind's job id (`job.with_id`), so the application can find the job again
or reconcile a submit whose reply was lost, and `with_correlation` the
correlation the job carries into its worker's context and Grind's events.
A submit Grind refuses for good, as given (an empty id, an id already used
for another job, a control character, a payload it cannot store) or as
configured (a connection that is not a `READ COMMITTED` transaction of the
triggers' database), is refused `JobRefused(reason)`, and nothing commits.

`observe` is handed what `decisions.work` answered for each delivery, with
the job's Grind context and its `Submitted`, after `work`'s transactions
committed: `Made(attempt:, occurrence:)` when this delivery wrote the key's
live recommendation, `Tried(attempt:, outcome:, standing:)` for any other
try it ran, `Untried(standing:)` when it ran none. An application emits its
own events there:

```gleam
trigger.worker(triggers, desk:, try:, observe: fn(context, submitted, worked) {
  case worked {
    decisions.Made(occurrence:, ..) ->
      emit_recommended(occurrence, worker.correlation(context))
    decisions.Tried(attempt:, outcome: decisions.Failed(failure), ..) ->
      emit_attempt_failed(decisions.attempt_number(attempt), failure)
    _ -> Nil
  }
})
```

The observer is best-effort and never changes the job. One that raises is
caught, its raise is added to the job's reason, and the job responds as
the record says. A delivery `work` refused is not observed. An answer
usually reaches the observer once; it may reach it not at all (the
observer raised, the node died between the settlement's commit and the
observer, the settlement's reply was lost and the next delivery finds the
key settled, `Untried`), and a `Tried` may reach it twice, when two
deliveries held one try number (a lease that expired while its try still
ran). A `Made` never reaches it twice: one settlement writes a key's
recommendation. An event that must not be lost belongs in the point's
settlement follower, which every notice reaches in the transaction that
marks it delivered.

The worker runs `decisions.work` for each job, with its transactions on
Grind's pool. A key recommended or ended ends the job succeeded. A try that
failed is delivered again without counting, after `with_backoff`'s wait
for the failures so far (`trigger.default_backoff` unless set: one second
after the first failure and doubled after each, at most 64), until the
expectation's tries give the key up. A try that raised is a counted attempt, retried
after `with_attempt_backoff`'s wait for the attempt that failed (Grind's
default retry delay unless set; set it here, not with
`worker.with_retry_policy`); on the last (`with_attempts`, 20 unless set) the key is
abandoned with `decisions.abandon` (`"set aside: " <> reason`) and the job
ends failed, so the
expectation ends now, with its notice. A refusal is acted on by
`decisions.handling`, as the other workers do: `Redeliver` waits
`with_redeliver_after` (2 seconds unless set) without counting; `SetAside`
abandons the key too. A job delivered again without an outcome `with_snooze_limit` times
(1 000 unless set) abandons the key the same way, its reason naming the
last delivery's own (`"delivered again 1000 times without an outcome; the
last: " <> reason`), and is discarded, so it
never ends on Grind's own snooze limit with the key still open; an abandon
the store refuses there is a counted failure instead, retried until it
commits or the attempts run out, after which the key lapses at its
`recommend_by`. `submit`
refuses an expectation whose tries exceed that limit by more than one (the
last try's failure ends the key without a snooze),
`TriesAboveSnoozeLimit(tries:, limit:)`, for a key newly expected (a repeat
answers where the key stands), and nothing commits once the transaction
rolls back, so failed tries alone never abandon a key: they may reach the
limit, but the last try's failure ends the key given up without a snooze.
Redeliveries for a contended or unavailable store share the limit, and can
bring a key to it before its tries give up. The next delivery still runs
its try; if that try fails with tries left, the job would be snoozed again,
so the key ends abandoned, not given up, and its remaining tries never run. Leave the limit headroom above the tries for the
contention you expect. `submit` answers a desk refusal as
`Refused(refusal)`. A delivery whose lease keeps expiring is replayed `with_lease_replays`
times (10 unless set), and then Grind's settlement abandons the key in
Grind's own transaction.

`submit`'s refusal is its own type, so a transaction that also writes the
application's rows runs it in `transaction_with`: a desk refusal is the
library's (`Desk`), the snooze-limit and job refusals the application's
(`Own`), and either rolls everything back. `trigger.describe_refusal`
puts any of them in words.

```gleam
decisions_postgres.transaction_with(pool, fn(tx) {
  use standing <- result.try(
    trigger.submit(triggers, tx, desk, key:, expectation:, job: trigger.job(payload))
    |> result.map_error(fn(refusal) {
      case refusal {
        trigger.Refused(refusal) -> decisions_postgres.Desk(refusal)
        trigger.TriesAboveSnoozeLimit(..) | trigger.JobRefused(..) ->
          decisions_postgres.Own(refusal)
      }
    }),
  )
  // The application's own rows, on decisions_postgres.connection(tx).
  Ok(standing)
})
// Error(OwnFailed(TriesAboveSnoozeLimit(tries:, limit:))): nothing committed.
```

## Upgrading to 0.8.0

- Take decisions 0.7 (`decisions = ">= 0.7.0 and < 0.8.0"`) and follow its
  part of the [migration guide](https://github.com/gleam-dream/decisions/blob/main/docs/MIGRATION.md#migrating-to-decisions-07), which
  gives each API change with before and after code.
- 0.8.0 adds no migration. Its schema is 0.7.0's baseline, version 1, so a
  0.7.0 deployment upgrades in place: start the 0.8.0 nodes on the same
  schema, with nothing to `migrate`.
- From 0.6.0 or earlier there is no upgrade path: drain the old queues,
  stop the old nodes, keep the old schema or a dump for history, `migrate`
  a fresh schema and start the 0.8.0 nodes, as the
  [0.6 guide](https://github.com/gleam-dream/decisions/blob/main/docs/MIGRATION.md#upgrading-a-fresh-start-no-upgrade-path) describes.

## Pending records

A record is `pending` when a trigger was expected (`decisions.expect`) and
nothing was recommended yet. It is never in a validator's queue
(`page`, `page_at`); `queue.counts` reports it under `"pending"`, and
`queue.pending(db, point:, limit:, after:)` lists the records still
expected, the oldest first, with the time each began (`arrived`).
`queue.expectations(db, point:, limit:, after:)` lists the same records by
deadline, the soonest first, each with its key, subject, trigger,
`recommend_by`, failed attempts and last failure, from the head alone. The
port's
`waiting` returns pending, recommended, awaiting and held records, so a newer
event supersedes each of them.

## Live hints

`decisions_postgres/live` sends a `Change` for every committed append to the
processes subscribed to everything, a point, or an occurrence. "The two
adapters compared" below sets this beside `decisions_otp/live`.

- `subscribe` is acknowledged and returns the listener's process: monitor it
  to learn that the listener went away, then subscribe again.
- Hints are lost while the listener's connection is down. It checks its
  connection every 500 ms and opens a new one when the server closed it; it
  does not report the gap. A client that must not miss a change polls
  `queue.positions(db, ids)` for the occurrences it holds and reads again any
  whose last sequence number moved.
- Nothing bounds a subscriber's mailbox.

## The two adapters compared

The two packages share the classification; their timing, live notifications,
setting aside and paging differ.

| Concern            | `decisions_otp`                                                                                                                                     | `decisions_postgres`                                                                                                             |
| ------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| Classification     | `decisions.handling`, 20 attempts by default                                                                                                        | `decisions.handling`, 20 attempts by default                                                                                     |
| `Redeliver`        | Delivered again two looks later (about two `poll`s), not counted; the jobs behind it go on                                                          | Snoozed for 2 seconds, which uses no attempt; set aside after `with_snooze_limit` snoozes (1 000 unless set)                     |
| `Backoff`          | Waits `store.Config.retry_backoff`, doubled after each failure, at most 64 times                                                                    | Retried after Grind's backoff (15 seconds doubling, unless the registered worker sets a retry policy)                            |
| Live notifications | Topics for one occurrence, one point, one decision set's queue and one point's review queue; a subscriber that falls behind is sent `Missed(count)` | Everything, one point, or one occurrence; no `Missed`; `subscribe` is acknowledged and returns the listener's process to monitor |
| Setting aside      | Acts on a job of the backlog (a wake-up, a notice or a trigger)                                                                                     | `set_aside` acts on an occurrence; the workers set aside a wake-up row or a notice row                                           |
| `occurrences_of`   | Commit order                                                                                                                                        | Id order                                                                                                                         |
| `settled_since`    | Commit order                                                                                                                                        | Order of the admitting transactions, never passing one still running                                                             |
| Restart            | In the VM only: `restart` keeps every acknowledged commit; a stopped owner loses everything                                                         | Durable in the database                                                                                                          |

## The schema

| Object                                                                                                                               | Holds                                                                                                                                                                                                                        | Serves                                                                       |
| ------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| `decisions_occurrences`                                                                                                              | The head of each occurrence: point, subject, status (check `decisions_occurrences_status`), the sets it waits in, who approved, who may not decide, due and arrival times, review flag, last sequence number, set-aside mark | `load`'s row lock; inspection                                                |
| `decisions_occurrences_waiting (point, subject_kind, subject_id, id) WHERE status IN ('pending', 'recommended', 'awaiting', 'held')` |                                                                                                                                                                                                                              | The port's `waiting`, in id order                                            |
| `decisions_occurrences_subject (subject_kind, subject_id, arrived DESC, id DESC)`                                                    |                                                                                                                                                                                                                              | `queue.about`                                                                |
| `decisions_occurrences_status (point, status)`                                                                                       |                                                                                                                                                                                                                              | `queue.counts`                                                               |
| `decisions_occurrences_review (point, arrived, id) WHERE review_pending`                                                             |                                                                                                                                                                                                                              | `queue.review_queue`                                                         |
| `decisions_occurrences_review_all (arrived, id) WHERE review_pending`                                                                |                                                                                                                                                                                                                              | `queue.review_queue_all`                                                     |
| `decisions_occurrences_point (point, id)`                                                                                            |                                                                                                                                                                                                                              | `queue.occurrences_of`                                                       |
| `decisions_occurrences_pending (point, arrived, id) WHERE status = 'pending'`                                                        |                                                                                                                                                                                                                              | `queue.pending`: the triggers still expected, oldest first                   |
| `decisions_occurrences_expectations (point, coalesce(due, 'infinity'), id) WHERE status = 'pending'`                                 |                                                                                                                                                                                                                              | `queue.pending`: the triggers still expected, oldest first                   |
| `decisions_occurrences_set_aside (set_aside_at, id) WHERE set_aside_at IS NOT NULL`                                                  |                                                                                                                                                                                                                              | `queue.set_aside`                                                            |
| `decisions_entries`                                                                                                                  | The append-only record: `(occurrence_id, seq)` primary key, `at`, `kind` (check `decisions_entries_kind`), the event's JSON text                                                                                             | `load`                                                                       |
| `decisions_entries_no_gap`                                                                                                           | Foreign key from entry `n` to entry `n - 1`                                                                                                                                                                                  | Refuses a gap                                                                |
| `decisions_entries_one_release`                                                                                                      | Unique index on released entries                                                                                                                                                                                             | Refuses a second release                                                     |
| `decisions_entries_append_only`                                                                                                      | Statement trigger                                                                                                                                                                                                            | Refuses `UPDATE`, `DELETE`, `TRUNCATE` of entries                            |
| `decisions_awaiting`                                                                                                                 | One row per decision set an occurrence waits in, with its due time (`infinity` when none), arrival and who may not decide it                                                                                                 |                                                                              |
| `decisions_awaiting_queue (set_name, due_order, arrived, occurrence_id)`                                                             |                                                                                                                                                                                                                              | `queue.page`                                                                 |
| `decisions_awaiting_point_queue (set_name, point, due_order, arrived, occurrence_id)`                                                |                                                                                                                                                                                                                              | `queue.page_at`                                                              |
| `decisions_wakes`                                                                                                                    | One row per pending wake-up; a delivered one is removed, a poisoned one set aside                                                                                                                                            | The wake-up worker; `decisions_wakes_pending` keeps one pending row per time |
| `decisions_settled`                                                                                                                  | One settlement notice per occurrence (`decisions_settled_once`), delivered or set aside                                                                                                                                      | The settlement worker                                                        |
| `decisions_settled_point (point, admitted_xid, id)`                                                                                  |                                                                                                                                                                                                                              | `queue.settled_since`                                                        |
| `decisions_load(id)`, `decisions_append(...)`                                                                                        | The port's two hot statements, one round trip each                                                                                                                                                                           |                                                                              |
| `decisions_at(ms)`, `decisions_ms(at)`                                                                                               | Time as Unix milliseconds on the wire                                                                                                                                                                                        | Every query                                                                  |

## Tests

From the repository root, in the dev shell:

```sh
nix develop path:/code/gleam-dream/decisions --no-update-lock-file --command bash scripts/test-postgres.sh
```

The script starts a throwaway PostgreSQL 16 cluster, sets
`DECISIONS_TEST_DATABASE_URL`, runs `gleam test` here and removes the cluster.
Plain `gleam test` fails without that URL.

The suite also runs the shared race and crash scenarios of
`decisions_otp/stress` (a dev-dependency) against PostgreSQL, through a
`Target` in `test/stress_target.gleam`. Production delivery of wake-ups and
settlement notices is Grind's (`wake_worker`, `settlement_worker`); the
`Backlog` in that test module, and its test-only trigger table, exist only so
that the shared scenarios can drive `decisions_otp/runtime` over these
tables. Where a scenario restarts the store, the target stops the
runtime and its pool and opens a new pool over the same schema; it does not
restart PostgreSQL. The scenarios at their default load:

```sh
nix develop path:/code/gleam-dream/decisions --no-update-lock-file --command bash scripts/test-postgres.sh stress
```

The scale run is the same script with one argument:

```sh
nix develop path:/code/gleam-dream/decisions --no-update-lock-file --command bash scripts/test-postgres.sh scale
```

## Numbers

From the scale run (`scripts/test-postgres.sh scale`) of 2026-11-16 on an Apple
M2 Max (12 cores, 32 GB) with a load average of 3 to 4, OTP 29 and PostgreSQL
16.15 on the same machine, in the script's throwaway cluster (`fsync` and
`synchronous_commit` off), with one pool of 24 connections shared by the
workers and Grind. The run is observational and gates nothing;
`docs/BENCHMARKS.md` keeps the full table.

| Load                                                                 | Result                                                      |
| -------------------------------------------------------------------- | ----------------------------------------------------------- |
| H1: 10 000 recommendations the policy proceeds, 1 / 4 / 16 processes | 1 548 / 4 402 / 7 152 per second                            |
| H1 at 16 processes without the savepoint                             | 10 074 per second                                           |
| H2: queue page of 50 from 10 000 waiting                             | median 0.42 ms, p95 0.85 ms                                 |
| H2: open and decide 10 000, 16 validators                            | 4 424 per second; median 3.58 ms, p95 4.18 ms               |
| H3: read an occurrence of 10 / 100 / 1 000 entries                   | median 0.34 / 1.0 / 7.67 ms                                 |
| H4: 1 000 waiting about one subject superseded                       | 392 ms, one transaction                                     |
| H5: 5 000 holds ending in one millisecond, released through Grind    | 5.8 s, 867 per second                                       |
| H6: read 10 000 records for replay, 1 / 16 processes                 | 2 084 / 435 ms                                              |
| NOTIFY, from the start of the appending transaction                  | median 0.36 ms; it arrives before the writer's call returns |

### Why admission at one connection is slower than the prototype

The prototype admitted 2 400 recommendations per second at one connection
(median 0.39 ms per call); this package admits about 1 550 (median 0.63 ms).
The scale run measures each suspected cost by removing it, from one process:

| Variant                                                    | Per second | Median per call |
| ---------------------------------------------------------- | ---------- | --------------- |
| As shipped, with Grind's consumers on the pool (H1)        | 1 548      | 0.63 ms         |
| As shipped, no Grind consumers on the pool                 | 1 565      | 0.62 ms         |
| and the node's clock instead of a query for the database's | 1 800      | 0.55 ms         |
| and no savepoint around the gated tool                     | 2 476      | 0.40 ms         |
| and no gap-check foreign key                               | 2 516      | 0.39 ms         |

- **The savepoint is the largest part** (about 0.15 ms a call, two round
  trips). It is part of the port's contract: a tool that writes and then
  refuses must leave nothing.
- **The store's clock is a query** (`clock_timestamp()`, median 0.06 ms on its
  own, about 0.07 ms a call in admission). The prototype read the node's
  clock, which the store contract no longer allows.
- **The gap-check foreign key** costs about 0.01 ms a call, within the noise.
- **Grind's consumers on the shared pool** cost nothing measurable.
- With all three removed a call takes 0.39 ms, the prototype's figure; in this
  capture nothing else remains to attribute.
