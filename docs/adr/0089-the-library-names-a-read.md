# The library names a read; a source returns its content

<a id="adr-0089"></a>

Recorded on 2026-12-03. Builds on [ADR-0082](0082-a-run-reads-a-snapshot.md#adr-0082) and [ADR-0083](0083-an-example-replays-exactly.md#adr-0083), and keeps [ADR-0009](0009-record-the-reads-a-model-received-observed-by-default.md#adr-0009)'s rule that the record holds the reads a model received.

## Decision

- **`Sources.read(name, argument)` returns the content only.** The library names the read from the call: `Ref(kind: name, id: argument, revision: digest(content))`, given by `model.reference`. `model.Captured` is deleted.
- **`model.capture(evidence, tx, name:, argument:, fetch:)` stores the content under that reference** and returns the content, so a source built on it keeps evidence the record can resolve.
- **One rule for a read the run answered, alone or nested.** A read a model reports, or names without having observed it, whose name and argument the run answered must be the reference the library gave that answer; at another revision it contradicts what the run received, and the run fails with `model.Contradicted`. The library cannot tell a model's own name for the same content from a wrong content, so it decides by what it knows: the revision differs. Nothing is renamed. No source, model or example in the repository reports a read the run answered under a name of its own, so none breaks.
- **A read the run answered keeps the library's name.** An observed model that also names a read it made, by its name and argument, at a revision of its own, keeps the observed read in its observed place; the named one is dropped, so the record names what the model received and the evidence `capture` stored resolves it.
- **The export's read is its reference.** `learning.Read`, which held a name and an argument beside a reference with the same two facts, is deleted: `Example.reads` pairs a `Ref` with its content and `Archive.reads` returns `Ref`s. The `decision-example.v2` document is unchanged: its `name` and `argument` are the reference's kind and id.

## Why

- The snapshot keyed a read by the call's name and argument, while the record and a replay keyed it by the reference the source returned, and nothing checked that they agreed. A source answering `read("rate", "today")` and `read("rate", "2026-12-03")` with `Ref("rate", "2026-12-03", …)` put two contents under one replay key: the snapshot saw two reads, the replay one.
- Deriving the reference from the call makes the mismatch impossible to write, rather than checked somewhere: there is one identity, and the library builds it.
- Every source in the repository, the examples and both integrations named its reads by the call already; none needed another identity, so nothing is lost.
- The revision is the content's digest, which `capture` already gave; a source no longer chooses it.

## Alternatives

- **Check, in `run`, that the returned reference names the call.** Rejected: a check at one function, and a failure mode for every source, where the type can remove the case.
- **An escape hatch for a source that names a different reference.** Rejected: no source needs one, and it would reopen the mismatch.
- **Keep `learning.Read` and derive its name and argument.** Rejected: a second type for one fact.

## Consequences

- A source that kept evidence under a revision of its own (a version number) keeps it under the digest instead; its resolver resolves by the library's reference.
- A record written before 0.5 keeps the revisions its sources gave; a replay of it answers by name and argument and gives the candidate's reads the digest of the content.
- The export compares references first and resolves only two references to one read, so a 0.4 record with a second revision the archive lacks is still refused with `TwoContents` before any `MissingContent`. Two references are one read when both resolve to one content: an archive that returns, for a 0.4 record, the reference the library gives the read (`model.reference`) where the record holds the 0.4 source's revision names one read, kept under the record's reference, when both resolve to one content.
- Two processes racing on a first read can each store evidence; the one whose content lost is named by no record (ADR-0087).

## What changes for consumers

- `decisions` 0.5: `Sources.read` returns `Result(String, Failure)`; `model.Captured` and `learning.Read` are removed; `model.reference`; `model.capture` takes `name:` and `argument:` and returns the content; `Archive.reads` returns `List(Ref)`; `Example.reads` is `List(#(Ref, String))`.
