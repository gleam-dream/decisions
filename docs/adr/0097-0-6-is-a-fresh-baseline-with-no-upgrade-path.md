# 0.6 is a fresh baseline with no upgrade path

<a id="adr-0097"></a>

Recorded on 2026-12-09. Supersedes [ADR-0096](0096-postgres-fences-the-previous-release-at-migration-5.md#adr-0096), and the parts of [ADR-0090](0090-reads-and-examples-hold-their-invariants-by-type.md#adr-0090), [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092), [ADR-0093](0093-an-expectation-has-two-deadlines.md#adr-0093) and [ADR-0095](0095-the-old-expectation-verbs-are-removed-and-the-call-scope-helper-is-named.md#adr-0095) that read records an earlier release wrote.

## Decision

- **The libraries carry no code for upgrading from an earlier release.** Each consumer moves itself: it drains its queues, lets open records settle or expire, stops the old nodes, keeps the old data for history, and starts 0.6 on a fresh store.
- **decisions_postgres ships one baseline migration**, version 1, which creates the 0.6 schema whole on an empty one: the head holds every field of `store.Head`, and the functions keep their plain names. The database enforces the record's shape: entries numbered without a repeat or a gap, never changed or removed, at most one release, only the core's entry kinds and head statuses, a due time on a pending head, no negative attempt count, an ending exactly on an expired head and a last failure exactly on a head with failed attempts. In the core the ending is part of the status, `store.Expired(ending)`, and the failed attempts and the last one's cause are one value, `store.Head.failures: Option(store.Failures)`, so a head that breaks either rule cannot be built; the stores read a status back only with its ending (`store.status_of`), and failures only as a count of at least one with its cause or neither. Its version table is `decisions_postgres_migrations`, a name 0.5 never used, so a 0.5 schema first on the `search_path` fails the baseline on its existing tables instead of passing for a 0.6 one. A schema earlier on the path is where the baseline writes, so the consumer keeps the old schema off the path entirely, as the migration guide at tag `v0.8.0` says. It does not read an entry's payload: the core writes it from its own types and checks it when it reads it back. The write does not test an application's output codec against itself: a `wire.plain` encoder can write an output its own decoder refuses, and the record then reads back `Unreadable`. There is no fence, no backfill and no bound for old records.
- **The core reads only what 0.6 writes.** An `expected` entry always holds `recommend_by`, and `decide_by` when the expectation gives one, each in its own member; `valid_until` is not read. A record that has not begun begins with its expectation, so `Pending.recommend_by` and `attempt_due` are a `Timestamp`, and a pending head always has a due time. Reads decode strictly, as every 0.6 store writes them.

## Why

- Every compatibility path was code that only an upgrade exercised, and each kept a state the 0.6 model forbids: a record not begun with no deadline, failed attempts with no expectation, a head with an unknown ending, one read with two contents. Removing the paths removes the states.
- A drained queue loses nothing an application needs: the old schema or its dump keeps the history, and the occurrences still open at the switch settle or expire on 0.5 first.

## Verification

- **The shipped SQL is the statements `migrate` runs, and the baseline holds every status and entry kind**: `integrations/decisions_postgres/test/decisions_postgres/migrations_test.gleam`.
- **The baseline refuses a pending head without a due time, a head with negative attempts, an ending that does not match the status, and a last failure that does not match the attempts**: `integrations/decisions_postgres/test/decisions_postgres/constraints_test.gleam`.
- **A 0.5 schema first on the path fails the migration**: `migrations_test`.
- **A record whose first entry is a failed attempt or an ending does not fold**: `test/endings_test.gleam`. A record that `recommend` starts with its recommendation still folds.
- **An `expected` entry without `recommend_by`, or with `valid_until` in its place, does not decode**: `test/stored_expectation_test.gleam`.
- **A pending head keeps its due time**: the conformance suite (`decisions/conformance`), run against both stores.

## Alternatives

- **Keep reading 0.5 records, as ADR-0096 planned.** Rejected: it keeps the states above in the model, and a fence, a backfill and a bound in the PostgreSQL store, for one upgrade.

## Consequences

- No rolling upgrade from 0.5 and no in-place migration of a 0.5 schema. A migration that finds a 0.5 schema on its path fails and changes nothing: migrate a fresh one.
- decisions_otp's store is in memory, so a node restarted on 0.6 starts empty.
