# After decisions 0.8.0

- `decisions_postgres` sets a wake-up or a notice aside, and abandons a
  trigger's key, in the transaction that ends the Grind job (ADR-0105).
  Nothing changes in the wiring, and there is no migration. What to check:
  - A job that runs out of attempts or snoozes now ends `Failed`, where it
    ended `Discarded` (a trigger's job already ended failed after its last
    attempt). Change a query, alert or dashboard that counts discarded
    `decisions.wake`, `decisions.settlement` or trigger jobs.
  - `telemetry.set_aside` is emitted by a second job of the same worker, so
    it comes a little later, may repeat, and in rare cases is lost. The queue has one more job,
    succeeded, for each row set aside.
  - The reason of a wake-up or a notice at its snooze limit also gives the
    last delivery's own.
  - The job of a trigger, wake-up or notice whose final write the database
    refuses no longer ends. Grind tries again and reports
    `[grind, diagnostic, ending_failed]`. After one to two leases the
    delivery is replayed, up to `with_lease_replays` times (10 unless
    set). Each replay runs a trigger's try again and can pay for another
    model call, so a database that keeps refusing the write can cost 10
    more calls, where it cost none before.
  - A trigger whose record no longer decodes sets that record aside, with
    its wake-ups. Before, its job ended and the record stayed in its
    queues; after an expired lease the job even ended succeeded.
  - `WakeJob` has a second variant, `WakeSetAside`, and `NoticeJob` has
    `NoticeSetAside`. Code that matches on them handles both.
  - In a rolling deployment, a node on the previous release can take a job
    that only reports a row set aside. It finds nothing to deliver and ends
    it succeeded, so that one event is lost; the row stays set aside, and
    `queue.set_aside` lists it. Stop the old nodes first when every event
    must arrive.
  - Set no `worker.with_ending` of your own on these workers: it replaces
    the package's.
  - It needs the Grind release with `worker.with_ending`. Read Grind's own
    migration guide for its renamed read errors.

- `decisions.Unreadable` says why a stored entry does not decode, as in
  `entry handed_over at 1: $["x"]: expected an integer`, where it said only
  that the entry does not decode. The reason reaches refusals, set-aside
  reasons and telemetry. An application's own message, such as a
  json_blueprint `Custom` one, is now shown there as written: leave input
  values out of it. `wire.decode` names the cause for a `wire.plain` codec
  too. No type changed.

# Migrating to decisions 0.7

decisions 0.7.0 is a breaking release, and the integrations that ship with
it are too. `decisions.work` says what the delivery did: whether it wrote
the key's recommendation, ran another try, or ran none (ADR-0102), and
`decisions_postgres/trigger` lets the application name its Grind job,
observe each delivery and set its waits (ADR-0102). The integrations
expose the core's types, so each accepts only core 0.7. The stored record
is unchanged: 0.7 reads what 0.6 wrote, and `decisions_postgres` adds no
migration.

### decisions: `work` says what the delivery did

`decisions.work(desk, in:, key:, try:)` answers `Result(Worked(o), Refusal)`
in place of `Result(Standing(o), Refusal)`:

- `Made(attempt:, occurrence:)`: this delivery's settlement wrote the key's
  recommendation, and `occurrence` began live. The record writes one
  recommendation per key, so at most one delivery of a key answers it.
- `Tried(attempt:, outcome:, standing:)`: this delivery ran its try and
  settled `outcome`; the record may not keep it. A failure, a give-up or an
  abandon; a recommendation that began expired because the key lapsed, was
  abandoned or given up while the try ran; or a try that found the key
  already recommended or ended when it settled. The key stands at
  `standing`.
- `Untried(standing:)`: the key was already recommended or ended, and `try`
  did not run.

`attempt` is the try that ran (`decisions.attempt_number`).
`decisions.worked_standing(worked)` is the answer 0.6 gave. An event for a
recommendation belongs to `Made`; an event for a failed try, with its
number, to `Tried`.

```gleam
// Before
case decisions.work(desk, in:, key:, try:) {
  Ok(decisions.Recommended(occurrence)) -> done(occurrence)
  Ok(decisions.Ended(cause)) -> ended(cause)
  Ok(decisions.Open(next)) -> again(next)
  Error(refusal) -> refused(refusal)
}

// After
case decisions.work(desk, in:, key:, try:) {
  Ok(decisions.Made(attempt:, occurrence:)) -> {
    // This delivery wrote the recommendation: say so here.
    emit_recommended(occurrence, decisions.attempt_number(attempt))
    done(occurrence)
  }
  Ok(worked) ->
    case decisions.worked_standing(worked) {
      decisions.Recommended(occurrence) -> done(occurrence)
      decisions.Ended(cause) -> ended(cause)
      decisions.Open(next) -> again(next)
    }
  Error(refusal) -> refused(refusal)
}
```

### decisions_otp: `runtime.handled` takes the answer whole

`runtime.handled` takes `Result(Worked(o), Refusal)`, so a worker is still
one pipeline, and reads only the standing, as before:

```gleam
let work = fn(submitted: backlog.Submitted) {
  decisions.work(desk, in: store.transaction(s, _), key: submitted.key,
    try: isolated.try(source:, context:, sources:, model:))
  |> runtime.handled
}
```

A worker that emits its own events matches `Made` before handing the
answer on:

```gleam
let work = fn(submitted: backlog.Submitted) {
  let worked =
    decisions.work(desk, in: store.transaction(s, _), key: submitted.key,
      try: isolated.try(source:, context:, sources:, model:))
  case worked {
    Ok(decisions.Made(occurrence:, ..)) -> emit_recommended(occurrence)
    _ -> Nil
  }
  runtime.handled(worked)
}
```

### decisions_postgres: the trigger's job, its observer and its waits

`trigger.submit` takes the job to admit, `job:`, in place of `payload:`.
`trigger.job(payload)` builds it; `trigger.with_job_id(job, id)` gives the
Grind job the application's id and `trigger.with_correlation(job,
correlation)` its correlation, which the worker's context carries
(`worker.correlation`). A submit Grind refuses for good, as given (an empty
id, an id already used for another job, a control character, a payload it
cannot store) or as configured (a transaction that is not one, or is not
`READ COMMITTED`, or of another database), is refused with the new
`SubmitRefusal` variant `JobRefused(reason)`, which 0.6 reported as
`Refused(StoreFailed(Unavailable(..)))`; an exhaustive match over
`SubmitRefusal` adds it.

```gleam
// Before
trigger.submit(triggers, tx, desk, key:, expectation:, payload:)

// After
trigger.submit(triggers, tx, desk, key:, expectation:, job: trigger.job(payload))
// or, naming the job and carrying the request's correlation:
trigger.submit(triggers, tx, desk, key:, expectation:, job: trigger.job(payload)
  |> trigger.with_job_id("refund:" <> order_id)
  |> trigger.with_correlation(correlation))
```

`trigger.worker` takes `observe:`, handed the job's Grind context, its
`Submitted` and `work`'s answer after each delivery `work` answered, so an
application emits its own events for the try its delivery ran.
`trigger.unobserved` observes nothing.

```gleam
// Before
trigger.worker(triggers, desk:, try:)

// After
trigger.worker(triggers, desk:, try:, observe: trigger.unobserved)
// or
trigger.worker(triggers, desk:, try:, observe: fn(context, _submitted, worked) {
  case worked {
    decisions.Made(occurrence:, ..) ->
      emit_recommended(occurrence, worker.correlation(context))
    _ -> Nil
  }
})
```

The observer is best-effort and never changes the job: one that raises is
caught, its raise is added to the job's reason, and the job responds as
the record says. An answer usually reaches it once, but may reach it not
at all (the observer raised, the node died between the settlement's
commit and the observer, the settlement's reply was lost), and a `Tried`
may reach it twice (two deliveries holding one try number); a `Made` never
does. An event that must not be lost belongs in the point's settlement
follower.

Four settings join `Triggers`, each defaulting to 0.6's behaviour:
`with_backoff(triggers, fn(failures) -> Duration)` for the wait after a
failed try, uncounted (`trigger.default_backoff`: one second, doubled
after each failure, at most 64); `with_attempt_backoff(triggers,
fn(attempt) -> Duration)` for the wait before a counted attempt is
retried (Grind's default retry delay); `with_redeliver_after(triggers,
duration)` for the wait after a contended store's refusal (2 seconds);
and `with_lease_replays(triggers, n)` for the replays of a delivery whose
lease expired (10). A worker that piped `worker.with_retry_policy` onto
`trigger.worker` sets `with_attempt_backoff` instead.

`trigger.describe_refusal(refusal)` puts a `SubmitRefusal` in words.

# Migrating to decisions 0.6 and earlier

The guide at tag `v0.8.0` keeps the steps for
[0.6](https://github.com/gleam-dream/decisions/blob/v0.8.0/docs/MIGRATION.md#migrating-to-decisions-06),
which starts on a fresh schema.
