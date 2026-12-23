# Migrating to the next breaking release

### decisions: `disposition` answers a `Handling`

`decisions.disposition(refusal)` answers the type `decisions.handling`
already answered, and `Disposition` is removed. The class of each refusal is
the same. Rename the variants where you match on them:

| Before      | After       |
| ----------- | ----------- |
| `Transient` | `Redeliver` |
| `Retry`     | `Backoff`   |
| `Poisoned`  | `SetAside`  |
| `Final`     | `Drop`      |

### decisions: `evidence` and `holds` are read strictly

A stored `attempt_failed` entry without `evidence`, and a stored `decided`
entry without `holds`, no longer decode: the record is refused as
`Unreadable`, where each was read as an empty list. Every release since 0.1
writes both, also when they are empty, so only entries written or edited
outside the library can lack one. To find them on PostgreSQL:

```sql
SELECT occurrence_id, seq, kind
FROM decisions_entries
WHERE (kind = 'attempt_failed' AND event::json -> 'evidence' IS NULL)
   OR (kind = 'decided' AND event::json -> 'holds' IS NULL);
```

### decisions: three unused functions leave `decisions/wire`

`wire.verdicts`, `wire.validator` and `wire.validator_decoder` are removed.
Nothing the library stores or sends used them. An application that did
writes the JSON itself:

```gleam
json.object([
  #("subject", json.string(validator.subject)),
  #("holds", json.array(validator.holds, json.string)),
])
```

### decisions_otp: a page with a limit below 1 is empty

`store.queue_page`, `store.queue_page_for` and `store.review_queue_of`
answered every occurrence for a limit of 0 or less. They now answer none.
Nothing else tells the two apart at compile time, so look for a limit that
can be 0 and call the function without one:

- `store.queue(store, set)` for `queue_page(store, set, 0)`;
- `store.queue_for(store, validator)` for `queue_page_for(store, validator, 0)`;
- for `review_queue_of(store, point, 0)`, pass the most you want to read.
  `store.review_queue(store)` lists every point.

### decisions_otp: `Backlog.failed` and `set_aside` say when a job is gone

An application that implements `decisions_otp/backlog.Backlog` over its own
store changes two functions. The compiler finds both. A store that this
repository supplies needs no change.

- `failed` answers `Some(attempts)`, the count with this failure included,
  and `None` when the job is gone, where it answered `0`. It no longer
  receives the failure's reason: the reason of a job set aside comes with
  `set_aside`, and the reason of a counted failure is in the runtime's
  telemetry.
- `set_aside` answers `True`, and `False` when the job is gone, where it
  answered `Nil`. It keeps nothing for a job that is gone.

A job is gone once a delivery took it: a wake-up taken, a notice delivered,
a trigger finished, or any of them set aside. Check that `failed` and
`postpone` say so for a delivered notice, whose row a store may keep.

`decisions_otp/stress` has a scenario that checks this over any `Backlog`,
"a job that is gone is gone for every verb".

The runtime no longer counts, drops, postpones or sets aside a job that is
gone, and reports none of these, where it could emit `job_failed`,
`job_dropped` or `job_set_aside` for one another delivery had finished. A
transient store failure is still reported as `job_failed` with `attempts` 0,
because the store then could not say whether the job is there.

`runtime.Config.attempts` below 1 counts as 1: the first counted failure
sets the job aside. No value is refused.

```gleam
// Before
failed: fn(tx, job, reason) {
  case locked(tx, job) {
    False -> Ok(0)
    True -> count(tx, job)
  }
}
set_aside: fn(tx, job, reason) { keep(tx, job, reason) }

// After
failed: fn(tx, job) {
  case locked(tx, job) {
    False -> Ok(None)
    True -> count(tx, job) |> result.map(Some)
  }
}
set_aside: fn(tx, job, reason) {
  case locked(tx, job) {
    False -> Ok(False)
    True -> keep(tx, job, reason) |> result.replace(True)
  }
}
```

### decisions_postgres: work is set aside in the transaction that ends its job

`decisions_postgres` sets a wake-up or a notice aside, and abandons a
trigger's key, in the transaction that ends the Grind job (ADR-0105).
Nothing changes in the wiring, and there is no migration. What to check:

- A job that runs out of attempts or snoozes now ends `Failed`, where it
  ended `Discarded` (a trigger's job already ended failed after its last
  attempt). Change a query, alert or dashboard that counts discarded
  `decisions.wake`, `decisions.settlement` or trigger jobs.
- `telemetry.set_aside` is emitted by a second job of the same worker, so
  it comes a little later, may repeat, and in rare cases is lost. The queue
  has one more job, succeeded, for each row set aside. A row set aside after
  repeated lease expiries is now reported too, and so is a record that a
  trigger sets aside. Give the triggers the store's name with
  `trigger.with_name` if you set `decisions_postgres.with_name`.
- The reason of a wake-up or a notice at its snooze limit also gives the
  last delivery's own.
- The job of a trigger, wake-up or notice whose final write the database
  refuses no longer ends. Grind keeps its answer, tries the write again and
  reports `[grind, diagnostic, ending_failed]`. The handler does not run
  again, so a trigger pays for no further model call. The job stays
  `Executing` until the write succeeds: watch that event. To give up such a
  job by hand, use Grind's `admin.end_answered_in`. `sweep` then gives a
  wake-up or a notice a new job; a trigger's key stays open until its
  `recommend_by`.
- `[grind, job, acknowledged]` and `[grind, job, resolved]` say `Executing`
  for these jobs when they fail, and `[grind, job, ended]` says that one is
  over. An alert that counts failed jobs reads the last.
- A trigger whose record no longer decodes sets that record aside, with
  its wake-ups. Before, its job ended and the record stayed in its
  queues; after an expired lease the job even ended succeeded.
- `deliver_due` and `deliver_notices` return an `Error` when the store
  refuses the write that sets a row aside. Before, it was dropped.
- `WakeJob` has a second variant, `WakeSetAside`, and `NoticeJob` has
  `NoticeSetAside`. Code that matches on them handles both.
- `trigger.worker` returns a `worker.Worker(TriggerJob, String, String)`,
  where the input was `Submitted`. The trigger's own job is
  `Work(submitted)`. The functions you pass as `try` and `observe` still
  receive `Submitted`.
- In a rolling deployment, two things differ until the last node on the
  previous release stops. Such a node cannot read a job that only reports a
  row set aside: it ends that job failed, and the event is lost. And a job
  that fails on such a node ends as it did before, in two commits. In both
  cases the row is right or `sweep` repairs it. Stop the old nodes first
  when every event must arrive.
- An ending of your own on these workers (`worker.with_ending`) runs after
  the package's, in the same transaction. A `worker.with_settlement` of your
  own still replaces the package's.
- It needs the Grind release with `worker.with_ending`. Read Grind's own
  migration guide for its renamed read errors.

# After decisions 0.8.0

- `decisions_otp/stress`: the random walk (A4) first takes one occurrence to
  each ending it covers: released, rejected, withdrawn and expired. It names
  the one a store cannot reach. Before, any three statuses were enough, so a
  store that could never release passed, and a sound store failed by chance.

- `decisions_postgres.transaction`, `transaction_with`, `refusing`, `decide`
  and `decide_with` answer `Contended` when a statement in the body failed
  and the body returned `Ok` all the same. PostgreSQL rolls such a
  transaction back, and before, the caller heard `Ok` though nothing was
  saved. Code that ignored an error of its own now hears one. To go on after a statement that may
  fail, run it in a savepoint and go back to it. Each of these transactions
  sends one more short statement.

- `decisions_postgres` delivers and counts a wake-up once when two deliveries
  of it meet, or when a verb cancels it while a delivery waits for the
  occurrence. The later one now finds nothing pending. Before, it ran the
  waker again, which released nothing twice, but it was counted by
  `deliver_due` and reported by the `wake_delivered` telemetry.

- `decisions_otp`: a wake-up that is scheduled again keeps its failures and
  its backoff. The in-memory store set both back to 0 whenever an act on the
  record scheduled its wake-ups again, so one that kept failing could be
  tried without end. It is now set aside at the runtime's limit, as on
  PostgreSQL. `decisions_otp/stress` checks this over any `Backlog`, "a
  wake-up scheduled again is the same wake-up".

- `decisions_postgres.decide_with` keeps a verdict the policy denies
  (`PolicyDenies`) on the record, as it keeps one the gated tool refused.
  Before, the attempt was lost and nobody was told. Two things are new to a
  caller: the record gains a `verdict_refused` entry whose `denied_by` names
  the policy version, and a denied verdict whose entry could not be written
  is answered `RefusedUnrecorded` in place of `Refused`. Code that calls
  `record_refusal` itself after such a denial can stop; a second call
  appends nothing.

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
