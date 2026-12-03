# Reads and examples hold their invariants by type

<a id="adr-0090"></a>

Recorded on 2026-12-03. Builds on [ADR-0083](0083-an-example-replays-exactly.md#adr-0083) and [ADR-0084](0084-a-read-is-kept-once.md#adr-0084), whose rules it moves from the functions that enforced them into two types.

## Decision

- **`vocabulary.Reads` is an opaque type** carried wherever reads are: a recommendation's `reads`, an abstention's `reads` and a failure's `reads`, and so the stored form, the card and the export. It holds each read once, in the order first received, with one content per read (a name and an argument). `run` builds it; `vocabulary.reads(list)` is the one public constructor, `vocabulary.no_reads` the empty value, and `vocabulary.received(reads)` reads it.
- **The constructor refuses, and does not repair.** `vocabulary.reads(list)` returns `Result(Reads, vocabulary.TwoContents)`: a reference given again is the same read and is kept once, and two contents for one read are refused with an error naming the read and both references.
- **`run` builds its reads without a step a caller sees, and fails a run that received two contents.** The library names every read the run answered (ADR-0089), so a reporting model's report and a read a model names are named as the snapshot answered them, and a named read whose name and argument were observed gives way to the observed one. What is left can still disagree only when a model received one read from two worlds, such as an agent run over sources of its own inside the run that reports a read the run answered otherwise, or when stages name a read the run never answered at two revisions. Such a run fails with the cause `model.Contradicted(read, argument)` and keeps no reads; the abstaining stages' reads and the answer's are checked together, so a run's recommendation is always one a store accepts.
- **A record written before 0.5 that holds two contents for one read still decodes, folds and shows as stored.** The decoding path alone admits it: `wire.reads_decoder` and the card's codec build reads through `vocabulary.stored_reads`, which is `@internal` and keeps such a read as received. The export refuses it with `learning.TwoContents`, as before.
- **`learning.Example` is opaque**, with accessors `as_of`, `known`, `prompt`, `context`, `reads` and `expansions`. `learning.example` builds it and `learning.widened` is the only function that changes it, so an example always holds one content per read and `learning.sources` can never be handed two.

## Why

- ADR-0084 kept a read once in `run` and in the stored form, so a value built by hand did not go through either: a hand-built proposal with a read twice came back from `recommend` with the repeat and was read back from the store without it, the card showed what the store did not hold, and a hand-built `Cascaded` abstention had the same gap. An invariant held at chosen functions leaves every other path open.
- With the type, what `recommend` and `recommend_once` return equals what the store gives back, by construction.
- `Example` was a public record, so a caller could build one with two contents for one read and hand it to `sources`, the case ADR-0083 refuses at export.

## Alternatives

- **A constructor that keeps the first content of each read.** Rejected: it repairs an invalid value silently, so a caller's mistake is lost instead of named; `no_reads` keeps the common empty case one expression.
- **Assert, inside `run`, that the reads hold one content each.** Rejected: an agent run over sources of its own inside the run can receive one read from two worlds, so the case is reachable, and a crash would take the caller down where a typed failure says what happened.
- **A separate "as stored" variant of `Reads` that the export matches.** Rejected: the export must compare reads across the abstentions, the recommendation and the archive anyway, so a variant would be a second mechanism with no reader. The decoding path is the only door, and it is not public.
- **Put the type in an internal module and alias it.** Rejected: an internal module cannot name `vocabulary.Ref` without an import cycle; `@internal` on one function closes the door with less.

## Consequences

- Every hand-built recommendation writes `reads: vocabulary.no_reads`, or the reads `vocabulary.reads` accepted; code that compared or matched `reads` as a list reads it with `vocabulary.received`.
- A model that runs another over sources of its own (ADR-0087) and passes on its recommendation, which names a read the outer model made, keeps the outer read; one that receives the other world's content from a reporting model fails with `Contradicted`.
- Code that built or updated an `Example` reads it through accessors and changes it only with `widened`.

## What changes for consumers

- `decisions` 0.5: `vocabulary.Reads`, `vocabulary.reads` (a `Result`), `vocabulary.no_reads`, `vocabulary.TwoContents`, `vocabulary.received`; `model.Contradicted`; `Recommendation.reads`, `Abstention.reads` and `model.Failure.reads` are `Reads`; `wire.reads` takes and `wire.reads_decoder` gives `Reads`; `learning.Example` is opaque with accessors.
