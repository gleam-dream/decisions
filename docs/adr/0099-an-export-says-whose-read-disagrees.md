# An export says whose read disagrees: the record's or the archive's

<a id="adr-0099"></a>

Recorded on 2026-12-09. Replaces the `TwoContents` export error of [ADR-0083](0083-an-example-replays-exactly.md#adr-0083). Builds on [ADR-0097](0097-0-6-is-a-fresh-baseline-with-no-upgrade-path.md#adr-0097).

## Decision

- **`learning.TwoContents` is split in two.** `vocabulary.TwoContents`, the refusal of `vocabulary.reads` and of a write, stays.
- **`CorruptRecord(name, argument, first, second)`**: the record's own reads (the abstaining stages' and the recommendation's) hold one read, by name and argument, under two references that do not resolve to one content. The store refuses to write such reads, and 0.6 reads no record written before it, so the record was not written by the library.
- **`ArchiveDisagrees(name, argument, kept, archive)`**: a reference `Archive.reads` returns names a read the export already holds under `kept`, the record's reference or one the archive returned earlier, and the two do not resolve to one content: two contents, or one that does not resolve.
- The record's reads are checked first, then the archive's. Both are compared before any read is resolved, so both come before `MissingContent`. Two references that resolve to one content are still one read, kept under the first ([ADR-0089](0089-the-library-names-a-read.md#adr-0089)).

## Why

- With 0.6 the record and the archive fail for different reasons and are fixed by different people. A corrupt record is a store an operator must repair; an archive that disagrees is the application's archive, which its owner fixes, and the record exports once it does. One error for both made a pipeline read its fields to tell them apart.
- ADR-0083 kept `TwoContents` for 0.4 records that held two contents for one read. ADR-0097 drops those records, so a record that holds one now can only be corrupt, and the name says so.

## Verification

- **A record whose abstaining stage and answer received one read at two revisions is refused `CorruptRecord`; an archive that names the record's read at another revision, a reference it cannot resolve, or one read twice with two contents is refused `ArchiveDisagrees`**: `test/what_a_run_received_test.gleam`.

## Alternatives

- **Keep `TwoContents` and add a field naming the source.** Rejected: the two cases call for different handling, and a variant each lets a match say so.
- **Report an archive reference that does not resolve as `MissingContent`.** Rejected: it names a read the record already holds, so the archive contradicts the record, which says more than the missing content.

## Consequences

- A match on `ExportError` has one more branch.
- An export pipeline skips or reports a corrupt record, and fixes its archive on `ArchiveDisagrees`.

## What changes for consumers

- `decisions` 0.6: `learning.TwoContents` is `learning.CorruptRecord` or `learning.ArchiveDisagrees`. No storage migration.
