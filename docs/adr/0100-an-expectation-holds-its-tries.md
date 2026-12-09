# An expectation holds its tries, and the last try's failure gives up

<a id="adr-0100"></a>

Recorded on 2026-12-09. Changes the rule table of [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094), whose retry budget stayed with the delivery layer. Builds on [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092) and [ADR-0098](0098-a-key-has-one-door.md#adr-0098).

## Decision

- **`expectation(trigger:, about:, recommend_by:, tries:)`**: every expectation says how many tries may fail before it ends. `tries` is required.
- **`Tries` is a checked type.** It lives in `decisions/tries`, low enough for the stored entry and the record to hold it, and `decisions` names it. `decisions.tries(count)` is its only constructor and refuses a count below one with `TooFewTries(count)`. `expectation` stays total, so the check happens once, where the count is configured, not in every transaction that receives a trigger.
- **The record holds it.** The `expected` entry stores `tries`, a required member of at least one, and `occurrence.Pending` has `tries`; both hold a `Tries`, so neither can hold fewer than one, and the decoder builds it through the same check. A key expected again keeps the tries its first expectation gave, as it keeps its earliest deadline: a later `expected` entry states the tries in force, not the ones asked.
- **The invariant checker holds a record to its tries (I9).** A record not begun holds no more failed attempts than its tries, and one that holds as many has ended `GaveUp` with the last one's failure.
- **One row is added to the rule table.** On an open key whose fresh try is the last (its number equals `tries`), `settle` with `Failed(failure)` writes `attempt_failed` and `expired` with `GaveUp(failure)`, with one settlement notice, and answers `Ended(GaveUp(failure))`. A stale `Failed` writes nothing, as before. `Recommend` and `GaveUp` are settled as on any open key. `GaveUp` stays, to stop early.
- **A hand-over's delegate expectation allows one try.** `take` writes it with its recommendation, so no try of it fails.
- **No helper for the last try.** Nothing outside the rule table needs to know whether a try is the last, so `attempt_tries` and `attempt_is_last` are not added.

## Why

- Every caller that wanted a budget counted failed attempts and chose between `Failed` and `GaveUp` itself: the Fabric admitting example (as "the run is the key's only try") and the migration guide's pattern. Counting from a try number is easy to get wrong by one, and two callers of one key could hold different budgets. The record already numbers tries; holding the budget beside the deadline lets the rule table end the expectation with no count outside it.
- Keeping the first expectation's tries mirrors the deadline rule: a redelivery of the trigger cannot extend, or shorten, a budget already being spent.

## Verification

- **`tries` below one is refused; the expectation stores its tries; a repeated expectation keeps the first and writes it; the checker reports a record past its tries; a failed last try gives up, with one notice, and nothing opens after it; one try ends at its first failure; a stale failure of the last try writes nothing; the last try may still recommend, and `GaveUp` still stops early; an `expected` entry without `tries`, or with none, does not decode**: `test/tries_test.gleam`.
- **The new row, cell by cell**: `rt_last_try_*` in `test/expectation_rule_table_test.gleam`.
- **An expectation without tries, `Tries` built by hand, and a bare count, for an expectation, a stored `expected` entry or a record not begun, do not compile**: `fixtures/negative/`.
- **Eight workers failing one key whose tries are the goal give it up once, with one notice, on OTP and PostgreSQL**: S21d. **The random walks give some keys few tries and model the last one's failure**: S20 in `test/expectation_property_test.gleam`. **`isolated.recommend` answers the last try's failure as given up**: `integrations/decisions_otp/test/isolated_test.gleam`.

## Alternatives

- **`expectation` returns a `Result`.** Rejected: the expectation is built in every transaction that receives a trigger, where a configuration error has no good answer; a checked `Tries` is validated once where the count is read.
- **Optional tries, unlimited by default.** Rejected: an expectation with no budget leaves the count to the caller, the state this decision removes.
- **Let a later expectation change the tries.** Rejected: a redelivery would reset the budget being spent.

## Consequences

- Every `expectation` call names its tries, and every stored `expected` entry holds them.
- The `decisions_otp` runtime's `Config.attempts` is unchanged: it counts failed deliveries of a job before the job is set aside, not tries of a key.

## What changes for consumers

- `decisions` 0.6: `expectation` takes `tries:`; `Tries`, `tries`, `TriesError` (from `decisions/tries`); `entry.Expected.tries` and `occurrence.Pending.tries`, each a `Tries`; invariant I9. No storage migration: 0.6 is a fresh baseline.
