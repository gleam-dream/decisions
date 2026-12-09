# An example replays exactly: the export refuses a read with two contents, and what validators opened is an overlay

<a id="adr-0083"></a>

Its rule is held by a type since [ADR-0090](0090-reads-and-examples-hold-their-invariants-by-type.md#adr-0090): an `Example` is opaque, so only the export builds one.

Its `TwoContents` export error is split by [ADR-0099](0099-an-export-says-whose-read-disagrees.md#adr-0099) into `CorruptRecord`, for the record's own reads, and `ArchiveDisagrees`, for the archive's.

Recorded on 2026-12-03. Builds on [ADR-0082](0082-a-run-reads-a-snapshot.md#adr-0082), which makes every record a 0.5 run writes hold one content per read, and settles how the records written before it are read.

## Decision

- **`learning.example` refuses a record whose reads hold one read, by name and argument, with two contents**, with the new export error `TwoContents(name, argument, first, second)`, the two references in the export's order. The reads checked are those the export holds: the abstaining stages' reads, the recommendation's, and the reads the archive returns. A failed attempt's reads are not checked: each attempt was a run of its own, and they are not part of the replay. A read held twice with one content is kept.
- **Stored entries keep decoding.** Nothing about storage changes: a record written by 0.4 that holds a read with two contents still folds, opens on a card and counts in the tallies; only its export is refused. So every `Example` the library builds replays exactly, and `learning.replay`, `learning.answer` and `learning.bundle_replay` never feed a reader content it did not receive.
- **`learning.widened` is an overlay.** What validators opened is consulted before the reads: it answers a read of the same name and argument in that read's place, a read the model never made is added after the reads, and of one read opened twice with different content the last opened answers. A widened example still holds one content per read. Before, `widened` appended what was opened and relied on `model.recorded` answering with the last match.
- **An archive's answer falls under the same rule.** `Archive.reads` returning a read the record holds at another revision, or one read twice with two contents, is refused with `TwoContents`.

## Why

- With ADR-0082 a run cannot produce the case, so the only records left that hold it are old ones. Refusing them is the one way to keep "an example replays exactly" true without a second rule for old records, and it names the read so an operator can see what is wrong.
- `widened` was the only code that relied on a last match winning. Making the overlay explicit keeps the example's invariant (one content per read) instead of depending on the order `model.recorded` searches in.

## Alternatives

- **Replay an old record with the last content, as ADR-0079 stated.** Rejected: an example would then sometimes replay a reader on content it never received, which is the defect ADR-0082 removes, and a reader of the export could not tell which examples are exact.
- **Rewrite stored entries to drop the later content.** Rejected: the record is append-only, and it would say a model received less than it did.
- **Answer the n-th read with the n-th recorded one for old records.** Rejected for the reasons ADR-0082 gives: the record keeps no order between an abstention's reads and the recommendation's.
- **A field on `Example` for the overlay, consulted by `learning.sources`.** Rejected: it gives an example two lists of reads that a reader would have to combine; folding the overlay into `reads` keeps one.

## Consequences

- An export pipeline over records written by 0.4 may meet `TwoContents` for a record that exported before; it skips or reports it. Such a record is one where a run received two contents for one read: a cascade whose stages read a moving value, or a model that polled under one argument.
- `ExportError` gains a variant, so a match on every variant needs a branch.
- `read_tally` over a widened example counts an opened read in place of the read it answers, and an opened read the model never made besides.

## What changes for consumers

- `decisions` 0.5: `learning.TwoContents`; `learning.widened` lays what was opened over the reads. No storage migration.
