# A model run keeps what it received: a failed attempt's reads, repeats, and abstaining stages

<a id="adr-0079"></a>

Recorded on 2026-12-03. Refines [ADR-0009](0009-record-the-reads-a-model-received-observed-by-default.md#adr-0009), whose rule (the record holds the reads a model received, observed by default and reported when the model knows better) it keeps and extends to failures, repeats and cascades.

## Decision

- **A failure has one shape, and a failed run keeps its reads in it.** `model.Failure` is the record `Failure(cause, evidence, reads)`: why (`model.Cause`, the seven causes), the evidence the model stored about it, and the reads the model received before it. A source and a model fail with the same type. `model.run` sets `reads` to what an observed model received before it failed (or raised); a reporting model names its own, and a reporting model that raised reports nothing. `model.over_reporting` keeps its reader's observed reads before what `decide` reports, on success, on failure and when `decide` raises. `decisions.record_failure` records the failure whole on the failed attempt: `entry.AttemptFailed` and `occurrence.Attempt` hold one `Failure`, whose reads are stored apart from its evidence, and an attempt written before 0.4 decodes with no reads.
- **Reads are kept as received.** `run` no longer removes repeats: a read made twice is on the recommendation twice, in the order received. A read the recommendation names and that was also observed counts once, in its observed place, so a model that runs another model inside it does not count the inner reads twice and the reads keep the order received. The card (`view.of`) shows each distinct read once, and drift flags a changed read once. `model.recorded` is unchanged: of several reads with one name and argument the last one answers, every time. Records written before 0.4 decode as they are: their reads have no repeats, which is what they meant.
- **A cascade runs models, and shows the stages that abstained.** `model.cascade` takes a list of models. Each stage is run as `model.run` runs it, so its reads are counted as its constructor says: observed for `new` and `over`, reported and believed for `reporting` and `over_reporting`, also when the report is empty. A stage abstains in one way: it fails with the cause `Declined` and names no evidence, and the next stage runs. A decline that names evidence stops the cascade, as it did before, so its evidence stays on the record; so does any other failure. When stages abstained before the answering one, the explanation is `vocabulary.Cascaded(first, rest, answer)`: one `vocabulary.Abstention(reads, reason)` per abstaining stage, in order, around the answering stage's own explanation. A cascade whose first stage answers keeps that stage's explanation unchanged, so a `Cascaded` always names an abstention: the type holds the first apart from the rest, and a stored one that names none does not decode. The recommendation's reads stay the answering stage's only, also when a cascade runs inside another model or as a stage of another cascade. When no stage answers, or a stage stops the cascade, the failure has every read the stages received.
- **A delegate occurrence keeps the bundle's reads.** The occurrence `decisions.take` creates for an item handed over (ADR-0078) has the bundle recommendation's recommender, explanation and reads whole: they are what the model received when it proposed that item, and the list cannot say which read served which item. So `learning.read_tally` over a bundle and its delegates counts those reads once per occurrence.
- **The export and replay read abstaining stages.** `learning.example` puts the abstaining stages' reads before the recommendation's in `Example.reads`, so the same cascade replays from the record alone. The archive's `reads` is given the answering stage's explanation, and a read it returns that the record already holds is not added again.
- **`learning.read_tally(examples)`** counts per read name the examples that made the read, and each time it was made by how its occurrence was judged under `tally`'s rule: agreed, corrected, rejected, unjudged, or made by a failed attempt before the recommendation. The times it was made in all are their sum, `learning.times(tally)`, and not a field a constructor could set against them.

## Why

- The record is the data a system learns from. A failed attempt that does not say what it had cannot be told apart from one that had nothing, a deduplicated list cannot say a tool was called twice, and a cascade that hides its cheap stages cannot show why they abstained or what they cost.
- Reads on the failure, not beside it, travel with the value `run` already returns, so `run` followed by `record_failure` (the shape of `decisions_otp`'s isolated runtime) records them with no change at the caller.
- The explanation is the one part of a recommendation that already differs by kind of recommender (`term-recommendation`). Putting the abstentions there keeps the recommendation's shape, and its construction, unchanged for every other recommender.

## Alternatives

- **Reads before a failure as evidence.** No new field and no entry change. Rejected: evidence also holds what the application stored about the failure (the exchange that did not decode), so a fold could no longer tell a read the model received from other evidence, and `read_tally` would count both.
- **Two wrapping variants on `Failure`, `WithEvidence(failure, evidence)` and `WithReads(failure, reads)`.** It kept `Error(model.Declined(..))` unchanged at every call site. Rejected: the wrappers nest freely, so one failure had many equal forms, and reading it took functions that normalise (`without_evidence`, `evidence_of`, `reads_of`) and that a caller could forget.
- **A bare cause for sources and a `Failed(cause, evidence, reads)` for `run` only.** A source could then not claim evidence or reads. Rejected: a model's function must be able to name evidence, so it would return `Failed` while the sources it reads return the cause, and every read inside a model would need its error mapped before `result.try`.
- **A stage as a function of its own type, `fn(Manifest, Sources) -> Result(Option(Recommendation), Failure)`.** It let a stage be written without a constructor. Rejected: a bare function cannot say how its reads are counted, so the cascade guessed from the list (a stage that named no reads was observed), and a reporting model that honestly reported none got the reads its tool had lost put on its record, the case ADR-0009 exists to prevent. It also gave abstention two encodings, `Ok(None)` and `Error(Declined(_))`.
- **A `reads` argument on `record_failure_with`.** Rejected: the caller would have to obtain the reads apart from `run`, which returns only the failure.
- **A limit on the number of reads an entry stores.** Rejected for now: the core has no limits on counts, only `model.max_reason_bytes` on a text, and a cut list would say a model received less than it did. The growth is stated in the design, and a model that reads in a loop is bounded by its own loop.
- **Keep repeats out, and add a count per read.** Rejected: it loses order, and a count is a second representation of a list the record can simply keep.
- **A new `abstained` field on `Recommendation`.** Rejected: every construction of a recommendation (over a hundred in this repository alone, and every application's) would have to name it, which makes the common one-stage case heavier.
- **Abstaining stages' reads on the recommendation's reads.** Rejected: the card and `view.context` show what the answering recommender had (ADR-0009), and the list could not say which stage read what.
- **`model.recorded` answering repeated reads in order.** A replay of a model that read the same thing twice and saw it change would then see both values. Rejected for now: it needs state in `Sources`, which the core keeps pure; see the open question below.

## Consequences

- A caller that matched `Error(model.Declined(_))` or another cause directly on a model's result matches `failure.cause` instead, and code that built a cause where a failure is expected wraps it: `model.failure(cause)`. A source that mapped an error with `model.ReadFailed(name, argument, _)` adds `result.map_error(model.failure)`.
- `model.Stage` and `model.stage` are gone: a stage is a model. A stage function is wrapped in `model.new` or `model.reporting`, which says how its reads are counted, and one that returned `Ok(None)` declines with a reason.
- A stage that fails with `Declined` used to stop the cascade; it now abstains and the next stage runs.
- `Example.reads` and the `decision-example.v1` document hold repeats, and the reads of abstaining stages.
- A `recommended` and an `attempt_failed` entry grow with the reads the model made, repeats included; nothing bounds their number. The reason an abstention keeps is cut to `model.max_reason_bytes`, as a raise's reason is.
- A model run in an isolated process that is killed at its deadline loses the reads it made; only a run that returns or raises in its process keeps them.

## Open question for the owner

- Whether `model.recorded` should answer the n-th read of one name and argument with the n-th recorded one.

## What changes for consumers

- `decisions` 0.4: `model.Failure` is a record and its causes are `model.Cause`; `model.failure`; `vocabulary.Cascaded`, `vocabulary.Abstention`, `vocabulary.abstained`, `vocabulary.answering`, `learning.ReadTally`, `learning.read_tally`, `learning.times`; `entry.AttemptFailed` and `occurrence.Attempt` hold the failure whole. Exhaustive matches on `vocabulary.Explanation` need a branch for the new variant. No storage migration: the attempt's reads are a new member of the entry's JSON.
