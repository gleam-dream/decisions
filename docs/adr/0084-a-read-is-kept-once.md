# A read is kept once, in the order first received

<a id="adr-0084"></a>

Its rule is held by a type since [ADR-0090](0090-reads-and-examples-hold-their-invariants-by-type.md#adr-0090): `vocabulary.Reads` holds each read once, so a value built by hand keeps it too.

Recorded on 2026-12-03. Supersedes [ADR-0079](0079-a-run-keeps-what-it-received.md#adr-0079)'s "reads are kept as received", which kept a read made twice twice, and builds on [ADR-0082](0082-a-run-reads-a-snapshot.md#adr-0082) and [ADR-0083](0083-an-example-replays-exactly.md#adr-0083).

## Decision

- **A recommendation, an abstention and a failure hold each read once**, in the order first received. `model.run` keeps them so, whatever the model observed or reported, and the stored form (`wire.reads`, used by the recommendation, the cascade's abstentions and the failed attempt) writes a list given a read twice with it once.
- **An entry written before 0.5 still decodes.** Its reads can hold a read twice, as received: the repeats of one content collapse into the first when it is read back (`wire.reads_decoder`). One read with two contents decodes too, and falls under ADR-0083: the export refuses it.
- **The export and the tally follow.** `learning.example` keeps each read once (the abstaining stages', the recommendation's, then the archive's), and `learning.read_tally` counts each distinct read once for the recommendation that made it and once for each failed attempt that made it.
- **Set union replaces the multiset arithmetic.** `decisions/internal/received.gleam`, which took reads away counting repeats, is deleted; `run` places a read the recommendation names and that was also observed in its observed place, and keeps each once.

## Why

- With ADR-0082 a read made twice in one run received one content, so its repeat says nothing the first did not. Keeping it made the record grow with a model's loops, made `read_tally` count the same read several times for one recommendation, and made the card (which shows each read once) disagree with the record it shows.
- One read per name, argument and content bounds the reads an entry holds by the distinct reads its model made.

## Alternatives

- **Keep repeats, as ADR-0079 did, to say a tool was called twice.** Rejected: the snapshot answered the second call from the first, so the count is of calls to the snapshot, not of what was received; how often a model calls its tools belongs to the application's own telemetry.
- **A count beside each read.** Rejected again (ADR-0079): a second representation of what a model read, with no consumer.
- **Rewrite stored entries without their repeats.** Rejected: the record is append-only; collapsing on read gives the same value.

## Consequences

- A recommendation built by hand with a read twice is recorded with it once, and the occurrence read back holds it once.
- `read_tally` counts drop for a model that read one value several times in a run; `examples` is unchanged.
- An entry's stored text written before 0.5 keeps its repeats; only what it decodes to changes.

## What changes for consumers

- `decisions` 0.5: reads are kept once; `wire.reads` and `wire.reads_decoder`. No storage migration.
