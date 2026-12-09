# The OTP runtime admits a trigger with its expectation and ends what it sets aside

<a id="adr-0097"></a>

Recorded on 2026-12-08. Builds on [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092) and [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094).

## Decision

- **One path from an expected key to a settled try.** `decisions_otp/worker.work(desk, in:, source:, key:, try:)` takes the key's next try in one transaction, runs the application's try outside any transaction, and settles what it came to in another. `isolated.recommend` and `recommend_when` take the same path, written once in an internal module; they differ only in what the try is (an isolated model) and in what they answer.
- **A try says what it came to**: `Ran(outcome)` settles `Recommend`, `Failed` or `GaveUp`; `NotStarted(reason)` writes nothing, so the delivery is tried again; `Stop(reason)` withdraws the expectation with the reason, for a key that must not be tried again for a reason that is no failure of a try. `worker.handled` turns what a delivery came to into the runtime's `Result(Nil, HandlerFailure)`: done when the key is recommended, ended or stopped, an application failure when the try failed and the key stays open or the try did not start.
- **`runtime.submit(backlog, tx, desk, key:, expecting:, payload:)` admits a trigger** in the caller's transaction: it expects the key with the caller's `Expectation`, whose `recommend_by` is the trigger's deadline, and submits the job only when the key was not expected before and is open now. Every trigger it admits has an expectation, and a repeat submits nothing. The deadline is the caller's; the runtime's configuration has no deadline of its own.
- **A trigger set aside ends its key's expectation.** In the transaction that sets the trigger aside, after its attempts are used or for a refusal that sets it aside at once, the point whose key it is withdraws the open expectation with the reason `"set aside: "` and the job's reason. A key nothing expects, or one already recommended or ended, is set aside as it is.
- **`store.expectations(store, point:, limit:, after:)`** lists a point's records that have not begun, with the fields and in the order of `decisions_postgres/queue.expectations`: the soonest `recommend_by` first, those with none last, then by key. It reads committed rows from an index kept in that order.

## Why

- `isolated.recommend` already took a try, ran a model and settled it; a hand-written worker repeated the same steps, with the telemetry, and could drift from it. One implementation keeps the two answers in step.
- A trigger the runtime works without an expectation is refused `NotExpected` on every delivery until it is set aside. Expecting the key in the transaction that submits the job removes that state: the job and its expectation commit together or not at all.
- A trigger set aside left its expectation open until its `recommend_by`, so the record lapsed later with no trace of why the work stopped. Withdrawing it at set-aside ends it now, with its notice and the reason.
- An operator needs to see what is still expected on either store and ask the same question of both.

## Alternatives

- **A deadline in the runtime's configuration**, applied by `submit`. Rejected: a trigger's deadline belongs to the trigger (a refund and a reply have different ones), and an `Expectation` already carries it; a runtime default would be one more required field or a silent value.
- **`Stop` as a `GaveUp` without a failure.** Rejected: a give-up records the try's failure on the record; a stop is not a failed try, and `withdraw_expectation` already says why without inventing one.
- **Leave the expectation of a trigger set aside to lapse.** Rejected: the record would say "deadline passed" for work the runtime stopped, and only at the deadline.
- **Scan every head for `store.expectations`.** Rejected: a page would cost the whole store; the other listings cost what they return.

## Consequences

- Applications admit triggers with `runtime.submit` instead of `Backlog.submit`, and work them with `worker.work |> worker.handled`; a Grind job that carries the key uses the same worker with `decisions_postgres.refusing` as its transaction and answers `GaveUp` on the last attempt Grind gives.
- A trigger job decisions 0.5 submitted, whose key nothing expects, is refused `NotExpected` (`Backoff`, counted) on each delivery and set aside after `attempts`. Re-admit such a trigger with `runtime.submit` before 0.6 workers start, so it is expected and its next try follows the attempts it holds.
- `worker.Worked.Settled` carries the try it settled, not whether this delivery wrote; a caller that must know reads the record.
- The Grind recipe does not withdraw on Grind's own discard (a `SetAside` refusal or the snooze limit); its budget ends the key with `GaveUp` instead.
