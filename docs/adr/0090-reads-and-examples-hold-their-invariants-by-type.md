# Reads and examples hold their invariants by type

<a id="adr-0090"></a>

Its rules for records written before 0.5 are superseded by [ADR-0097](0097-0-6-is-a-fresh-baseline-with-no-upgrade-path.md#adr-0097): 0.6 reads only what it writes, and the stored-reads doors are removed.

Recorded on 2026-12-03. Builds on [ADR-0083](0083-an-example-replays-exactly.md#adr-0083) and [ADR-0084](0084-a-read-is-kept-once.md#adr-0084), whose rules it moves from the functions that enforced them into two types and a refusal at write.

## Decision

- **`vocabulary.Reads` is an opaque type** carried wherever reads are: a recommendation's `reads`, an abstention's `reads` and a failure's `reads`, and so the stored form, the card and the export. It holds each read once, in the order first received, with one content per read (a name and an argument). `run` builds it; `vocabulary.reads(list)` is the one public constructor, `vocabulary.no_reads` the empty value, and `vocabulary.received(reads)` reads it.
- **The constructor refuses, and does not repair.** `vocabulary.reads(list)` returns `Result(Reads, vocabulary.TwoContents)`: a reference given again is the same read and is kept once, and two contents for one read are refused with an error naming the read and both references.
- **`run` builds its reads without a step a caller sees, and fails a run that received two contents.** A named read whose name and argument were observed gives way to the observed one, and any other read a model names or reports for a read the run answered must be the library's reference for that answer, else the run fails with `Contradicted` (ADR-0089). What is left can still disagree only when a model received one read from two worlds, such as an agent run over sources of its own inside the run that reports a read the run answered otherwise, or when stages name a read the run never answered at two revisions. Such a run fails with the cause `model.Contradicted(read, argument)` and keeps no reads; the abstaining stages' reads and the answer's are checked together, so a run's recommendation is always one a store accepts.
- **A store never writes two contents for one read.** `decisions.recommend`, `recommend_once` and `record_failure` refuse, with `ContradictoryReads(vocabulary.TwoContents)` and nothing written, reads that give one read two contents: on the recommendation, across it and the reads of the stages that abstained before it, or on the failure. That is the guarantee; the type alone is not, because the library must read old records back. Only the application's proposals and failures are checked: every other verb, `take` included, which hands a delegate the bundle's stored recommendation, passes through what the store already holds, so a live occurrence written by 0.4 is never stuck by the upgrade.
- **The public wire decoders are strict.** `wire.reads_decoder`, `wire.explanation_decoder` and `wire.decode_recommendation` decode reads as `vocabulary.reads` builds them, so two contents for one read do not decode.
- **A record written before 0.5 that holds two contents for one read still decodes, folds, shows and is acted on.** Two library paths admit it, both renderings of what the store holds: the reading of its own entries (`entry.from_stored`, through `wire.stored_reads_decoder` and `wire.decode_stored_recommendation`) and the card's codec (`view.codec`, through `wire.stored_explanation_decoder` and `vocabulary.stored_reads`), so a client decodes the card an operator needs to act on such an occurrence. The export refuses it with `learning.TwoContents`, and the write refusal stops it being proposed again.
- **What is and is not reachable.** The four functions that admit two contents (`vocabulary.stored_reads`, `wire.stored_reads_decoder`, `wire.stored_explanation_decoder`, `wire.decode_stored_recommendation`) are `@internal`: hidden from the documentation and not part of the API, but Gleam does not stop another package from calling them, and `entry.from_stored` and `view.codec` are public. So a caller can still hold such reads in memory, by decoding a stored entry or a card; it cannot propose them.
- **`learning.Example` is opaque**, with accessors `as_of`, `known`, `prompt`, `context`, `reads` and `expansions`. `learning.example` builds it and `learning.widened` is the only function that changes it, so an example always holds one content per read and `learning.sources` can never be handed two.

## Why

- ADR-0084 kept a read once in `run` and in the stored form, so a value built by hand did not go through either: a hand-built proposal with a read twice came back from `recommend` with the repeat and was read back from the store without it, the card showed what the store did not hold, and a hand-built `Cascaded` abstention had the same gap. An invariant held at chosen functions leaves every other path open.
- With the type, what `recommend` and `recommend_once` return equals what the store gives back, by construction; a conformance check holds every store to it, with reads on the recommendation.
- A first version admitted two contents for one read through the decoders it kept for 0.4 records, which were public: a caller could decode such reads and recommend them, and the store held both. The type cannot close that door, since the library must read old records back, so the store refuses at write, and only the library's reading of its own entries is lenient.
- A first version also kept the first content of each read in the constructor and in `run`, which repaired invalid values without saying so.
- `Example` was a public record, so a caller could build one with two contents for one read and hand it to `sources`, the case ADR-0083 refuses at export.

## Alternatives

- **A constructor that keeps the first content of each read.** Rejected: it repairs an invalid value silently, so a caller's mistake is lost instead of named; `no_reads` keeps the common empty case one expression.
- **Assert, inside `run`, that the reads hold one content each.** Rejected: an agent run over sources of its own inside the run can receive one read from two worlds, so the case is reachable, and a crash would take the caller down where a typed failure says what happened.
- **A separate "as stored" variant of `Reads` that the export matches.** Rejected: the export must compare reads across the abstentions, the recommendation and the archive anyway, and the write refusal must compare across lists too, so a variant would be a second mechanism with no reader.
- **Make the lenient decoding unreachable.** Not possible in Gleam: the constructor of an opaque type lives in its module, a decoding door there is importable, and an internal module cannot name `vocabulary.Ref` without an import cycle. Refusing at write is what keeps a 0.5 store free of such reads.

## Consequences

- Every hand-built recommendation writes `reads: vocabulary.no_reads`, or the reads `vocabulary.reads` accepted; code that compared or matched `reads` as a list reads it with `vocabulary.received`.
- A model that runs another over sources of its own (ADR-0087) and passes on its recommendation, which names a read the outer model made, keeps the outer read; one that receives the other world's content from a reporting model fails with `Contradicted`.
- Code that built or updated an `Example` reads it through accessors and changes it only with `widened`.

## What changes for consumers

- `decisions` 0.5: `vocabulary.Reads`, `vocabulary.reads` (a `Result`), `vocabulary.no_reads`, `vocabulary.TwoContents`, `vocabulary.received`; `model.Contradicted`; `decisions.ContradictoryReads`; strict `wire.reads_decoder`, `wire.explanation_decoder` and `wire.decode_recommendation`; `Recommendation.reads`, `Abstention.reads` and `model.Failure.reads` are `Reads`; `wire.reads` takes and `wire.reads_decoder` gives `Reads`; `learning.Example` is opaque with accessors.
