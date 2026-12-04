# A run reads a snapshot: one content per read within one run

<a id="adr-0082"></a>

Its rule that only the outermost run in a process takes a snapshot is superseded by [ADR-0087](0087-every-run-takes-a-snapshot.md#adr-0087): every run takes one.

Recorded on 2026-12-03. Supersedes the replay limit and the open question of [ADR-0079](0079-a-run-keeps-what-it-received.md#adr-0079), and keeps [ADR-0009](0009-record-the-reads-a-model-received-observed-by-default.md#adr-0009)'s rule that the record holds the reads a model received.

## Decision

- **Within one run, a read answers with the content it gave first.** The outermost `model.run` hands its model a snapshot of the `Sources` it was given: a read of a name and argument that already answered answers again with the same content, whoever makes it. That holds for a later stage of a cascade, for a model run inside the model (observed or reporting), for an agent's tool that reads through the `Sources` from a process of its own, and for `decisions_otp`'s `isolated.model` child, because the snapshot travels in the `Sources` the model was handed. A run inside a run in the same process reads through the outer snapshot; a run in another process takes its own over sources that read through the outer one, so it answers with what the outer one answered.
- **A read that failed is not remembered.** A retry receives what the source answers then, and only what was received is recorded (ADR-0009).
- **A model that must see a value change within one run varies the argument**, such as `read("job", id <> "#3")`: another argument is another read.
- **A read made after the run ended falls through.** The source answers it, and nothing remembers or records it, as before.
- **Replay by name and argument is then exact.** A record a 0.5 run wrote holds one content for each read, so `model.recorded` answering a read by its name and argument gives every reader of the run, every stage of a cascade included, what it received. `Sources` and `model.recorded` stay pure: the snapshot lives only for the run that took it.

## Why

- ADR-0079 left a stated limit: when one run received two contents for one read, a replay fed the earlier reader the later content (or, with a read made before a cascade, the earlier content to the later reader), so a recorded cascade could replay to a different answer. Its open question proposed answering the n-th read with the n-th recorded one, which needs state in `Sources`, an order between a stage's reads and the recommendation's that the record does not keep, and a second representation of what a model read.
- A model's reads describe the world it decided on. One run seeing two worlds is rarely intended, and when it is (a poll), naming each poll makes the record say so.
- Removing the case removes the limit: no ordering needs to be stored, and no reader of the record needs to reason about it.

## Alternatives

- **The n-th read answers with the n-th recorded one** (ADR-0079's open question). Rejected: it needs state in `Sources`, it needs the order between an abstention's reads and the recommendation's, which the record does not keep, and it leaves a run free to receive two contents for one read, which is the source of the ambiguity.
- **A snapshot per model rather than per run.** Rejected: two stages of one cascade, or a model and the cascade it runs, would still receive two contents, which is the case to remove.
- **Memoise failures too.** Rejected: a read that failed was not received, and a retry after a transient failure is the case ADR-0009 exists for.
- **A snapshot that outlives the run.** Rejected: on the BEAM it is a table the run owns; keeping it would leak one per run. A read after the run is not recorded in any case.
- **A field on `Sources` naming the snapshot.** Rejected: every application that builds `Sources` would name it. The read function the model is handed already carries it.

## Consequences

- A model that read one name and argument twice and relied on seeing a change within one run sees the first content both times. It must vary the argument.
- The snapshot holds one content per distinct read for the length of the run; the reads themselves are still recorded as received.
- A record written before 0.5 can still hold one read with two contents. This decision does not change how such a record replays: the last content answers, as ADR-0079 states.

## What changes for consumers

- `decisions` 0.5: `model.run` reads a snapshot. No type changes. A model that polls varies the argument.
