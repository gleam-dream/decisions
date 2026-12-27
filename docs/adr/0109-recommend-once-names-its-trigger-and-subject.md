# `recommend_once` names its trigger and subject, not an expectation

<a id="adr-0109"></a>

Recorded on 2026-12-27. Replaces the `expectation:` argument that [ADR-0098](0098-a-key-has-one-door.md#adr-0098) gave `recommend_once`. Every record still begins with its expectation.

## Decision

- `recommend_once(desk, tx, key:, trigger:, about:, proposal:)`. `Input.Recommending` of `turn` holds the same three values.
- On a key that holds nothing, the library writes an expectation that is due at that instant with one try, beside the recommendation, as `take` does for a delegate.
- An expected key keeps the deadlines and the tries `expect` gave it. `recommend_once` checks the trigger and the subject, settles the open try, and writes no expectation.

## Rationale and alternatives

- An expectation says that a recommendation must exist by an instant. A caller that brings the recommendation has nothing to promise, and still had to invent a deadline and a number of tries. On a new key they had no effect.
- On an expected key the invented deadline did have an effect. One that had passed ended the expectation, and the recommendation in the same call was dropped. The same call on a new key was recorded.
- Ignoring the deadline on an expected key and keeping the argument was rejected: the caller would still write two values that say nothing.

## Consequences

- `recommend_once` no longer brings an open expectation's deadline nearer: `expect` does. It no longer gives a decision deadline through `decided_by`: `valid_until` on the proposal does.
- The stored `recommend_by` of a record made in one call is the instant of the call. No stored record changes.

## Verification

- `test/one_door_test.gleam`: a new key is due now and never late, an expected key keeps its own expectation, and one past its own deadline has ended.
