# Migrating to decisions 0.9

These versions belong together. Upgrade every one that you use in the same
change:

| Package              | From  | To     | Also requires                                   |
| -------------------- | ----- | ------ | ----------------------------------------------- |
| `decisions`          | 0.8   | 0.9.0  | `json_blueprint` 5                              |
| `decisions_otp`      | 0.8.0 | 0.9.0  |                                                 |
| `decisions_postgres` | 0.9.1 | 0.10.0 | `grind` 0.5, and with it PostgreSQL 17 or later |
| `decisions_fabric`   | 0.7.0 | 0.8.0  | `fabric` 0.13                                   |

`decisions` is on Hex. The other three are Git tags of this repository, such as
`decisions_otp-v0.9.0`.

### Every package: json_blueprint moves to version 5

decisions requires `json_blueprint >= 5.0.0 and < 6.0.0`, where
a record codec opens with `use <- codec.record` and ends in `codec.build`, and
`codec.success` is gone. `codec.try_map` and `codec.custom` lose their
`placeholder` argument, and `codec.try_map` refuses to write a value that its
own `decode` refuses. No function or type of decisions changes. The stored
entries, the card document and its schema stay the same, byte for byte, so no
record needs a migration.

Every application that gives a codec to `wire.codec` changes it, as the
[json_blueprint guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md#from-4x-to-50)
shows:

```gleam
// Before
wire.codec({
  use fee <- codec.field("fee", codec.string(), get: fn(r: Refund) { r.fee })
  use cents <- codec.field("cents", codec.int(), get: fn(r: Refund) { r.cents })
  codec.success(Refund(fee:, cents:))
})

// After
wire.codec({
  use <- codec.record
  use fee <- codec.field("fee", codec.string(), get: fn(r: Refund) { r.fee })
  use cents <- codec.field("cents", codec.int(), get: fn(r: Refund) { r.cents })
  codec.build(fn(row) { Refund(fee: fee(row), cents: cents(row)) })
})
```

### decisions_fabric: Fabric moves to 0.13

`decisions_fabric` 0.8.0 requires `fabric >= 0.13.0 and < 0.14.0`, which moves to the
same `json_blueprint`, where 0.7.0 required Fabric 0.11. It names the same
reads for the same run, and its API gains one refusal, below. Work through Fabric's
[migration guide](https://github.com/gleam-dream/fabric/blob/main/docs/MIGRATION.md)
from 0.11: Fabric 0.12 writes run records as version 13, which a 0.11 node
cannot read, so keep writing version 12 while one still reads the store.

`Refusal` gains `ReadWithMedia(name)`. A tool bound with `tool.bind_with_media`
(new in Fabric 0.12) can return media, such as a screenshot, beside its content.
A read holds text only, so `received` refuses a run whose model received media
from a tool you list. Add the case where you match on `Refusal`:

```gleam
case decisions_fabric.received(snapshot, reads:) {
  Ok(received) -> admit(received)
  Error(decisions_fabric.NotFinished) -> later()
  Error(decisions_fabric.ListedTwice(name:)) -> listed_twice(name)
  // New
  Error(decisions_fabric.ReadWithMedia(name:)) -> not_admitted(name)
}
```

A run that used no such tool is never refused for it. To admit a run that did,
take the tool out of the list you pass as `reads`: its calls are then not on the
record. If the decision rests on what they said, let the tool return the text it
rests on, and bind it with `tool.read`.

### decisions: `decide` records a refusal itself

`decide` and `decide_bundle` answer `Ok(VerdictStands(occurrence))` when the
verdict stands, and `Ok(VerdictRefused(refusal, occurrence))` when the gated
tool, its guard or the release check refused it, or the policy denies it. The
refused verdict goes on the record in the transaction of the verdict: commit it,
and there is nothing more to call. On `Error`, roll the transaction back as
before, and nothing is recorded.

`ToolRefused` and `PolicyDenies` move from `Refusal` to `VerdictRefusal`, the
type of `VerdictRefused`'s refusal, and `ToolRefused` loses its `rollback`.
`record_refusal`, `Rollback`, and `decide`, `decide_with` and `describe` of
`decisions_postgres` are removed. `preview` answers
`Ok(WouldBeDenied(reason))` where it answered `Error(PolicyDenies(reason))`.
`decisions.describe` takes a `Refusal`, so it no longer gives the text of these
two. `ToolRefused` holds its text; for `PolicyDenies`, write one from the
reason's `category` and `note`.

```gleam
// Before
case memory.transaction(store, decisions.decide(desk, _, card, Approve)) {
  Ok(refund) -> show(refund)
  Error(decisions.ToolRefused(reason:, rollback:)) -> {
    let _ =
      memory.transaction(store, decisions.record_refusal(desk, _, rollback))
    refused(reason)
  }
  Error(refusal) -> not_recorded(refusal)
}

// After
case memory.transaction(store, decisions.decide(desk, _, card, Approve)) {
  Ok(decisions.VerdictStands(refund)) -> show(refund)
  Ok(decisions.VerdictRefused(refusal: decisions.ToolRefused(reason:), ..)) ->
    refused(reason)
  Ok(decisions.VerdictRefused(refusal: decisions.PolicyDenies(reason:), ..)) ->
    refused(reason.category <> ": " <> option.unwrap(reason.note, "no note"))
  Error(refusal) -> not_recorded(refusal)
}
```

On PostgreSQL the verdict is a body given to `transaction`:

```gleam
// Before
decisions_postgres.decide(
  db,
  desk,
  decisions.resume(desk, _, ticket, by: bia),
  Approve,
)

// After
decisions_postgres.transaction(db, fn(tx) {
  use card <- result.try(decisions.resume(desk, tx, ticket, by: bia))
  decisions.decide(desk, tx, card, Approve)
})
```

For `decide_with`, give its body to `transaction` instead. A store that failed
is `Error(StoreFailed(_))` and never a refused verdict.

Check these by hand, because the old code can compile. Search for `decide` and
`decide_bundle`, and for your own functions that call them, followed by
`result.replace(Nil)`, `result.map(fn(_) ..)`, `use _ <- result.try(decide(..))`
or `result.is_ok`.

- **An ignored answer.** `result.replace(Nil)` or `Ok(_)` on `decide` now also
  takes a verdict that was refused. Match on `VerdictStands`.
- **A gated tool that gives a verdict at another desk.** The refusal of the
  inner verdict stopped the outer release. Ignored, it no longer does, and the
  outer output is released:

  ```gleam
  // Compiles before and after; now releases although the inner one was refused
  open_and_decide(inner, tx, id, bia, Approve)
  |> result.replace(Nil)
  |> result.map_error(decisions.stop_for)

  // After
  case open_and_decide(inner, tx, id, bia, Approve) {
    Ok(VerdictStands(_)) -> Ok(Nil)
    Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) -> Error(Refuse(reason))
    Ok(VerdictRefused(refusal: PolicyDenies(reason:), ..)) ->
      Error(Refuse(reason.category))
    Error(refusal) -> Error(decisions.stop_for(refusal))
  }
  ```

  When the outer tool refuses, its savepoint takes the inner refusal back. The
  outer record keeps the outer refusal.

- **Rows written before the verdict in the same transaction.** They commit
  beside a refusal, where the error rolled them back. Write them after
  `VerdictStands`, or turn `VerdictRefused` into an error of the transaction;
  the refusal is then rolled back too.
- **Several verdicts in one transaction.** One that is refused no longer
  stops the others.
- **A retry that opens the card again.** That is a new showing, so the same
  refusal is recorded a second time. Resume the card from its ticket instead.

### decisions: a consult handler fails like the other handlers

The handler given to `consulting` fails with a `HandlerFailure`, where it failed
with a text. Return the consulted desk's refusal, and write `ApplicationFailed`
for a failure of your own:

```gleam
// Before
|> decisions.consulting(with: fn(tx, consultation) {
  recommend_at_risk_desk(tx, consultation)
  |> result.replace(Nil)
  |> result.map_error(decisions.describe)
})

// After
|> decisions.consulting(with: fn(tx, consultation) {
  recommend_at_risk_desk(tx, consultation)
  |> result.replace(Nil)
  |> result.map_error(decisions.DeskRefused)
})
```

A consulted desk whose store was busy is then tried again without counting a
failure of the job. Every other refusal is `ConsultFailed`, as before.

### decisions: `recommend_once` takes the trigger and the subject

`recommend_once` takes `trigger:` and `about:` where it took an expectation. The
deadline and the tries go: they had no effect on a new key. `Input.Recommending`
of `turn` changes in the same way.

```gleam
// Before
decisions.recommend_once(
  desk,
  tx,
  key:,
  expectation: decisions.expectation(
    trigger: Trigger(kind: "message", id: message),
    about: customer,
    recommend_by: decisions.Within(duration.hours(1)),
    tries: tries.one,
  ),
  proposal:,
)

// After
decisions.recommend_once(
  desk,
  tx,
  key:,
  trigger: Trigger(kind: "message", id: message),
  about: customer,
  proposal:,
)
```

- A key that `expect` or `admit` wrote keeps its own deadlines and tries. If you
  relied on `recommend_once` to bring its deadline nearer, call `expect` first.
- If the expectation had `decided_by`, give the proposal that deadline with
  `decisions.valid_until`.

### decisions: a policy answer holds one pre-judgment

`entry.PolicyApplied` has `prejudged: Option(entry.Prejudged(output))` where it
had `items`, `item_version` and `standing`. This matters only to code that reads
these fields from a record's entries. The stored form is the same, and there is
no migration to run.

```gleam
// Before
entry.PolicyApplied(items:, item_version: Some(version), ..) ->
  show(version, items)

// After
entry.PolicyApplied(prejudged: Some(pre), ..) -> show(pre.version, pre.items)
```

### decisions: a delegate is connected by its desk

`handing_over` and `returning` are replaced by `delegating` and `returning_to`,
which take the other desk instead of handlers. The desk is given as a function,
because the two desks name each other.

```gleam
// Before, on the bundle desk
|> decisions.handing_over(
  hand: fn(tx, hand_over) {
    decisions.take(invoice_review(), tx, hand_over)
    |> result.replace(Nil)
    |> result.map_error(decisions.DeskRefused)
  },
  recall: fn(tx, recall) {
    decisions.recall(invoice_review(), tx, recall)
    |> result.map_error(decisions.DeskRefused)
  },
)
// and on the delegate desk
|> decisions.returning(with: fn(tx, sent) {
  decisions.returned(orders(), tx, sent)
  |> result.replace(Nil)
  |> result.map_error(decisions.DeskRefused)
})

// After, on the bundle desk
|> decisions.delegating(to: invoice_review)
// and on the delegate desk
|> decisions.returning_to(orders)
```

- **Several points.** Call `delegating` once for each point the bundle point
  hands to, where one handler looked at `hand_over_point`. Call `returning_to`
  once for each bundle point that hands items to this point.
- **A missing connection is refused.** A bundle that settles while an item is out
  at a point its desk is not connected to is refused with `RecallFailed`. The
  verdict on a handed-over item at a desk without `returning_to` is refused with
  `ReturnFailed`. Before, both went through, and the other record kept waiting.
- These leave the public API: the types `HandOver`, `Recall`, `Return` and
  `ReturnOutcome`, and `take`, `recall`, `returned`, `hand_over_point`,
  `recall_point`, `return_of`, `return_bundle` and `return_outcome`. The bundle's
  record holds each result: read its `returned` entries.
- No stored record changes.

### decisions: functions that nothing called are gone

No known application used these. Each has another way, or was an internal step.

| Removed                                                                                                                             | Instead                                               |
| ----------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| `decisions.verdicts`                                                                                                                | `decisions.allowed` on a card                         |
| `learning.as_of`, `learning.prompt`                                                                                                 | the fields `as_of` and `prompt` of the example's JSON |
| `policy.reads`                                                                                                                      | `policy.to_json`, or your own list of the facts       |
| `item_policy.rules`, `item_policy.otherwise`                                                                                        | `item_policy.to_json`                                 |
| `policy.describe_malformed`, `item_policy.describe_malformed`                                                                       | a `case` on `Malformed`                               |
| `view.verdict_to_json`                                                                                                              | the client writes the JSON that `view.verdict` reads  |
| `decisions.item_declared`, `decisions.item_facts`, `occurrence.due`, `ending.admits`, `conformance.checks`, `conformance.run_check` | internal; `conformance.names` names every check       |

### decisions: a turn's verdict takes an optional surface

`Deciding` and `Reviewing`, the inputs of `decisions.turn`, take
`surface: Option(Surface)` in place of `through: String`. No surface is
`None`, where it was `""`. Only an application that calls `turn` itself
changes; `decisions.through(card, surface)` still takes a text.

```gleam
// Before
Deciding(ticket:, by: bia, verdict: Approve, through: "desk")
Deciding(ticket:, by: bia, verdict: Approve, through: "")

// After
Deciding(ticket:, by: bia, verdict: Approve, surface: vocabulary.surface("desk"))
Deciding(ticket:, by: bia, verdict: Approve, surface: None)
```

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

### A page takes a `page.Size`

Every function that reads a page takes `decisions/page.Size` in place of an
`Int`, and a size below 1 is 1:

```gleam
// Before
queue.page(db, for: bia, limit: 50, after: None)

// After
import decisions/page

queue.page(db, for: bia, limit: page.size(50), after: None)
```

With a limit of 0, a reader got an empty page, or an error from PostgreSQL
below 0, and could stop before it had read everything. Now a page is never
empty because of its size. A later read can still find a row after an empty
page: `settled_since` on PostgreSQL holds settlements back while an older
transaction is open.

It applies to every read in `decisions_postgres/queue` that takes a `limit`,
to `deliver_due` and `deliver_notices` of `decisions_postgres`, and to
`queue_page`, `queue_page_for`, `review_queue_of`, `occurrences_of`,
`settled_since` and `expectations` of `decisions_otp/store`. It also applies
to `batch` of `decisions_otp/runtime.Config`: with a batch of 0, the runtime
delivered no wake-up and no notice, and reported no error.

In `decisions_otp`, `queue_page`, `queue_page_for` and `review_queue_of`
answered every occurrence for a limit of 0 or less. If a call relied on that,
call the function without a limit:

- `store.queue(store, set)` for `queue_page(store, set, 0)`;
- `store.queue_for(store, validator)` for `queue_page_for(store, validator, 0)`;
- for `review_queue_of(store, point, 0)`, pass the most you want to read.
  `store.review_queue(store)` lists every point.

### decisions_otp: a job of the `Backlog` goes where `move` puts it

An application that implements `decisions_otp/backlog.Backlog` over its own
store changes it. The compiler finds every place. A store that this
repository supplies needs no change.

One function, `move(tx, received, next)`, replaces six:

| Before                                            | After                                  |
| ------------------------------------------------- | -------------------------------------- |
| `take_wake`, `deliver_notice`, `finish_trigger`   | `move(tx, job, Remove)`                |
| `failed(tx, job, reason)`                         | `move(tx, job, Failed)`                |
| `postpone(tx, job, failures)`                     | `move(tx, job, NotYet(failures))`      |
| `set_aside(tx, job, reason)` after a last failure | `move(tx, job, FailedForGood(reason))` |
| `set_aside(tx, job, reason)` at once              | `move(tx, job, SetAside(reason))`      |

`due`, `undelivered` and `claim_trigger` answer `Received(job, attempts,
version)` in place of the job, and `backlog.as_job` names its kind for `move`.
The new types are `Received` and `Next`. `Handled.Counted` is removed, and a
store no longer answers a count: after `Failed` or `FailedForGood` it is
`received.attempts + 1`.

What a store must add is the version:

- Every insert and every update of a job gives it a number the store never
  gave before, from a sequence for example. A count per row does not do: a
  wake-up that was delivered and is scheduled again would repeat it.
- `schedule` and `add_wake` write nothing for a wake-up that is there, so it
  keeps its version, its failures and its backoff.
- `move` locks the occurrence before its wake-up, compares the version, and
  answers `False`, having changed nothing, when it differs.
- `move` finds the job by what names it: the id of a notice or a trigger, and
  the point, the occurrence and the time of a wake-up. Everything else it
  writes comes from the store's own row, not from `Received`.
- The backoff doubles after each failure, at most 64 times the first, for
  `Failed` and `NotYet` alike.

`stress.Target` has a new field, `blocked`: whether a transaction now waits
for a lock that another holds. On PostgreSQL that is a count over
`pg_stat_activity` with `pg_blocking_pids`. `decisions_otp/stress` checks each
of these rules over any `Backlog`.

The runtime no longer counts, drops, postpones or sets aside a job that
another delivery moved, and reports none of these, where it could emit
`job_failed`, `job_dropped` or `job_set_aside` for it. A transient store
failure is still reported as `job_failed` with `attempts` 0, because the store
then could not say whether the job is there.

`job_set_aside` for a job set aside at once carries the attempts that failed
before, as `aside` shows them, where it carried 0.

`runtime.Config.attempts` below 1 counts as 1: the first counted failure
sets the job aside. No value is refused.

### decisions_otp: the stress suite is no longer published

`decisions_otp/stress` and `decisions_otp/scale` moved to the repository's
`integrations/decisions_otp/bench` package, which is not on Hex. If you wrote a
store and ran the scenarios against it, copy
`integrations/decisions_otp/bench/src/decisions_otp_bench/stress.gleam` into your
tests. `decisions/conformance` stays in `decisions`.

### decisions_postgres: work is set aside in the transaction that ends its job

`decisions_postgres` sets a wake-up or a notice aside, and abandons a
trigger's key, in the transaction that ends the Grind job (ADR-0105).
Nothing changes in the wiring, and there is no migration of this package's
tables. What to check:

- A job that runs out of attempts or snoozes now ends failed
  (`grind.Failed`, `business_failed` in Grind's table), where it ended
  `Discarded`. A trigger's job already ended failed after its last attempt,
  and now does so at its snooze limit too. A job set aside at once still ends
  `Discarded`. Change a query, alert or dashboard that counts discarded
  `decisions.wake`, `decisions.settlement` or trigger jobs.
- `telemetry.set_aside` is emitted by a second job of the same worker, so
  it comes a little later, may repeat, and in rare cases is lost. The queue
  has one more job, succeeded, for each job that set something aside; a
  wake-up and its record share one. A row set aside after
  repeated lease expiries is now reported too, and so is a record that a
  trigger sets aside. Give the triggers the store's name with
  `trigger.with_name` if you set `decisions_postgres.with_name`.
- The reason of a wake-up or a notice at its snooze limit also gives the
  last delivery's own.
- The job of a trigger, wake-up or notice whose final write the database
  refuses no longer ends. Grind keeps its answer and tries the write again after
  one lease of the queue, then twice as long each time, up to the larger of one
  hour and one lease. Each try reports `[grind, diagnostic, ending_failed]`. The handler does not run
  again, so a trigger pays for no further model call. The job stays
  `Executing` until the write succeeds: watch that event. To give up such a
  job by hand, use Grind's `admin.end_answered_in`. `sweep` then gives a
  wake-up or a notice a new job; a trigger's key stays open until its
  `recommend_by`.
- A job that is cancelled while it runs, and whose handler does not succeed,
  sets nothing aside: its row stays pending, and `sweep` gives it a new job.
  A trigger's key then stays open until its `recommend_by`. Before, a
  handler that gave up wrote although its job was cancelled.
- `[grind, job, acknowledged]` and `[grind, job, resolved]` say `Executing`
  for these jobs when they fail, and `[grind, job, ended]` says that one is
  over, with its final state and `failure_cause`. An alert that counts failed
  jobs reads the last.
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
  cases the row is right or `sweep` repairs it, and a trigger's key that
  stays open lapses at its `recommend_by`. Stop the old nodes first when
  every event must arrive.
- An ending of your own on these workers (`worker.with_ending`) runs after
  the package's, in the same transaction. A `worker.with_settlement` of your
  own still replaces the package's.
- `decisions_postgres.with_ending` is new. A worker of your own that must
  record something on a decision when its job fails for good, such as
  `decisions.abandon`, does so in the transaction that ends the job. Use it in
  place of code that works out in the handler whether an attempt is the last
  and then writes in a second transaction.
- It requires `grind >= 0.5.0 and < 0.6.0`, the first with `worker.with_ending`.
  Work through its
  [migration guide](https://github.com/gleam-dream/grind/blob/main/docs/MIGRATION.md#migrating-from-grind-04-to-05)
  too. These points reach every application that runs these workers:

  - **PostgreSQL 17 is the minimum.** On an older server Grind does not
    start. Upgrade the server before you deploy.
  - Grind sets more connection parameters on the pool it starts, and its
    values replace yours. A pooler such as PgBouncer needs the setup in
    Grind's README.
  - Grind refuses to start a pool whose parameters set
    `default_transaction_isolation` to another level than `read committed`.
    Before, it started, and every wake-up failed until it was set aside.
  - A node takes only the jobs whose worker, version and codec versions it
    registers, and leaves the others queued. These workers keep theirs, so
    none of their jobs waits for that reason after this upgrade.

# Smaller changes in decisions 0.9

- A refusal of the other desk behind a hand-over, a recall or a return
  is now the failure of that step: `HandOverFailed`, `RecallFailed` or
  `ReturnFailed`, with the refusal described in its reason. Before, the
  refusal itself came back, as if it were about the bundle or the delegate
  the verb was called on. A wake-up could then be dropped as done though its
  record still waited, and a delegate that did not decode set its bundle
  aside. Contention and an unavailable store (`Redeliver`) still come back
  as they are. No type changed; look for code that matches on a refusal from
  behind a hand-over, a return or a recall:

  - A delegate key that is already taken answers `HandOverFailed`, where it
    answered `KeyTaken`. `KeyTaken` now always means the key given to the
    verb itself.
  - Such a failure is counted and tried again (`Backoff`), then the job is
    set aside with the reason. A taken delegate key never becomes free, and
    each delivery of its trigger runs the try again, so it costs up to the
    worker's attempts (20 unless set), where it cost one. Set fewer attempts
    for a point whose tries are dear.

- `decisions.happened` answers `Error` when a bundle's item cannot be
  recalled or a delegate's result cannot be returned, as every other verb
  does. Before, it answered `Ok`
  with the record under `unreadable`, and the ending stayed without its
  other half: a bundle ended while its delegate still waited, or a delegate
  ended while its bundle still waited for it. Roll the transaction back, which
  the library does not do for you, and deliver the event again. A handler that
  always fails now stops the event for every record about that subject until
  it is repaired. So does a damaged delegate: a record that does not decode
  cannot be recalled. On PostgreSQL, `decisions_postgres.set_aside` on its
  bundle lets the event pass. Nothing undoes that call. It also sets aside
  the bundle's pending wake-ups, so no wake-up ends the bundle at its
  deadline, and it changes none of its delegates. It does not close the
  bundle: a repaired delegate can still return to it, and the policy can then
  release an output that the event made outdated.
  `unreadable` holds only records that could not be read, as `Unreadable` or
  `UnknownOccurrence`. No type changed.
- `decisions_otp/stress`: the random walk (A4) first takes one occurrence to
  each ending it covers: released, rejected, withdrawn and expired. It names
  the one a store cannot reach. Before, any three statuses were enough, so a
  store that could never release passed, and a sound store failed by chance.

- `decisions_postgres.transaction` answers with a `decisions.Refusal`, and
  `transaction_with` with the body's own error type. `Failure` (with
  `RefusedUnrecorded`), `BodyFailure`, `Failed` (with `LibraryFailed` and
  `OwnFailed`), `desk` and `refusing` are gone, so a store that failed is
  written one way, `StoreFailed`, and `decisions.disposition` answers for every
  error.

  After `transaction_with`, match on your own error type. In the example below,
  `OwnFailed(NotSaved(..))` becomes `NotSaved(..)`, and
  `LibraryFailed(Refused(refusal))` becomes `Desk(refusal)`.
  `RefusedUnrecorded` has no successor: `decide` records a refused verdict in
  the verdict's own transaction, so a refusal is no longer answered without
  being recorded.

  ```gleam
  // Before
  case decisions_postgres.transaction(db, body) {
    Error(decisions_postgres.Contended(_)) -> try_again()
    Error(decisions_postgres.Refused(refusal)) -> refused(refusal)
    Error(_) -> outcome_unknown()
    Ok(standing) -> show(standing)
  }
  decisions_postgres.transaction_with(db, fn(tx) {
    use made <- result.try(verb(tx) |> decisions_postgres.desk)
    save(tx, made) |> result.map_error(decisions_postgres.Own)
  })

  // After, with an error type of your own: Desk(Refusal), NotSaved(..)
  case decisions_postgres.transaction(db, body) {
    Ok(standing) -> show(standing)
    Error(refusal) ->
      case decisions.disposition(refusal) {
        // Every `StoreFailed` is here. After `store.Unavailable` the commit
        // may have happened, so do not tell the person it was refused.
        decisions.Redeliver | decisions.Backoff -> try_again()
        decisions.SetAside -> call_an_operator(refusal)
        decisions.Drop -> refused(refusal)
      }
  }
  decisions_postgres.transaction_with(
    db,
    lift: fn(error) { Desk(decisions.StoreFailed(error)) },
    body: fn(tx) {
      use made <- result.try(verb(tx) |> result.map_error(Desk))
      save(tx, made) |> result.map_error(NotSaved)
    },
  )
  ```

  `transaction` takes the place of `refusing`. A body whose error is
  `trigger.SubmitRefusal` needs no mapping: lift with
  `fn(error) { trigger.Refused(decisions.StoreFailed(error)) }`.

  Running a verb again after a store failure is safe: `recommend_once` finds
  what it made, and the same verdict on the same card stands. For work of
  your own, read what is there first.

- `decisions_postgres.transaction` and `transaction_with` answer `store.Contended` (inside `StoreFailed`, or as
  `lift` says) when a statement in the body failed and the body returned `Ok`
  all the same. PostgreSQL rolls such a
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
