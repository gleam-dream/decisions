# A model killed in its own process keeps what it received

<a id="adr-0085"></a>

`isolated.recommend` is replaced by `decisions.work` with `isolated.try` ([ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101)); the reads a killed model received are on the failure `isolated.try` answers.

Its public `model.carried`, and its count of suspensions that a killed child never lowered, are superseded by [ADR-0088](0088-a-suspension-ends-with-its-process.md#adr-0088): a suspension ends with the process that made it, and carrying a run is internal.

Recorded on 2026-12-03. Supersedes [ADR-0079](0079-a-run-keeps-what-it-received.md#adr-0079)'s consequence that a model run in an isolated process and killed at its deadline loses the reads it made, and keeps ADR-0079's rule that a model keeps its way of counting inside another model.

## Decision

- **`model.carried(body)`** returns `body` as a function that runs inside the runs under way around the caller now, from whichever process calls it: a model run there counts its reads in the caller's cells as they arrive, a reporting model it runs suspends them while it runs and hands them what it reports, and a `run` it makes reads through the caller's snapshot (ADR-0082). It is built in the process that runs the model and called in the other.
- **`isolated.model` runs its child that way, and is observed in the caller.** The caller's run counts what the child's `run` of the inner model counts, as the inner model's constructor says. So a model killed at its deadline, or for its heap, has on its failure the reads an observed inner model received before the kill, and `isolated.recommend` records them on the failed attempt. A reporting inner model that was killed reported nothing, so its failure has none. On an answer, the reads are what they were: the child's recommendation names them, and they were observed in the same place.

## Why

- A model that hangs after it read is the case where the record most needs to say what the model had: a slow source or a large read is often why it hung. Losing them made a deadline failure look like one that had nothing.
- Collecting in the caller is the only place that survives the kill. Doing it by carrying the runs, rather than by observing the child from outside, keeps each nested model's way of counting: an observed caller that simply watched every read through the sources would count a read a reporting model inside the child asked for and did not report.

## Alternatives

- **Observe the child from the caller without carrying the runs.** Rejected: the child's reporting models cannot suspend the caller's cells, so a read they did not report reaches the record, against ADR-0009.
- **The child streams each read to the caller as a message.** Rejected: the same leak for a reporting model inside the child, and a second channel beside the cells.
- **Keep the isolated model reporting and add a partial result on kill.** Rejected: a killed process returns nothing, so the partial result has to live in the caller anyway.

## Consequences

- `isolated.model` is now observed in the caller; what a caller records is unchanged for a model that answers or fails in its process.
- A deadline or heap failure from `isolated.model` over an observed model carries the reads it received.

## What changes for consumers

- `decisions` 0.5: `model.carried`. `decisions_otp` 0.5: a killed isolated model keeps the reads an observed model received.
