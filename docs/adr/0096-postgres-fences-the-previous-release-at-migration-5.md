# PostgreSQL fences the previous release at migration 5, then backfills and bounds

<a id="adr-0096"></a>

Superseded by [ADR-0097](0097-0-6-is-a-fresh-baseline-with-no-upgrade-path.md#adr-0097): 0.6 ships one baseline migration and no upgrade path.

Recorded on 2026-12-08. Builds on [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092), [ADR-0093](0093-an-expectation-has-two-deadlines.md#adr-0093) and [ADR-0095](0095-the-old-expectation-verbs-are-removed-and-the-call-scope-helper-is-named.md#adr-0095).

## Decision

- **Migration 5 is the fence.** From its commit it rejects the previous release, which can neither read nor write a record, and it requires every current writer to write the head whole. This release calls only the load and append that migration 5 defines; the previous release's raise SQLSTATE 55000 naming the upgrade to decisions 0.6.
- **Every head written after migration 5 is whole, and only those written before it are unknown**, so the backfill has a fixed set to fill and finishes.
- **The PostgreSQL head keeps the trigger of the record's first entry**, losslessly, whatever the entry holds; the core's `Head` and the port do not change. `queue.expectations` lists a point's records not begun from the head alone, by deadline with undated records last, paged like `queue.page`, each with its key, subject, trigger, deadline, failed attempts and last failure; records 0.5 left undated appear with no deadline until `bound_legacy` runs.
- **Migration 5 has no way down.** Its `down` refuses with an error saying decisions 0.6 has no rollback to 0.5. It is the one migration that cannot be undone.
- **A node of this release on an unmigrated schema asks for `migrate`.** The store maps PostgreSQL's undefined-function error (42883) on a `_v5` function to `Conflict`, whose detail says to run `decisions_postgres.migrate`.
- **`backfill_heads(store, db, batch:)` fills the heads written before migration 5** from their entries: caller-sized batches, one transaction each, each record locked as a verb locks it; only what is still unknown changes. It returns how many it filled, and is safe to run again and beside working nodes.
- **`bound_legacy(db, desk, recommend_by:, batch:)` gives a point's undated records a deadline.** It covers every record of the desk's point not begun and with no deadline, one 0.5.0 left holding only failed attempts or expected with no deadline, rechecked under the record's lock so that one dated or ended since it was selected is left as it is, and calls `expect` on each with its own trigger and subject and the `decisions.Deadline` given, which is required and has no default. `Within(span)` counts from the moment `bound_legacy` runs, as `expect` counts it, not from when each record began; so a positive `Within` never ends a record at once, and an `At` already past, or a `Within` of zero or less, ends every such record at once, each as `Ended(DeadlinePassed)`. Batched like the backfill; it returns how many it bounded.
- **The upgrade order**: stop every node of the previous release, migrate, start the nodes of this release, `backfill_heads`, then `bound_legacy` per point. This release needs neither to run correctly: a head's status is always right.
- **No lazy head rebuild and no automatic bound at run time.** The backfill and the bound are operator steps, run once.

## Why

- Migration 5 was merged but not released, so the fence can be part of it. With the fence a separate later migration, migration 5 had to rewrite the old append to leave the three columns unknown, and a backfill had to chase heads a previous-release node kept writing. Fencing at the same commit leaves one set of unknown heads, those written before it, and the backfill finishes.
- A previous-release node that kept running after migration 5 would read an expectation whose two deadlines differ as one with no deadline, and fail on a record that ended `Withdrawn` or `GaveUp` (ADR-0092, ADR-0093). Stopping it with an explicit error is safer than letting it misread.
- The same two reasons make a rollback unsafe once a node of this release has written: a down migration would hand such records to a release that misreads them.
- Bounding a legacy record by `expect` reuses the one path that writes an expectation, its wake-up and its notice, instead of a second writer for the same entries. A required deadline keeps the operator's choice explicit: one run can end many old keys together.

## Verification

`scripts/test-postgres.sh` runs the PostgreSQL tests.

- **The old load and append raise 55000 after migration 5, and migration 5's `down` refuses and changes nothing**; a schema before version 5 asks for `migrate`; a head written before it reads unknown until written again: `integrations/decisions_postgres/test/decisions_postgres/migrations_test.gleam`.
- **The backfill restores every head as a verb wrote it, its trigger included, in batches, and a second run fills none; the bound expects every undated record of the point with its own trigger and subject, leaves a dated record and another point's alone, finds nothing on a second run, ends a record already past the deadline, leaves a record dated between its selection and its lock, and reaches a record whose key is empty**: `integrations/decisions_postgres/test/decisions_postgres/upgrade_test.gleam`.
- **A first entry holding U+0000 in its output or its trigger is appended, and the trigger reads back the same**: `migrations_test.gleam`.
- **`queue.expectations` lists the records not begun by deadline, with their trigger, attempts and last failure, leaves out a begun record and another point's, pages by its last row, and is served by its index**: `integrations/decisions_postgres/test/decisions_postgres/queue_test.gleam`.

## Alternatives

- **Read the trigger from each record's first entry in `queue.expectations`.** Rejected: the queue reads heads alone. **Add the trigger to the core's `Head`.** Rejected: only this queue needs it, and every adapter and the port would change for it.

- **Fence in a later migration 6, with a reversible migration 5.** Rejected: migration 5 would keep a rewritten old append so that previous-release heads read unknown, and the backfill would have to run after the fence to finish; two steps for one upgrade.
- **A reversible migration 5.** Rejected: a 0.5 node misreads what 0.6 writes, so going down would hand it records it cannot read correctly.
- **Rebuild a head lazily when a read finds it unknown, or bound legacy records when a worker meets them.** Rejected: reads would write, and an expectation would end at a moment nobody chose.
- **A default deadline for `bound_legacy`.** Rejected: the deadline decides how many old keys end at once; the operator states it.

## Consequences

- A rolling upgrade across this release is not possible. Every previous-release node is stopped before `migrate`: one left running fails every delivery after it, and a wake-up or notice delivered again past the store's snooze limit is set aside, which no sweep brings back. Likewise no node of this release starts before `migrate`: its verbs fail with `Conflict` until then, and a delivery that fails on its last attempt is set aside too.
- A database migrated to version 5 cannot be brought back to version 4 by the shipped migrations; a backup taken before is the way back.
- `decisions_postgres` gains `backfill_heads`, `bound_legacy` and `queue.expectations`. Migration 5 builds one partial index, which reads `decisions_occurrences` once inside the step's lock. The head decoder reads a `NULL` `attempts` as 0.
