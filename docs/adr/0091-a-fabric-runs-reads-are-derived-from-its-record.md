# A Fabric run's reads are derived from its record

<a id="adr-0091"></a>

Recorded on 2026-12-05. Supersedes, for Fabric only, [ADR-0004](0004-fabric-llm-wire-and-relay-stay-recipes.md#adr-0004)'s rule that no package depends on Fabric; llm_wire and Relay stay recipes. Keeps [ADR-0009](0009-record-the-reads-a-model-received-observed-by-default.md#adr-0009)'s rule that the record holds the reads a model received, and builds on [ADR-0082](0082-a-run-reads-a-snapshot.md#adr-0082), [ADR-0089](0089-the-library-names-a-read.md#adr-0089) and [ADR-0090](0090-reads-and-examples-hold-their-invariants-by-type.md#adr-0090).

## Decision

- **A package of its own.** `decisions_fabric` (`integrations/decisions_fabric`) depends on `decisions >= 0.5.0 and < 0.6.0` and `fabric >= 0.8.0 and < 0.9.0` from Hex, and on `json_blueprint` to read a tool's input codec. Neither core depends on the other or on it, and neither changes. It is released by Git tag, `decisions_fabric-v<version>`, from 0.1.0.
- **The reads come from the finished run's record.** An agent's tools run in Fabric's processes, outside `model.run`, so nothing observes them. Fabric 0.8 keeps every call with its arguments and the full result text its model received, and answers a `tool.read` tool's repeated question from its first result (Fabric's ADR 0029). `received(snapshot, reads:)` takes, for each action of a tool the application lists with `read(definition)`, whose result reached the model, `model.reference(name: tool, argument:, content: result)`, each read once, in the order first received (the record's action order: turn, then the reply's order).
- **Which results were received.** `Succeeded`, and `Reconciled`: Fabric places a reconciliation's content in the transcript and says a consumer deriving what the model received treats it as received. Not `ToolFailed`, though the model saw its text: a failed read is not a read on either side (`decisions` never records a source's failure as a read, ADR-0082; Fabric never recalls a failure), so a retry that then succeeds is the run's one read, as it is under `model.run`. Not a denied, rejected, withdrawn, handed-over or limited call, which ran no body. Not a delegation (an action with a child run), whatever its tool is listed as: a sub-agent's run is its own, its reads are in its own record, and the delegation's answer is not a read. The scope is one run.
- **The argument is the arguments as Fabric compares them.** The call's arguments decoded with the definition's input codec, encoded again, every object's keys sorted at every level, as text; Fabric's ADR 0029 states this rule, and `fabric/tool.read` documents it. So two spellings of one question are one read, and a call Fabric recalled (`recalled_from`), whose arguments are equal to its origin's and whose content is its origin's, is the same read and collapses onto it with no rule of its own. Arguments the definition no longer decodes are named as the model sent them.
- **One rule for what is left.** Where the record still gives one read two contents (a tool bound with `tool.bind`, a run a Fabric 0.7 node touched, a reconciliation followed by a fresh result), `received` fails with `model.Contradicted(read, argument)` and keeps no reads, as a run that receives two contents does in `decisions/model` (ADR-0090). Nothing is dropped, renamed or chosen between.
- **Evidence at admission.** `capture(received, into: evidence, in: tx)` keeps each read's content through `model.capture`, under the reference the record names it by, in the transaction that recommends or records the failure. So a card and `learning.example` resolve the record from the application's evidence after Fabric no longer retains the run, and `Archive.reads` is not needed: it returns `[]`. It reads before it writes, so a job delivered again writes nothing whatever the adapter's `put` does with a repeated reference; a reference that holds another content is refused, since a reference names one content.
- **The explanation names the run.** The vocabulary's own shapes: `RunAction(run, action)` naming the handed-over action when the run ended `HandedOver`, and `RunAnswer(run)` otherwise.
- **The recommendation.** `recommendation(received, output:, by:, signals:)` takes the output the application decoded from the run's answer or its handed-over call, or the cause it chose when it has none, and returns the `Recommendation` with the reads and the explanation, or the `Failure` with the reads received before it. Signals, the recommender and how a run's ending maps to a cause stay the application's.

## Why

- Every application with a Fabric recommender wrote this mapping by hand: `payout_desk` wrapped each read tool's result in an envelope of evidence references, captured evidence inside its tools through a `Sources` of its own, and collected the references from the run's succeeded actions. The run record already holds what that machinery reconstructed, and since Fabric 0.8 it holds one content per `tool.read` question, so the mapping is a pure function of the record that every such application would otherwise repeat.
- Deriving the argument from the tool's input codec, as Fabric does, makes the record's read the question Fabric answered once: a recalled call cannot become a second read, and no normalisation of the package's own can disagree with Fabric's.
- Capturing at admission, rather than inside the tools, keeps the tools plain `tool.read` handlers and puts the evidence in the transaction that names it, so a record never names evidence that was not kept, and Fabric's retention never decides what a record can resolve.

## Alternatives

- **Keep it a recipe in each application** (ADR-0004). Rejected: the recipe is the same derivation in each application, and its rules (which states are received, how arguments are spelled, what a recall is) are exactly what an application gets wrong.
- **Use Fabric's own argument key.** Fabric computes it in an internal module (`fabric/internal/tool.recall_key`), which this package must not import. The package rebuilds it from public parts, `tool.input_codec` and `json_blueprint`, with the sort written out; a public `tool` function for it would remove the copy.
- **Count a `ToolFailed` read.** The model saw the text. Rejected: a transient failure followed by a success, the case ADR-0009 exists for, would then contradict, and `decisions` does not record a source's failure as a read anywhere else.
- **Pick the first content where two remain.** Rejected: it hides that the run read two worlds, which a replay cannot reproduce (ADR-0083).
- **Capture inside the tools**, as `payout_desk` did. Rejected: it needs a decisions transaction inside Fabric's processes and stores evidence for calls the model never received.
- **Map a run's ending to a cause in the package.** Rejected: whether a cancelled run or a provider failure is worth another run is the application's decision, and the package would hide it behind a table.
- **Include a sub-agent's reads.** Rejected: the child run is its own run with its own world, and its answer, which the parent received, is not a read.

## Consequences

- A read's argument is the canonical JSON of the call's arguments, such as `{"order":"o-1"}`, not a bare id. A candidate replayed with `model.recorded` reads with that argument.
- An application lists its read tools by their definitions; a tool it leaves out is not on the record.
- A run that only Fabric 0.8 nodes touched, with every read tool bound with `tool.read`, never fails with `Contradicted` here.

## What changes for consumers

- `decisions_fabric` 0.1.0: `read`, `received`, `reads`, `capture`, `recommendation`; the types `Read` and `Received`. Nothing changes in `decisions` or in the other integrations.
