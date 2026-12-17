# decisions_fabric

[![CI](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

A [Fabric](https://hexdocs.pm/fabric/) agent as the recommender of a
[`decisions`](https://github.com/gleam-dream/decisions/blob/main/README.md)
point. A finished run's record already holds every tool call with its
arguments and the full result its model received; this package reads that
record as `decisions` reads a model: one read per question, each with one
content, kept as evidence, and a recommendation whose explanation names the
run. The recommendation then replays exactly, from the decisions record
alone, after Fabric no longer retains the run.

> **Breaking:** decisions_fabric 0.7.0 requires decisions 0.8 and Fabric 0.11,
> and with them json_blueprint 4. 0.6.0 was never tagged, so 0.7.0 is the
> first tag after `decisions_fabric-v0.5.0`. Its own API is unchanged from
> 0.5.0, and so are the reads it takes from a run: they come from the run's
> actions, so the status lines Fabric keeps in the transcript since 0.10 are
> never reads. Fabric 0.10 and 0.11 write run records as version 12, which a
> Fabric 0.9 node cannot read; while one still reads the store, keep writing
> version 11. See Fabric's
> [migration guide](https://github.com/gleam-dream/fabric/blob/main/docs/MIGRATION.md#migrating-from-09-to-010).

## Install

`decisions_fabric` is released by Git tag of this repository, not on Hex.

```toml
[dependencies]
decisions = ">= 0.8.0 and < 0.9.0"
fabric = ">= 0.11.0 and < 0.12.0"
decisions_fabric = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_fabric-v0.7.0", path = "integrations/decisions_fabric" }
```

## The module

| Function                                                                           | What it does                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| ---------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `read(definition)`                                                                 | A tool whose calls are reads, from its `tool.Definition`: its name, and its arguments compared as Fabric compares a `tool.read` tool's (`tool.read_key`).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `argument(definition, input)`                                                      | The argument the record names a read of `definition` asked `input` by: Fabric's `tool.read_key_of`. The `Ref.id` to find one read by, without building the key yourself.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `answered(definition, by: sources)`                                                | The same tool bound with `tool.read` to answer from `decisions` `Sources`: it asks `sources.read` with the argument `read` names, and decodes the content with the output codec. A candidate agent built with it replays an exported example from `model.recorded`.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `received(snapshot, reads:)`                                                       | The reads the finished run's model received, each once in the order first received, named `model.reference(tool, argument, result)`, with how the run ended. A run that has not finished is refused (`NotFinished`), and so is a list naming one tool twice (`ListedTwice`).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `outcome(received, output:, by:, signals:, proposing:, keeping: evidence, in: tx)` | Keeps every read's content as evidence through `model.capture`, then answers what to settle the key's try with (`decisions.Outcome`): `Recommend` of the proposal `proposing` builds around the recommendation of the output `output` decodes from how the run ended, with the signals `signals` computes from the reads received (each `#(Ref, content)`, in the order first received), the reads, and `RunAnswer(run)` or `RunAction(run, action)`; or `Failed` with the cause the application chose, or for a contradicted run. The expectation's tries decide when a failure ends the key. Settle the try with it in that same `tx`: it is not a `decisions.work` try, which runs outside any transaction. An `Error` is `EvidenceFailed(read, reason)`. Safe to deliver again. |
| `replayed(received, by: sources, output:)`                                         | A candidate run replayed over `sources` as a `decisions` model returns it: every question a listed tool's body was asked is asked of `sources` again, and a read the record does not hold fails with `NotRecorded`, so `learning.replay` lists the example as unanswered; otherwise the output `output` decodes.                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |

What counts as a read:

- A call of a listed tool whose result reached the model, with its content
  as recorded: `Succeeded`, whatever the tool's output codec reads today, or
  `Reconciled` unless it is a reconciled failure or note
  (Fabric places a reconciliation's content in the transcript), once a model
  attempt was started with it
  (`action.id.turn < snapshot.turns_used`). Fabric commits the attempt
  before it sends the request, so a runner lost in between, on a run then
  cancelled, counts results no request carried; only a failure's reads can
  hold them. A result in a last batch the run
  ended before sending (cancelled, failed, handed over on an approval) never
  reached a model.
- Not a reconciled failure or an unconfirmed note, which say there was no
  answer, as a failed call does: Fabric's `tool.reconciled` reads them as
  `Failed` and `Unconfirmed` before the tool's codec, so a reconciliation
  recorded before a codec change (`Unreadable`) stays a read.
- After a change to a tool's output codec, a content recorded before it
  that the new codec does not decode is still a read, kept as evidence and
  handed to `signals` as recorded. A candidate replaying it cannot be given
  it as the tool's output: `replayed` fails with `ReadFailed`, so
  `learning.replay` lists the example as unanswered.
- Not a call that failed (`ToolFailed`): a failed read is not remembered,
  in Fabric or in `decisions`, so a retry that then succeeds is the read.
- Not a delegation. A sub-agent's run is its own: its reads are not in this
  run's record, and the delegation's answer is not a read. When a sub-agent
  hands its call over, the explanation names this run and its delegation,
  whose reads these are; the sub-agent's call is in the run's outcome.
- Not a tool result seeded into the run's starting transcript
  (`fabric.start_with_input`): it is a message, not an action. What a run
  starts from belongs in the recommendation's context.
- After a change to a tool's input codec, a call the codec no longer
  decodes keeps its arguments as sent: two spellings of one question are
  then two reads, as they are two questions to Fabric.

Fabric 0.8 answers a `tool.read` tool's repeated question from its first
result, so a run that only 0.8 nodes touched holds one content per read. A
tool bound with `tool.bind`, a run a Fabric 0.7 node touched, or a
reconciliation followed by a fresh result can still give one read two
contents; the run's failure is then `model.Contradicted`, which
`recommendation` returns and the application records as a failed attempt.

## Admitting a run, and replaying a candidate

`test/admit_example.gleam` is the job that admits a finished run, compiled and
tested; the root README quotes it (region `fabric-admit`). In one
transaction the job expects the run's key with one try, takes it,
`recommendation` keeps the evidence and says what to record, and the job
settles the try: it recommends, or records the failed attempt, which ends
the expectation, since it allowed one try.
The key is expected in the admitting transaction, so its deadline is
counted from then and the run's output is never refused as late. With the evidence kept, the export needs no
`Archive.reads`: the record's reads resolve through the evidence. When the evidence
store fails, `recommendation` returns `EvidenceFailed(read, reason)`; rolling back what was kept
before it is the job's transaction's to do, and evidence left behind is
harmless, since it never changes and is named by its digest.

The same file holds a candidate agent as a `decisions` model (region
`fabric-replay`): its read tools are bound with `answered` over the
example's sources, and `replayed` fails it with `NotRecorded` when it asked
a read the record does not hold, so `learning.replay` lists the example as
unanswered rather than scoring a guess.

The example's signal is the balance the agent read for one account: it finds
that read by its tool and by `argument(balance(), "acme")`, and decodes the
content with the tool's output codec.

## Adopting it

**Causes to retry on.** A `Failed` outcome carries `Contradicted(read,
argument)`, which the package gives, or the cause your `output` returns;
`replayed` also passes on what its `Sources` fail with (`NotRecorded` from
`model.recorded`). Nothing else. `Contradicted` is not retryable, and a run
that ended gives the same failure every time it is read, so treat every
failure as final for that run: a fresh run is the key's next try.

**Records from before.** If your records named a read by your own argument,
such as a bare id, they differ from the canonical JSON this package names it
by. To replay them, wrap the example's `Sources` so a read asked by the
canonical argument falls back to the old argument you derive from it, and
give that `Sources` to `answered` and `replayed`. The package stays out of
it: only you know the old argument.

The rules, and why, are in
[ADR 0091](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0091-a-fabric-runs-reads-are-derived-from-its-record.md).
