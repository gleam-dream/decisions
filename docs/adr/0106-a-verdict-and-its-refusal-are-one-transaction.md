# A verdict and its refusal are one transaction

<a id="adr-0106"></a>

Recorded on 2026-12-23. Replaces the second transaction and the rollback token of [ADR-0010](0010-keep-failed-attempts-and-rolled-back-refusals-on-the-record.md#adr-0010) and the part of [ADR-0027](0027-a-refusal-is-recorded-once-and-a-failed-attempt-once-per-call.md#adr-0027) on `record_refusal`. Replaces the port's `atomically` of [ADR-0005](0005-the-port-requires-an-absence-lock-a-savepoint-and-a-rich-head.md#adr-0005) and [ADR-0067](0067-the-port-carries-the-tools-answer-typed.md#adr-0067).

## Decision

- A verdict is given with `decisions.give(desk, in:, lift:, act:)`. `act` opens or resumes the card, writes the host's rows and returns an answer: `with_verdict`, or `with_judgment` and `with_rejection` on a bundle. `decide`, `decide_bundle`, `reject_bundle`, `record_refusal` and `Rollback` are removed, and `decide` and `decide_with` of `decisions_postgres`.
- After `give`, a refusal by the policy or the tool is on the record in the caller's transaction, or the answer is an error that says it is not. It lasts if that transaction commits.
- `act` and the verdict run in one savepoint. A refused verdict is undone with the host's rows, and its `verdict_refused` entry is written in a second savepoint. The same verdict refused again on the same showing, for the same reason, appends nothing.
- A card opened inside `act` is undone too, so its showing is recorded again beside the refusal. When the record holds an entry the card did not show, nothing is recorded and the answer is `StoreFailed(Contended)`.
- The port opens a savepoint and says how to undo and release it (`savepoint`). The core runs the body, in `store.atomically`.

## Rationale and alternatives

- A second transaction for the refusal was the caller's to remember, and each store or application that had no helper for it lost refusals without a word. A caller in a transaction of its own could not use the helper at all.
- Committing the refusal by returning `Ok` from the transaction, with no savepoint, was rejected: the host's rows would commit beside a verdict that was not taken.
- Leaving the savepoint's body to the port was rejected: its type fixed the body's answer to the tool's, so `give` could not use it, and each adapter wrote the same handling of an error and a raise.
- Going back to a savepoint gives back its locks on PostgreSQL, so another transaction can come between the undo and the entry. Holding the lock before the savepoint would need the occurrence's id before `act` runs, which a host that opens its card there does not give. A host that knows the id closes the gap itself: it reads the record in `in`, before the body.

## Verification

- `test/give_test.gleam`, and `give_test` of `decisions_otp` and `decisions_postgres`, give a refused verdict, a batch, a raise, a failed write and a card opened inside `act` on each store. `decisions/conformance` checks the savepoint of any store.
