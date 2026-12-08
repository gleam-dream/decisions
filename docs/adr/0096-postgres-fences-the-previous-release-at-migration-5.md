# PostgreSQL fences the previous release at migration 5, then backfills and bounds

<a id="adr-0096"></a>

Recorded on 2026-12-08. Builds on [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092), [ADR-0093](0093-an-expectation-has-two-deadlines.md#adr-0093) and [ADR-0095](0095-the-old-expectation-verbs-are-removed-and-the-call-scope-helper-is-named.md#adr-0095).

## Decision

- **The fence is migration 5 itself.** It adds the head's `ended`, `attempts` and `last_failure`, renames version 1's `decisions_load` to `decisions_load_v5`, and adds `decisions_append_v5`, the append of eighteen arguments; this release calls only the two `_v5` functions. The old `decisions_load` and the old fifteen-argument `decisions_append` become stubs that raise SQLSTATE 55000 (`object_not_in_prerequisite_state`) naming the upgrade to decisions 0.6. From the migration's commit, a node of the previous release can neither read nor write; its jobs fail and are retried until a node of this release takes them.
- **Every head written after migration 5 is whole.** The three columns are nullable with no default, so `attempts IS NULL` marks exactly the heads written before it; no rewrite of the old append keeps a previous-release node writing heads that miss them.
- **Migration 5 has no way down.** Its `down` refuses with an error saying decisions 0.6 has no rollback to 0.5. It is the one migration that cannot be undone.
- **A node of this release on an unmigrated schema asks for `migrate`.** The store maps PostgreSQL's undefined-function error (42883) on a `_v5` function to `Conflict`, whose detail says to run `decisions_postgres.migrate`.
- **`backfill_heads(store, db, batch:)` fills the heads written before migration 5** from their entries: caller-sized batches, one transaction each, each record locked as a verb locks it; only the three columns change, and only where `attempts` is still `NULL`. It returns how many it filled, and is safe to run again and beside working nodes.
- **`bound_legacy(db, desk, recommend_by:, batch:)` gives a point's undated records a deadline.** It covers every pending head of the desk's point with no due time, a record 0.5.0 left holding only failed attempts or expected with no deadline, and calls `expect` on each with its own trigger and subject and the `decisions.Deadline` given, which is required and has no default. A record already past that deadline ends at once as `Ended(DeadlinePassed)`. Batched like the backfill; it returns how many it bounded.
- **The upgrade order**: migrate (previous-release nodes fail from here), start the nodes of this release, `backfill_heads`, then `bound_legacy` per point. This release needs neither to run correctly: a head's status is always right.
- **No lazy head rebuild and no automatic bound at run time.** The backfill and the bound are operator steps, run once.

## Why

- Migration 5 was merged but not released, so the fence can be part of it. With the fence a separate later migration, migration 5 had to rewrite the old append to leave the three columns unknown, and a backfill had to chase heads a previous-release node kept writing. Fencing at the same commit leaves one set of unknown heads, those written before it, and the backfill finishes.
- A previous-release node that kept running after migration 5 would read an expectation whose two deadlines differ as one with no deadline, and fail on a record that ended `Withdrawn` or `GaveUp` (ADR-0092, ADR-0093). Stopping it with an explicit error is safer than letting it misread.
- The same two reasons make a rollback unsafe once a node of this release has written: a down migration would hand such records to a release that misreads them.
- Bounding a legacy record by `expect` reuses the one path that writes an expectation, its wake-up and its notice, instead of a second writer for the same entries. A required deadline keeps the operator's choice explicit: one run can end many old keys together.

## Verification

`scripts/test-postgres.sh` runs the PostgreSQL tests.

- **The old load and append raise 55000 after migration 5, and migration 5's `down` refuses and changes nothing**; a schema before version 5 asks for `migrate`; a head written before it reads unknown until written again: `integrations/decisions_postgres/test/decisions_postgres/migrations_test.gleam`.
- **The backfill restores every head as a verb wrote it, in batches, and a second run fills none; the bound expects every undated record of the point with its own trigger and subject, leaves a dated record and another point's alone, finds nothing on a second run, and ends a record already past the deadline**: `integrations/decisions_postgres/test/decisions_postgres/upgrade_test.gleam`.

## Alternatives

- **Fence in a later migration 6, with a reversible migration 5.** Rejected: migration 5 would keep a rewritten old append so that previous-release heads read unknown, and the backfill would have to run after the fence to finish; two steps for one upgrade.
- **A reversible migration 5.** Rejected: a 0.5 node misreads what 0.6 writes, so going down would hand it records it cannot read correctly.
- **Rebuild a head lazily when a read finds it unknown, or bound legacy records when a worker meets them.** Rejected: reads would write, and an expectation would end at a moment nobody chose.
- **A default deadline for `bound_legacy`.** Rejected: the deadline decides how many old keys end at once; the operator states it.

## Consequences

- A rolling upgrade across this release is not possible: after `migrate`, previous-release nodes fail until replaced. Their Grind jobs are retried, so no admitted work is lost.
- A database migrated to version 5 cannot be brought back to version 4 by the shipped migrations; a backup taken before is the way back.
- `decisions_postgres` gains `backfill_heads` and `bound_legacy`. The head decoder reads a `NULL` `attempts` as 0.
