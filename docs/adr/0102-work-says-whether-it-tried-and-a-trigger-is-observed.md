# `work` says what its delivery did, and a trigger is named and observed

<a id="adr-0102"></a>

Recorded on 2026-12-10. Changes the answer of `work` and `decisions_postgres/trigger` in [ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101). Builds on [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094).

## Decision

- **`decisions.work` answers `Result(Worked(o), Refusal)`**, one of three:
  - `Made(attempt: Attempt, occurrence: Occurrence(o))`: this delivery's settlement wrote the key's recommendation, and the occurrence began live (not expired).
  - `Tried(attempt: Attempt, outcome: Outcome(o), standing: Standing(o))`: this delivery ran its try and settled `outcome`, and the record may not keep it: a failure, a give-up or an abandon; a recommendation that began expired because the key lapsed, was abandoned or given up while the try ran; or any outcome of a try that found the key already recommended or ended when it settled (another delivery holding the same number, a newer event).
  - `Untried(standing: Standing(o))`: the key was not open, and `try` did not run.
    A key nothing expects is still refused `NotExpected`. `decisions.worked_standing(worked)` gives the key's standing from any of them.
- **`settle`'s rule table says whether it wrote the recommendation**, not a comparison of standings: the `Recommend` row on an open key writes it, and the occurrence it begins is live unless it began expired. `settle` keeps its answer; `work` uses the same table through a private `settled` that also returns that fact.
- **A variant that ran a try carries its `Attempt`**, so the application knows which try it was (`attempt_number`), including on a give-up, whose number the standing does not show.
- **At most one delivery of a key answers `Made`.** The record writes one recommendation per key, under the key's lock, so of two deliveries holding one try number, the one whose settlement wrote it answers `Made` and the other `Tried` with the recommendation as its standing. Both can answer `Tried`.
- **`runtime.handled` takes `Result(Worked(o), Refusal)`**, so an OTP worker stays `decisions.work(..) |> runtime.handled`. It reads only the standing.
- **The PostgreSQL trigger worker hands `work`'s answer to an observer.** `trigger.worker(triggers, desk:, try:, observe:)` takes `observe: fn(worker.Context, Submitted, Worked(o)) -> Nil`, called after each delivery `work` answered, after its transactions committed; `trigger.unobserved` observes nothing. The Grind context gives the job's correlation, id and attempt. A delivery `work` refused is not observed.
- **The observer is best-effort and never changes the job.** A raise is caught, added to the job's reason, and the job responds as the record says. An answer usually reaches the observer once; not at all when the observer raised, the node died between the settlement's commit and the observer, or the settlement's reply was lost (the next delivery finds the key settled, `Untried`); twice for a `Tried` when two deliveries held one try number. A `Made` never reaches it twice. An event that must not be lost belongs in the point's settlement follower, which every notice reaches in the transaction that marks it delivered.
- **`trigger.submit` takes the job, `job: Job`, in place of `payload:`.** `trigger.job(payload)` builds it; `with_job_id(job, id)` passes the id to Grind's `job.with_id`, and `with_correlation(job, correlation)` to `job.with_correlation`. Nothing else of Grind's job is exposed: the queue and the attempt limit are the `Triggers`', which the worker's guarantees rest on, and the schedule is the expectation's.
- **A submit Grind refuses for good is `JobRefused(reason)`**, a new `SubmitRefusal`: as given (an empty or reused id, a control character, a payload Grind cannot store) or as configured (`NotInTransaction`, `TransactionIsolationUnsupported`, `WrongDatabase`). Grind's transient errors (`UniquenessContended`, `NotCommitted`, `CommitUnknown`, `SubmitNotRunning`) stay `Refused(StoreFailed(Unavailable))`. Grind's variants are matched one by one, with no catch-all.
- **Four trigger settings**, each defaulting to 0.6's behaviour: `with_backoff(triggers, fn(failures) -> Duration)`, the wait after a failed try, uncounted (`default_backoff`: one second, doubled after each failure, at most 64); `with_attempt_backoff(triggers, fn(attempt) -> Duration)`, the wait before a counted attempt is retried (a raising try, a `Backoff` refusal, a refused abandon), which `worker` applies as Grind's retry policy so an application never sets one on the worker itself (Grind's default delay unless set; a negative wait is none); `with_redeliver_after(triggers, duration)`, the wait after a refusal `handling` says `Redeliver` for (2 seconds), kept apart because contention passes on its own, unlike a failing model; and `with_lease_replays(triggers, n)`, the replays of a delivery whose lease expired (10, at least 1). Every wait but the counted attempt's is a Grind snooze, counted against the snooze limit, never against the attempts.
- **`describe_refusal(SubmitRefusal)`** puts a submit refusal in words: the core's `describe` for `Refused`, Grind's reason for `JobRefused`, the tries and the limit for `TriesAboveSnoozeLimit`.
- The worker's guarantees are unchanged: a recommended or ended key ends the job, a failed try is snoozed uncounted, the snooze limit and the last counted attempt abandon the key, and `SubmitRefusal` keeps its variants.

## Why

- An application that emits its own event for a recommendation, with its status and policy version, has to emit it once, from the delivery whose try wrote it. With only the standing, a delivery could not tell a recommendation it wrote from one an earlier delivery, or a second holder of its try, wrote; nor a live one from one that began expired. Only the rule table knows, at the moment it writes.
- The outcome and the try's number are the only things the delivery knows that the record's standing does not show: an application's "attempt failed" event reports the number, which a give-up's standing loses.
- An observer that could fail the job would let a broken event sink spend the job's attempts and abandon a key the record left open. The record decides the job; the event is a side channel, and the follower is where an event that must not be lost already has a transactional home.
- An application on the PostgreSQL trigger could not use it: the worker kept `work`'s answer to itself, `submit` named the job itself, and the waits were fixed. An observer argument with a no-op, as `runtime.point(desk, settled:)` takes `runtime.nothing_follows`, keeps `Triggers` free of the desk's output type.
- A submit Grind refuses for good is the application's mistake, which a retry repeats: reported as `Unavailable`, it would be redelivered as contention. A catch-all would have hidden the next variant Grind adds.

## Verification

- **`work` answers `Made` with the try for a recommendation; `Tried` with the try and outcome for a failure with tries left, the last failure, a give-up, an abandon, a recommendation that began expired, a stale failure into a key another holder recommended, and a second recommendation of one try; `Untried` on a recommended or ended key, running no try; `worked_standing` reads all three**: `test/work_test.gleam`.
- **A key superseded while the model runs is `Tried` with `Ended(Superseded)`; one superseded or lapsed before the delivery is `Untried`**: `integrations/decisions_otp/test/owner_round_test.gleam`.
- **Eight workers that all started their models before any settled: one answers `Made`, the others `Tried` with the recommendation**: S21e in `integrations/decisions_otp/src/decisions_otp/stress.gleam`.
- **The trigger worker hands the observer a failed try as `Tried` with its number and the recommendation as `Made`, with the correlation the job was submitted with; an observer that raises on a recommendation leaves the job succeeded at once, with the raise in its output; one that raises on every failed try leaves each snoozed uncounted until the tries give up, with one counted attempt allowed and no abandon; a reused and an empty id are refused `JobRefused` and roll their expectations back; `with_backoff`, `with_attempt_backoff`, `with_redeliver_after` and `with_lease_replays` set the waits and the replays; `describe_refusal` describes each refusal**: `integrations/decisions_postgres/test/decisions_postgres/trigger_test.gleam`; the worker's copy-size test holds.

## Alternatives

- **`Tried` alone, with the standing.** Rejected: a stale failure or a second recommendation settling into a recommended key answers the same standing as the delivery that wrote it, so an event keyed on it is emitted twice.
- **Derive `Made` from the standing before and after.** Rejected: two transactions apart, another delivery can write between them; only the rule table writes under the lock.
- **An observer whose raise counts an attempt.** Rejected: see Why. A raise the observer wants retried is the follower's case.
- **`trigger.with_observer` on `Triggers`.** Rejected: `Triggers` is shared by `submit` and the worker and holds no output type.
- **Hand the application Grind's whole `job.Job` to adjust.** Rejected: its queue and attempt limit would undo the worker's guarantees, and its schedule would compete with the expectation's deadline.
- **One wait setting for a failed try and for contention.** Rejected: a failing model wants a growing wait, a contended store a short fixed one.

## What changes for consumers

- `decisions` 0.7: `Worked`, `Made`, `Tried`, `Untried`, `worked_standing`; `work` answers `Result(Worked(o), Refusal)`, and its `in:` runs bodies answering `Result(Worked(o), Refusal)` (any transaction helper generic in its body's answer, as every store's is, is unchanged).
- `decisions_otp`: `runtime.handled` takes `Result(Worked(o), Refusal)`.
- `decisions_postgres`: `trigger.submit(.., job:)` with `trigger.Job`, `job`, `with_job_id` and `with_correlation`; `SubmitRefusal.JobRefused`; `trigger.worker(.., observe:)` and `trigger.unobserved`; `with_backoff`, `default_backoff`, `with_attempt_backoff`, `with_redeliver_after`, `with_lease_replays`; `describe_refusal`.
