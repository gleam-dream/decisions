# `decide` records the refusal in the verdict's transaction

<a id="adr-0107"></a>

Recorded on 2026-12-24. Replaces the second transaction and the rollback token of [ADR-0010](0010-keep-failed-attempts-and-rolled-back-refusals-on-the-record.md#adr-0010) and the part of [ADR-0027](0027-a-refusal-is-recorded-once-and-a-failed-attempt-once-per-call.md#adr-0027) on `record_refusal`.

## Decision

- `decide` and `decide_bundle` answer `Ok(VerdictStands(occurrence))` when the verdict stands and `Ok(VerdictRefused(refusal, occurrence))` when the policy or the release refused it. On `Error(refusal)` the caller rolls the transaction back, as for every verb, and then nothing is recorded. A handler that hands over, returns, recalls or consults runs after the append, so a host that commits after its `Error` keeps half an act.
- `VerdictRefused` carries a `VerdictRefusal`: `ToolRefused(reason)` or `PolicyDenies(reason)`. Both leave `Refusal`, so a refusal that `decide` recorded and one that ends the transaction have different types.
- The names follow the record: the entry of a refused verdict is `verdict_refused`, and `TurnedDown` already means, in `occurrence.Account`, that a person rejected the occurrence.
- The verb appends the `verdict_refused` entry in the caller's transaction, under the lock it took when it loaded the record. The same verdict refused for the same reason on the same showing appends nothing more, also through another surface. When the policy denied it, the version of the policy counts too: a newer version that denies for the same reason is a new entry. A card opened again is a new showing, so a retry that opens it records the refusal again; a retry that resumes from the ticket does not. A bundle judgment that hands an item over is stored as an approval of the list it leaves, so on one showing a denied hand-over and a denied judgment that keeps the item are one entry.
- The tool still runs in the port's savepoint (`atomically`), and a refusal undoes what the tool wrote. The lock is older than the savepoint, so it is kept. The port does not change.
- `record_refusal`, `Rollback`, and `decide`, `decide_with`, `Undecided` and `describe` of `decisions_postgres` are removed. A verdict is a body given to the store's `transaction`, like any other verb.
- `reject_bundle`, `review` and the bundle reviews keep their answer: they ask no policy and run no tool.

## Known costs

- Rows that the host wrote before the verdict in the same transaction commit beside a refusal. A host writes what depends on the verdict after `VerdictStands`.
- A host that turns `VerdictRefused` into an error of its transaction rolls the refusal back with it.
- Several verdicts in one transaction no longer undo each other when one is refused. A host that wants all or none turns `VerdictRefused` into an error and loses that refusal's entry.

- A gated tool that gives a verdict at another desk and ignores the answer, as in `open_and_decide(inner, tx, ..) |> result.replace(Nil) |> result.map_error(decisions.stop_for)`, releases its own output although the inner verdict was refused. It compiled before, when the refusal was an error that stopped the outer release, and it compiles now. The tool must write the branch `Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) -> Error(Refuse(reason))`. When the outer tool then refuses, its savepoint takes the inner refusal back; the outer record keeps the outer refusal.

## Rationale and alternatives

- With a second transaction, a caller that forgot `record_refusal` lost the attempt, and nothing said so. No example called it, and only `decisions_postgres` had a helper.
- **The strongest argument against this decision:** `Ok` now has two meanings. Code that ignores the answer of `decide`, for example with `result.replace(Nil)`, compiles and treats a refused verdict as one that stands, and the host's earlier rows then commit. Before, the error rolled them back unasked. It was accepted because every caller that uses the occurrence must match on `VerdictStands` or `VerdictRefused`, and because a forgotten refusal now shows on the record, where before it was lost.
- **A function `give(desk, in:, lift:, act:)` over a second savepoint** was rejected. It kept the host's rows out of a refused verdict by undoing them, and that savepoint made most of its rules. PostgreSQL gives back a lock taken inside a savepoint, so another transaction could come between the undo and the entry. A card opened inside had to be recorded a second time. The port changed. A refusal could still be lost, with an answer that said it was kept, when the host's own transaction ended in the error or when one `give` ran inside another.
- **Keeping both refusals in `Refusal` under `VerdictRefused`** was rejected: a caller would have to handle a store failure in a place where it cannot occur.

## Verification

- `test/refused_verdict_test.gleam`, and the refusals in the use-case tests, over the memory store; `refused_verdict_test` of `decisions_otp`; `behaviour_test` and `bundle_test` of `decisions_postgres`, where a second verdict waits on the record's lock until the refusal is committed.
- The fixture `use_a_verdicts_answer_as_an_occurrence` fails to compile.
