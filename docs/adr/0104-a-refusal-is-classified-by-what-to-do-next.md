# A refusal is classified by what to do next

<a id="adr-0104"></a>

Recorded on 2026-12-22. Replaces the names of the classes in [ADR-0039](0039-refusals-are-classified-by-four-meanings.md#adr-0039). Which refusal belongs to which class is unchanged.

## Decision

- `decisions.disposition(refusal)` answers a `Handling`: `Redeliver`, `Backoff`, `SetAside` or `Drop`. The type `Disposition` and its variants `Transient`, `Retry`, `Poisoned` and `Final` are removed.
- `decisions.handling(failure)` is the refusal's disposition for `DeskRefused`, and `Backoff` for `ApplicationFailed`.

## Rationale and alternatives

- The two types had four variants each, mapped one for one, so a reader learned two names for one meaning and both runtimes used only one of them.
- Keeping `Disposition` and removing `Handling` was rejected: an application's own failure has a handling and is not a refusal, and `Retry` did not say whether the attempt is counted.

## Verification

- `test/adapter_feedback_test.gleam` names the class of every refusal; `test/application_feedback_test.gleam` checks one of each through `handling`.
