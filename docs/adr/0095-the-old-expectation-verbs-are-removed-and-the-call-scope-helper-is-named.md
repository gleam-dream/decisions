# The old expectation verbs are removed, and the call-scope helper says its scope

<a id="adr-0095"></a>

`isolated.recommend` is replaced by `decisions.work` with `isolated.try` ([ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101)).

Its reading of records the removed verbs wrote is superseded by [ADR-0097](0097-0-6-is-a-fresh-baseline-with-no-upgrade-path.md#adr-0097). Its `KeyExpected` refusal is replaced by [ADR-0098](0098-a-key-has-one-door.md#adr-0098): `recommend_once` takes the key's expectation and is the one door to a key.

Recorded on 2026-12-06. Builds on [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094).

## Decision

- **Removed, with no shims**: `expect` with a trigger and a subject and no deadline, `expect_until`, `record_failure` and `record_failure_with`. Their names do not compile; each has a compile-negative fixture. `expect` keeps its name with the new signature: it takes an `Expectation`, which always carries `recommend_by`.
- **`model.retryable` is `model.repeat_may_differ`**: whether repeating the same call, the same model on the same context and sources, may give a different answer. Its documentation says that it says nothing about a fresh attempt, which may read another context or run another model, nor about the expectation, which ends only when the application settles a try `GaveUp`, withdraws it, or its `recommend_by` passes.
- **An expected key has one door.** A key that has an expectation, open or ended, is recommended only by settling its try, which checks the proposal's subject against the expectation; `recommend_once` on it is refused `KeyExpected`, `Poisoned`: the caller uses the wrong verb, and the trigger still waits for its try, so the job is set aside rather than dropped. `recommend` and `recommend_once` on a key nothing expects work as before, for the plain synchronous case. A late recommendation therefore comes only from a try taken before the expectation ended.
- **What a try needs**: a failed try is recorded only as a try of an expectation (`attempt`, then `settle`). `decisions_otp/isolated.recommend` settles a failed model's try that way, so it is refused `NotExpected` on a key nothing expects. `decisions_fabric`'s admitting example expects the run's key and settles its one try, giving up on a failed run.

## Why

- `recommend_once` beside `settle` was a second, looser door: expect a key about Ana, `recommend_once` it about Bob, and the expectation's own redelivery was then refused `ExpectedOtherwise`, Final, and its admission dropped.
- A deadline-less `expect` left a request pending for ever, and `expect_until` and the old `expect` were two doors to one concept. Two ways to record a failure (`record_failure` and `settle`) would keep the bug `settle` exists to remove: a repeat recorded twice.
- `retryable` was read at the wrong scope: applications took "a retry may help" to mean "keep the expectation open", and kept a request alive after the model declined. The new name and its documentation say exactly what it answers.

## Alternatives

- **Deprecate the old verbs for a release.** Rejected: the owner's rule is simplicity over compatibility; a deprecated verb that writes the old shapes would keep both behaviours alive, and 0.6.0 is a breaking release anyway.
- **Delete the call-scope helper.** Rejected: whether a call can answer differently is a fact about the cause that every delivery layer needs, and it belongs beside the causes.

## Consequences

- An application moves to `expect` with a deadline, `attempt` and `settle`; the migration guide shows each change.
- A record written by the removed verbs still decodes and folds: 0.6.0 reads every 0.5.0 entry as written (ADR-0093).
