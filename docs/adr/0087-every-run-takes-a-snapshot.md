# Every run takes a snapshot

<a id="adr-0087"></a>

Recorded on 2026-12-03. Supersedes [ADR-0082](0082-a-run-reads-a-snapshot.md#adr-0082)'s rule that only the outermost run in a process takes a snapshot, and keeps the rest of it.

## Decision

- **Every `model.run` takes a snapshot of the `Sources` it is handed**, whatever runs around it and in whichever process it runs. Nothing asks whether a run is already under way.
- **A run over the sources an outer run handed out answers as the outer one does**: its snapshot reads through the outer snapshot, so a read the outer run answered answers the inner one with the same content. A run over sources of its own is consistent with itself: it receives one content for each of its reads.
- **A process that loses the race for a first read** reached the source and may have stored evidence of what it returned; the first content remembered answers every reader, so no record names that evidence.

## Why

- ADR-0082 took the snapshot only in the outermost run of a process and detected that run from process state (`inside_run`). The detection made the answer depend on where a run ran: a model that ran another model over fresh sources received a moving value twice, as `b1 b2`, when the inner run shared its process, and once, as `b1 b1`, when it ran in another process.
- With every run taking a snapshot there is no detection to get wrong and no process state to consult; the rule is one sentence.
- ADR-0082 avoided an inner snapshot so that an inner run would not hide a repeat from the outer record. Since [ADR-0084](0084-a-read-is-kept-once.md#adr-0084) a read is kept once, so a repeat says nothing the record needs.

## Alternatives

- **Keep the outermost-run detection and make it process-independent.** Rejected: the detection is the mechanism the rule does not need.
- **Hand a nested run the outer snapshot whatever sources it is given.** Rejected: a run over other sources reads another world; answering it from the outer snapshot would mix two worlds under one read.

## Consequences

- A nested run costs one more table (on the BEAM) or map (on JavaScript) for its length.
- A model that runs another model over sources of its own sees that model receive one content per read, wherever it runs.

## What changes for consumers

- `decisions` 0.5: none beyond ADR-0082; a run nested in the same process over other sources now reads a snapshot too.
