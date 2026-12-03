# A model run keeps what it received: a failed attempt's reads, repeats, and abstaining stages

<a id="adr-0079"></a>

Recorded on 2026-12-03. Refines [ADR-0009](0009-record-the-reads-a-model-received-observed-by-default.md#adr-0009), whose rule (the record holds the reads a model received, observed by default and reported when the model knows better) it keeps and extends to failures, repeats and cascades.

## Decision

- **A failed run keeps its reads.** `model.Failure` gains `WithReads(failure, reads)`. `model.run` puts the reads an observed model received before it failed (or raised) on its failure; a reporting model reports its own with `model.with_reads(failure, reads)`, and a reporting model that raised reports nothing. `model.over_reporting` keeps its reader's observed reads before what `decide` reports, on success, on failure and when `decide` raises. `model.reads_of(failure)` reads them. `decisions.record_failure` records them on the failed attempt: `entry.AttemptFailed` and `occurrence.Attempt` gain `reads`, apart from `evidence`, and an attempt written before 0.4 decodes with none. `model.without_evidence` now returns the cause without its evidence and without its reads, so code that matches the cause through it keeps working.
- **Reads are kept as received.** `run` no longer removes repeats: a read made twice is on the recommendation twice, in the order received. A read the recommendation names and that was also observed counts once, in its observed place, so a model that runs another model inside it does not count the inner reads twice and the reads keep the order received. The card (`view.of`) shows each distinct read once, and drift flags a changed read once. `model.recorded` is unchanged: of several reads with one name and argument the last one answers, every time. Records written before 0.4 decode as they are: their reads have no repeats, which is what they meant.
- **A cascade shows the stages that abstained.** When stages abstained before the answering one, `model.cascade` sets the explanation to `vocabulary.Cascaded(abstained, answer)`: one `vocabulary.Abstention(reads, reason)` per abstaining stage, in order, around the answering stage's own explanation. A cascade whose first stage answers keeps that stage's explanation unchanged. The recommendation's reads stay the answering stage's only, also when a cascade runs inside another model or as a stage of another cascade. A stage that fails with `Declined` (through `model.stage` or directly) now abstains with its reason; `None` abstains with no reason. A decline backed by evidence (`with_evidence`) stops the cascade, as it did before, so its evidence stays on the record. When no stage answers, or a stage fails otherwise, the failure carries every read the stages received. A stage whose recommendation or failure names its reads is believed, as `run` is for the model `model.stage` wraps, so a reporting model used as a stage records only what it reported; the reads of a stage that names none are observed.
- **A delegate occurrence keeps the bundle's reads.** The occurrence `decisions.take` creates for an item handed over (ADR-0078) has the bundle recommendation's recommender, explanation and reads whole: they are what the model received when it proposed that item, and the list cannot say which read served which item. So `learning.read_tally` over a bundle and its delegates counts those reads once per occurrence.
- **The export and replay read abstaining stages.** `learning.example` puts the abstaining stages' reads before the recommendation's in `Example.reads`, so the same cascade replays from the record alone. The archive's `reads` is given the answering stage's explanation, and a read it returns that the record already holds is not added again.
- **`learning.read_tally(examples)`** counts per read name the examples that made the read, the times it was made, and each time by how its occurrence was judged under `tally`'s rule: agreed, corrected, rejected, unjudged, or made by a failed attempt before the recommendation.

## Why

- The record is the data a system learns from. A failed attempt that does not say what it had cannot be told apart from one that had nothing, a deduplicated list cannot say a tool was called twice, and a cascade that hides its cheap stages cannot show why they abstained or what they cost.
- Reads on the failure, not beside it, travel with the value `run` already returns, so `run` followed by `record_failure` (the shape of `decisions_otp`'s isolated runtime) records them with no change at the caller.
- The explanation is the one part of a recommendation that already differs by kind of recommender (`term-recommendation`). Putting the abstentions there keeps the recommendation's shape, and its construction, unchanged for every other recommender.

## Alternatives

- **Reads before a failure as evidence (`WithEvidence`).** No new variant and no entry change. Rejected: evidence also holds what the application stored about the failure (the exchange that did not decode), so a fold could no longer tell a read the model received from other evidence, and `read_tally` would count both.
- **A `reads` argument on `record_failure_with`.** Rejected: the caller would have to obtain the reads apart from `run`, which returns only the failure.
- **Keep repeats out, and add a count per read.** Rejected: it loses order, and a count is a second representation of a list the record can simply keep.
- **A new `abstained` field on `Recommendation`.** Rejected: every construction of a recommendation (over a hundred in this repository alone, and every application's) would have to name it, which makes the common one-stage case heavier.
- **Abstaining stages' reads on the recommendation's reads.** Rejected: the card and `view.context` show what the answering recommender had (ADR-0009), and the list could not say which stage read what.
- **`model.recorded` answering repeated reads in order.** A replay of a model that read the same thing twice and saw it change would then see both values. Rejected for now: it needs state in `Sources`, which the core keeps pure; see the open question below.

## Consequences

- A caller that matched `Error(model.Declined(_))` or another cause directly on `run`'s result now meets `WithReads(..)` when the model had read something before failing. Match `model.without_evidence(failure)` instead, as `model.stage` and the isolated runtime do.
- A stage function that returned `Error(Declined(..))` used to stop the cascade; it now abstains and the next stage runs. `model.stage(model)` returns the model's decline as `Error`, where it used to return `Ok(None)`.
- A plain stage function whose recommendation names some reads is believed: reads it made and did not name are no longer added.
- `model.evidence_of` returns the evidence of every nested `WithEvidence`, where it returned only the outermost.
- `Example.reads` and the `decision-example.v1` document hold repeats, and the reads of abstaining stages.
- A model run in an isolated process that is killed at its deadline loses the reads it made; only a run that returns or raises in its process keeps them.

## Open question for the owner

- Whether `model.recorded` should answer the n-th read of one name and argument with the n-th recorded one.

## What changes for consumers

- `decisions` 0.4: `model.WithReads`, `model.with_reads`, `model.reads_of`, `vocabulary.Cascaded`, `vocabulary.Abstention`, `learning.ReadTally`, `learning.read_tally`; `entry.AttemptFailed` and `occurrence.Attempt` gain `reads`. Exhaustive matches on `model.Failure` and `vocabulary.Explanation` need a branch for the new variant. No storage migration: the attempt's reads are a new member of the entry's JSON.
