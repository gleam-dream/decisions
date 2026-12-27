# A consult handler fails like the other handlers

<a id="adr-0108"></a>

Recorded on 2026-12-27. Extends to the consult handler what [ADR-0035](0035-one-handler-failure-type-for-both-runtimes.md#adr-0035) and [ADR-0078](0078-a-bundle-is-pre-judged-per-item-and-may-hand-an-item-to-a-delegate-point.md#adr-0078) say of the others.

## Decision

- The handler given to `decisions.consulting` returns `Result(Nil, HandlerFailure)`, as the handlers of a hand-over, a recall and a return do. It returned a text on failure.
- The verb answers `ConsultFailed(point, reason)` for a failure of the handler. A refusal of the consulted desk that says to redeliver is answered as it is.

## Rationale and alternatives

- A text cannot say that the consulted desk's store was only busy. Every such consult was `ConsultFailed`, which a runtime counts, so enough short lock waits set the job aside for an operator although nothing was wrong.
- Returning the inner refusal unchanged in every case was rejected: a refusal such as `NotAwaiting` speaks about the consulted record, and `disposition` would drop the consulting record's job for it.

## Verification

- `test/corrections_test.gleam`, `a_consulted_desks_refusal_keeps_only_try_again_test`.
