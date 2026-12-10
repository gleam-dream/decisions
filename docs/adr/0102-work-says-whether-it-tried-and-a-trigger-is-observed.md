# `work` says whether it tried, and a trigger is named and observed

<a id="adr-0102"></a>

Recorded on 2026-12-10. Changes the answer of `work` in [ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101). Changes `decisions_postgres/trigger` of ADR-0101. Builds on [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094).

## Decision

- **`decisions.work` answers `Result(Worked(o), Refusal)`.** `Worked(o)` is `Tried(standing: Standing(o), outcome: Outcome(o))` when this delivery took the key's open try, ran `try` and settled what it answered, and `Untried(standing: Standing(o))` when the key was not open (recommended or ended) and `try` did not run. `standing` is where the key stands in both, so `worked.standing` reads it without a match. A key nothing expects is still refused `NotExpected`.
- **`outcome` is the delivery's own.** `Tried` carries what the try answered even when the settlement found the key changed meanwhile: a try that recommended after the key lapsed, was abandoned or given up answers `Tried` with the kept, expired `Recommended(occurrence)`; one that recommended after a newer event superseded the key answers `Tried` with `Ended(Superseded(event))`.
- **Two deliveries may both have tried.** An `Attempt` is a value, not a lease (ADR-0094): two deliveries that hold one try number at once, as a Grind lease that expired while its try still ran, both answer `Tried`, and the record keeps the first recommendation, which both standings name. A runtime delivers a key to one worker at a time otherwise.
- **`runtime.handled` takes `Result(Worked(o), Refusal)`**, so an OTP worker stays `decisions.work(..) |> runtime.handled`. It reads only the standing: recommended or ended is `Done`, `Open` is `Again`, a refusal is `DeskRefused`. A worker that acts on its own try matches `Tried` before handing the answer on.
- **The PostgreSQL trigger worker hands `work`'s answer to the application.** `trigger.worker(triggers, desk:, try:, observe:)` takes `observe: fn(worker.Context, Submitted, Worked(o)) -> Nil`, called after each delivery `work` answered, after its transactions committed and before the job's response; `trigger.unobserved` observes nothing. The Grind context gives the job's correlation, id and attempt, so the application's event carries them. A delivery `work` refused is not observed. An observer that raises is a counted attempt, as a raising try is, so the job's last attempt still abandons a key left open; the next delivery finds the key as the try left it. The worker still acts on `worked.standing` alone, so its guarantees are unchanged: a recommended or ended key ends the job, a failed try is snoozed uncounted, the snooze limit and the last counted attempt abandon the key, and `SubmitRefusal` keeps its variants.
- **`trigger.submit` takes the job, `job: Job`, in place of `payload:`.** `trigger.job(payload)` builds it; `with_job_id(job, id)` passes the id to Grind's `job.with_id`, and `with_correlation(job, correlation)` to `job.with_correlation`. Nothing else of Grind's job is exposed: the queue and the attempt limit are the `Triggers`', which the worker's guarantees rest on, and the schedule is the expectation's. A job Grind refuses as given (an empty id, an id already used for another job, a control character in the id or the correlation, a payload it cannot store) is refused `JobRefused(reason)`, a new `SubmitRefusal`; any other Grind error stays `Refused(StoreFailed(Unavailable))`.

## Why

- An application that emits its own event for a recommendation, with its status and policy version, has to emit it once, from the delivery whose try made it. With only the standing, a delivery could not tell a recommendation its try just made from one an earlier delivery made: both answered `Recommended(occurrence)`. Reading the record again does not tell either, since the record does not say which delivery settled.
- The outcome is the only thing the delivery knows that the record does not: the try's answer, including a failure or an abandon that left the key where an earlier delivery's would have.
- An application on the PostgreSQL trigger could not use it: the worker kept `work`'s answer to itself, so the application could not emit its event, and `submit` named the job itself, so the application could neither find its job again by its own id nor correlate the job with the request that admitted it. An observer argument keeps the worker one function whose guarantees the application cannot change; an argument with a no-op, as `runtime.point(desk, settled:)` takes `runtime.nothing_follows`, keeps `Triggers` free of the desk's output type.
- An application's id or correlation that Grind refuses is the application's mistake, which a retry repeats: reported as `Unavailable`, it would be redelivered as contention.

## Verification

- **`work` answers `Tried` with the outcome for a recommendation, a failure with tries left, the last failure, a give-up and an abandon; `Untried` with the standing on a recommended or ended key, running no try; `Tried` with the kept, expired recommendation when the key was abandoned while the try ran**: `test/work_test.gleam`.
- **A key superseded while the model runs is `Tried` with `Ended(Superseded)`; one superseded or lapsed before the delivery is `Untried`**: `integrations/decisions_otp/test/owner_round_test.gleam`.
- **Eight workers that all started their models before any settled all answer `Tried`**: S21e in `integrations/decisions_otp/src/decisions_otp/stress.gleam`.
- **The usage example answers `Tried` then `Untried` for a key given up or abandoned**: `examples/usage/test/decisions_usage_test.gleam`.
- **The trigger worker hands the observer each tried delivery, a failed try and then the recommendation, with the correlation the job was submitted with; an observer that raises is a counted attempt and the next delivery is observed `Untried`, running no try; an id used twice and an empty id are refused `JobRefused` and roll the expectation back**: `the_observer_is_handed_each_tried_delivery_test`, `an_observer_that_raises_is_a_counted_attempt_test` and `submit_gives_the_job_the_application_s_id_test` in `integrations/decisions_postgres/test/decisions_postgres/trigger_test.gleam`; the worker's copy-size test holds with the observer.

## Alternatives

- **A `Bool` beside the standing, `#(Bool, Standing(o))`.** Rejected: the outcome is what an application acts on, and a tuple names neither part.
- **`Tried(outcome:, standing:)` with the outcome first.** The fields are labelled, so the order changes no call; `standing` first in both variants lets `worked.standing` read it without a match.
- **Keep `Standing` and have the runtimes report the try.** Rejected: every runtime would answer it its own way, and an application on `work` directly would have nothing.
- **Say in the record which delivery settled.** Rejected: a delivery is not a record concept, and an `Attempt` is deliberately not stored.
- **`trigger.with_observer` on `Triggers`.** Rejected: `Triggers` is shared by `submit` and the worker and holds no output type; an observer of `Worked(o)` would make it generic over the desk's output.
- **Hand the application Grind's whole `job.Job` to adjust.** Rejected: its queue and attempt limit would undo the worker's guarantees, and its schedule would compete with the expectation's deadline.
- **Observe inside the settling transaction.** Rejected: `work` settles in a transaction of its own and the try runs outside any; an event written with the record belongs in the settlement follower, which every notice already reaches.

## What changes for consumers

- `decisions` 0.7: `Worked`, `Tried`, `Untried`; `work` answers `Result(Worked(o), Refusal)`.
- `decisions_otp`: `runtime.handled` takes `Result(Worked(o), Refusal)`.
- `decisions_postgres`: `trigger.submit(.., job:)` with `trigger.Job`, `job`, `with_job_id` and `with_correlation`; `SubmitRefusal.JobRefused`; `trigger.worker(.., observe:)` and `trigger.unobserved`.
