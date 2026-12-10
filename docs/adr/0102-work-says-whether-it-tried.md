# `work` says whether it tried

<a id="adr-0102"></a>

Recorded on 2026-12-10. Changes the answer of `work` in [ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101). Builds on [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094).

## Decision

- **`decisions.work` answers `Result(Worked(o), Refusal)`.** `Worked(o)` is `Tried(standing: Standing(o), outcome: Outcome(o))` when this delivery took the key's open try, ran `try` and settled what it answered, and `Untried(standing: Standing(o))` when the key was not open (recommended or ended) and `try` did not run. `standing` is where the key stands in both, so `worked.standing` reads it without a match. A key nothing expects is still refused `NotExpected`.
- **`outcome` is the delivery's own.** `Tried` carries what the try answered even when the settlement found the key changed meanwhile: a try that recommended after the key lapsed, was abandoned or given up answers `Tried` with the kept, expired `Recommended(occurrence)`; one that recommended after a newer event superseded the key answers `Tried` with `Ended(Superseded(event))`.
- **Two deliveries may both have tried.** An `Attempt` is a value, not a lease (ADR-0094): two deliveries that hold one try number at once, as a Grind lease that expired while its try still ran, both answer `Tried`, and the record keeps the first recommendation, which both standings name. A runtime delivers a key to one worker at a time otherwise.
- **`runtime.handled` takes `Result(Worked(o), Refusal)`**, so an OTP worker stays `decisions.work(..) |> runtime.handled`. It reads only the standing: recommended or ended is `Done`, `Open` is `Again`, a refusal is `DeskRefused`. A worker that acts on its own try matches `Tried` before handing the answer on.
- The PostgreSQL trigger worker acts on `worked.standing` as before.

## Why

- An application that emits its own event for a recommendation, with its status and policy version, has to emit it once, from the delivery whose try made it. With only the standing, a delivery could not tell a recommendation its try just made from one an earlier delivery made: both answered `Recommended(occurrence)`. Reading the record again does not tell either, since the record does not say which delivery settled.
- The outcome is the only thing the delivery knows that the record does not: the try's answer, including a failure or an abandon that left the key where an earlier delivery's would have.

## Verification

- **`work` answers `Tried` with the outcome for a recommendation, a failure with tries left, the last failure, a give-up and an abandon; `Untried` with the standing on a recommended or ended key, running no try; `Tried` with the kept, expired recommendation when the key was abandoned while the try ran**: `test/work_test.gleam`.
- **A key superseded while the model runs is `Tried` with `Ended(Superseded)`; one superseded or lapsed before the delivery is `Untried`**: `integrations/decisions_otp/test/owner_round_test.gleam`.
- **Eight workers that all started their models before any settled all answer `Tried`**: S21e in `integrations/decisions_otp/src/decisions_otp/stress.gleam`.
- **The usage example answers `Tried` then `Untried` for a key given up or abandoned**: `examples/usage/test/decisions_usage_test.gleam`.

## Alternatives

- **A `Bool` beside the standing, `#(Bool, Standing(o))`.** Rejected: the outcome is what an application acts on, and a tuple names neither part.
- **`Tried(outcome:, standing:)` with the outcome first.** The fields are labelled, so the order changes no call; `standing` first in both variants lets `worked.standing` read it without a match.
- **Keep `Standing` and have the runtimes report the try.** Rejected: every runtime would answer it its own way, and an application on `work` directly would have nothing.
- **Say in the record which delivery settled.** Rejected: a delivery is not a record concept, and an `Attempt` is deliberately not stored.

## What changes for consumers

- `decisions` 0.7: `Worked`, `Tried`, `Untried`; `work` answers `Result(Worked(o), Refusal)`.
- `decisions_otp`: `runtime.handled` takes `Result(Worked(o), Refusal)`.
