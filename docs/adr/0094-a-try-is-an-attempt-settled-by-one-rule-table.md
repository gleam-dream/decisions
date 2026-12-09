# A try is an attempt numbered by the record and settled by one rule table

<a id="adr-0094"></a>

`withdraw_expectation` is replaced by the outcome `Abandon(reason)`, one column more in the rule table, which ends an open key fresh or stale ([ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101)).

Its subject check on `settle` and the hand-over's `KeyExpected` refusal are replaced by [ADR-0098](0098-a-key-has-one-door.md#adr-0098): a proposal names no subject, and a hand-over on an expected key is refused `KeyTaken`.

Its retry budget moves to the expectation with [ADR-0100](0100-an-expectation-holds-its-tries.md#adr-0100): `expectation` takes `tries`, and the failure of the last try ends the expectation `GaveUp`, one row more in the rule table.

Recorded on 2026-12-06. Supersedes the failed attempt of [ADR-0010](0010-keep-failed-attempts-and-rolled-back-refusals-on-the-record.md#adr-0010) and of [ADR-0027](0027-a-refusal-is-recorded-once-and-a-failed-attempt-once-per-call.md#adr-0027), and the signature of `expect` in [ADR-0050](0050-a-trigger-is-admitted-before-the-model-runs.md#adr-0050). Builds on [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092) and [ADR-0093](0093-an-expectation-has-two-deadlines.md#adr-0093).

## Decision

- **`expect(desk, tx, key:, expectation)` answers a `Standing`**: `Open(Attempt)`, `Recommended(Occurrence)` or `Ended(ExpiryCause)`. The type is closed, so an application cannot invent a fourth state. `expectation(trigger:, about:, recommend_by:)` is the only constructor of an `Expectation`, which is opaque: there is no expectation without an end. `Within(duration)` is counted on the store clock read after the key's lock; `At(instant)` is taken as given. `decided_by(expectation, at:)` adds the decision deadline and brings a later `recommend_by` to it. A deadline beyond the year 9999 is refused `BadDeadline`.
- **Again on a key**, `expect` gives the most informative true answer. A key that ended answers `Ended(cause)`, a key recommended answers `Recommended(first)`, whatever the trigger. Another subject is refused `ExpectedOtherwise(trigger, subject)` in every state; another trigger only while the key is open, since a different trigger under one key is a key collision and refusing protects the record. With the same trigger and subject it writes only an earlier deadline.
- **An `Attempt` is a value, numbered by the record**: one more than the failed attempts when it was made (`attempt_number`), with the instant its expectation lapses (`attempt_due`). It is opaque, made only by `expect`, `attempt` and `settle`, never stored, and not a lease: two holders of one number may both run.
- **`settle(desk, tx, attempt:, with: Outcome)` re-checks everything under the key's lock** and applies one table. `Outcome` is `Recommend(Proposal)`, `Failed(Failure)` or `GaveUp(Failure)`. The count is the failed attempts on the record; a try is fresh when its number is the count plus one, stale otherwise.

| The key                                             | Recommend (any number)                                                    | Failed                                                                   | GaveUp                                                                                          |
| --------------------------------------------------- | ------------------------------------------------------------------------- | ------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------- |
| open                                                | recorded, the policy runs: `Recommended`                                  | fresh: the attempt, `Open(count + 2)`; stale: nothing, `Open(count + 1)` | fresh: the attempt and the ending; stale: the ending only; `Ended(GaveUp(failure))`, one notice |
| open, `recommend_by` passed, its expiry not written | the expiry and the recommendation, which starts `Expired(DeadlinePassed)` | the expiry: `Ended(DeadlinePassed)`                                      | the same as Failed                                                                              |
| lapsed, withdrawn or given up                       | recorded, starts `Expired(cause)`: no policy, no second notice            | nothing: `Ended(cause)`                                                  | nothing                                                                                         |
| superseded                                          | nothing: `Ended(Superseded)`                                              | nothing                                                                  | nothing                                                                                         |
| recommended                                         | nothing: `Recommended(the first)`                                         | nothing                                                                  | nothing                                                                                         |

- Exactly one `recommended` entry per key, the first, whatever the try's number. A late recommendation is inert. `settle` checks the proposal's subject against the expectation (`ExpectedOtherwise`), not its trigger, which is the occurrence's own. An attempt of another point is refused `UnknownOccurrence`.
- **A hand-over's key is the library's.** `expect`, `attempt`, `settle` and `withdraw_expectation` refuse a delegate occurrence's key with `ReservedParent(bundle)`, and `take` refuses a key an application expected first with `KeyExpected`, so no delegate begins on an expectation that could end without returning to its bundle; `return_of` still returns, unjudged, any delegate that began expired.
- **`attempt(desk, tx, key:)`** answers the standing and the next try; it and `settle` write the missing expiry of a record whose `recommend_by` passed while its wake-up was lost or late. **`withdraw_expectation(desk, tx, key:, reason:)`** ends an open expectation `Withdrawn(reason)` with one notice. A key nothing expects is refused `NotExpected`, `Retry`: its expectation may not have committed yet.

## Why

- Every consumer wrote "expect, run, admit or record a failure, retry numbered by the attempt count, give up, wait for the deadline", each with its own bugs: a redelivered job recorded a failure twice, because `record_failure` recorded one attempt per call and could not tell a repeat from a new try; a good output arriving after another holder's failure was lost or doubled.
- Numbering the try from the record, and writing a failure only for the fresh number, makes a redelivery that holds the same number write nothing without a lease, a token or a stored identity; a delivery that takes its try after a failure committed holds the next number, and its failure is the next attempt. However many holders of one number race, the record keeps at most one failed attempt per number and at most one recommendation per key; a failure and the recommendation may share a number, since a recommendation is taken whatever its number (below).
- One table is the whole contract, checked cell by cell (63 cells), by a property walk against a reference model of the table, and by real races on both stores; nothing else decides what a try writes.
- The first recommendation wins whatever its number, so a slow good output is never lost to a newer failure, and never doubled by a newer success.

## Alternatives

- **A lease or token per try, stored.** Rejected: it adds state that must expire and be cleaned up, and a crashed holder's lease blocks the next; a number derived from the record needs neither.
- **Refuse a recommendation from a stale try.** Rejected: it would throw away good outputs that raced a failure.
- **Let a give-up from a stale try write nothing.** Rejected: the application decided to stop; the ending must happen, and it carries its own failure (ADR-0092).
- **Refuse another trigger on an ended key.** The prototype did. Rejected: the key's ending is the true answer, and a refusal there sent a caller to look for a collision that no longer matters.

## Consequences

- The retry budget, backoff and scheduling stay with the delivery layer (the OTP runtime, Grind); the core decides only what a try writes.
- A try is taken before the work it stands for runs, never in the transaction that settles it: taken there, every settle would find its own number fresh, and one job delivered twice would record two failures. `decisions_otp/isolated.recommend` takes it, runs the model outside any transaction and settles it; a worker wraps the same three steps.
- An application that called `record_failure` without `expect` now expects first: a failed try needs an expectation.
- A failed attempt on the record is `occurrence.FailedAttempt` (formerly `occurrence.Attempt`), so the two kinds of attempt have two names.
- `attempt_due` is the record's `recommend_by` when the attempt was made; an earlier `expect` afterwards makes it stale, and `settle` judges by the record.
