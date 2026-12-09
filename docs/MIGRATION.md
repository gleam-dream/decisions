# Migrating to decisions 0.6

decisions 0.6.0 is a breaking release, and the integrations that ship with
it are too. An expectation now states how it ended: it is recommended, or it
lapses, is superseded, withdrawn by the application, or given up with the
failure (ADR-0092). It carries two deadlines, one that ends the expectation
and one that bounds the decision (ADR-0093). A try is an attempt the record
numbers, settled by one rule table (ADR-0094), and the verbs
it replaces are removed (ADR-0095). The integrations expose the core's types,
so each accepts only core 0.6.

### Upgrading: every node first, no rollback

Run 0.6.0 on every node before any 0.6.0 node writes, and do not roll back
afterwards. A 0.5.0 node cannot decode the endings 0.6.0 writes
(`withdrawn`, `gave_up`): it reads such a record as unreadable. It reads an
expectation whose two deadlines differ as one without a deadline, and
ignores the decision deadline. Records 0.5.0 wrote need nothing to be read: 0.6.0 reads
them, and writes them again, byte for byte, and a 0.5.0 `valid_until` keeps
both meanings. A record 0.5.0 left holding only failed attempts, from
`record_failure` on a key nothing expected, is not expected: `attempt`,
`settle` and `withdraw_expectation` refuse it `NotExpected`. Give it an
expectation with `expect` (decisions_postgres' `bound_legacy` does it in
bulk) before a worker tries it; until then `recommend_once` still
recommends it and a newer event still supersedes it, so no such record is
left without a way to end.

On decisions_postgres, migration 5 is the fence: from it on a 0.5.0 node
fails instead of reading or writing, and there is no way back. The order is
under [Upgrade in this order](#upgrade-in-this-order).

## decisions

### The cause of an ending lives in `decisions/ending`

`ExpiryCause` and its variants moved from `decisions/vocabulary` to
`decisions/ending`, and its codec from `decisions/wire`, because a give-up
carries a `model.Failure` and `vocabulary` cannot name it. The stored form
is unchanged.

```gleam
// Before
import decisions/vocabulary.{DeadlinePassed, Superseded}

assert known.status == occurrence.Expired(DeadlinePassed)
wire.expiry_cause(cause)
wire.expiry_cause_decoder()

// After
import decisions/ending.{DeadlinePassed, Superseded}

assert known.status == occurrence.Expired(DeadlinePassed)
ending.cause_to_json(cause)
ending.cause_decoder()
```

### Two new endings

`ending.ExpiryCause` gains `Withdrawn(reason: String)` and
`GaveUp(failure: model.Failure)`. An exhaustive match over it adds two
branches. A give-up keeps on its ending the failure it gave up on, whatever
else the record holds. A recommendation that comes after a lapse, a
withdrawal or a give-up is kept, and the occurrence it begins is `Expired`
with that cause: nothing runs, shows or releases (ADR-0092).
`occurrence.ended_before(occurrence)` says which ending it followed.

### `EndedBefore(cause)` replaces `SupersededBefore` and `DeadlinePassedBefore`

One refusal names every ending before a recommendation. Its disposition is
`Final`, as theirs was. The lapse instant is on the record
(`occurrence.Pending.recommend_by`), not on the refusal.

```gleam
// Before
case decisions.read(desk, tx, occurrence: key) {
  Error(decisions.SupersededBefore(event:)) -> done(event)
  Error(decisions.DeadlinePassedBefore(deadline:)) -> lapsed(deadline)
  ...
}

// After
case decisions.read(desk, tx, occurrence: key) {
  Error(decisions.EndedBefore(ending.Superseded(event:))) -> done(event)
  Error(decisions.EndedBefore(cause)) -> ended(cause)
  ...
}
```

### An expectation has two deadlines

`entry.Expected`'s `valid_until` is two fields, `recommend_by` (the record
lapses at it) and `decide_by` (a bound of the occurrence's effective
deadline, or `None`), and so are `occurrence.Pending`'s, beside the
`trigger` of the record's first entry. `pending.valid_until` is
`pending.recommend_by`. An entry whose two deadlines coincide is stored as
`valid_until`, as 0.5.0 stored it; one whose deadlines differ stores
`recommend_by` and, when there is one, `decide_by`. The new members are read
strictly: no null, no instant past the year 9999, no `decide_by` without a
`recommend_by` or earlier than it.

### The head says how a record ended

`store.Head` gains `ended: Option(ending.Ending)`, `attempts: Int` and
`last_failure: Option(model.Cause)`. `ended` is
`BeforeRecommendation(cause)` when the expectation ended and
`AfterRecommendation(cause)` when the occurrence expired after it began,
and is set exactly when the status is `Expired`. A stage admits only some causes
(`ending.admits`): `Withdrawn` and `GaveUp` end only an expectation,
`Recalled` only an occurrence; `ending.decoder` refuses any other pair. A constructor of a head
adds the three fields. An adapter of your own stores and returns them: the
conformance check "the head comes back as written" now writes an ended head
with a give-up's failure and expects it back whole.

### Coverage counts the new endings

`learning.Coverage` gains `recommended_in_time`, `withdrawn_before` and
`gave_up_before`, and a record whose expectation lapsed, was withdrawn or
given up counts as such also when a late recommendation came after it;
before, it counted only as expected. An expected record recommended before
its expectation ended counts as `recommended_in_time`, so the other
columns partition `expected`: each expected record counts in exactly one.
A record that only ever held failed attempts, which 0.5 counted as
superseded when it was, counts in none. A constructor or a pattern that
names every field adds the three.

### `expect` takes an expectation with its deadline

`expect` takes one `Expectation`, built by `decisions.expectation`, which
always carries `recommend_by`: `Within(duration)`, counted on the store clock
after the key's lock, or `At(instant)`. It answers where the key stands
(`Standing`) instead of `Nil`. `expect_until` and the deadline-less `expect`
are removed (ADR-0095).

```gleam
// Before
use Nil <- result.try(decisions.expect(
  desk, tx, key:, trigger:, about: subject,
))
use Nil <- result.try(decisions.expect_until(
  desk, tx, key:, trigger:, about: subject, valid_until: closes,
))

// After
use _standing <- result.try(decisions.expect(
  desk, tx, key:,
  expectation: decisions.expectation(
    trigger:, about: subject, recommend_by: decisions.Within(duration.hours(1)),
  ),
))
// One instant that ends the expectation and bounds the decision, as
// `expect_until` did:
use _standing <- result.try(decisions.expect(
  desk, tx, key:,
  expectation: decisions.expectation(
    trigger:, about: subject, recommend_by: decisions.At(closes),
  )
    |> decisions.decided_by(at: closes),
))
```

`expect` again with the same trigger and subject writes only an earlier
deadline. A key that ended answers `Ended(cause)` and one recommended answers
`Recommended(first)`, whatever the trigger; another subject, and another
trigger while the key is open, are refused `ExpectedOtherwise`. Where 0.5
refused `expect` on an ended key with `SupersededBefore` or
`DeadlinePassedBefore`, 0.6 answers `Ok(Ended(cause))`: the admitting
transaction commits.

### A failure is a settled try: `record_failure` becomes `attempt` and `settle`

`record_failure` and `record_failure_with` are removed. A try is an
`Attempt` the record numbers; `settle` records at most one failed attempt
per number, so two deliveries of a job that hold the same number record
their failure once (a delivery that takes its try after a failure
committed holds the next number and records the next attempt), and the
first recommendation whatever its number (ADR-0094). A failure needs an
expectation: `attempt` and `settle` on a key nothing expects are refused
`NotExpected` (`Retry`).

```gleam
// Before: in the transaction after the model failed
decisions.record_failure(desk, tx, key:, trigger:, about: subject, failure:)
// Result(List(Attempt), Refusal), and a repeated call recorded it twice

// After: take the try, run the model outside any transaction, settle it
case decisions.attempt(desk, tx, key:) {
  Ok(decisions.Open(attempt)) -> run_and_settle(attempt)
  Ok(decisions.Recommended(_)) | Ok(decisions.Ended(_)) -> done()
  Error(refusal) -> Error(refusal)
}
// ...
decisions.settle(desk, tx, attempt:, with: decisions.Failed(failure))
// Ok(Open(next)) to try again later; GaveUp(failure) to stop for good;
// Recommend(proposal) for an answer.
```

`record_failure_with(.., evidence:)` is the failure's own `evidence`:
`decisions.Failed(model.Failure(..failure, evidence: [exchange, ..failure.evidence]))`.

### `occurrence.Attempt` is `occurrence.FailedAttempt`

A failed attempt on the record is `occurrence.FailedAttempt` (fields
unchanged), so it is not mistaken for `decisions.Attempt`, the right to
settle one try. `Pending.attempts`, `Occurrence.attempts` and
`NotRecommended(attempts)` hold `FailedAttempt`s.

### The try number comes from the attempt

An application that counted the failed attempts on the record to number its
next try, or to decide to give up, reads the number from the attempt.

```gleam
// Before
let tries = case decisions.read_record(desk, tx, key:) {
  Ok(decisions.NotBegun(pending)) -> list.length(pending.attempts) + 1
  _ -> 1
}
case tries > budget {
  True -> give_up()
  False -> try_again(tries)
}

// After
let assert Ok(decisions.Open(attempt)) = decisions.attempt(desk, tx, key:)
case decisions.attempt_number(attempt) >= budget {
  // The last try: settle it GaveUp(failure) if it fails.
  True -> last_try(attempt)
  False -> try_again(attempt)
}
```

`attempt_due(attempt)` is when the expectation lapses, to plan a backoff
within it.

### An expected key has one door: `KeyExpected`

A key that has an expectation, open or ended, is recommended only by
settling a try; `recommend_once` on it is refused `KeyExpected`
(`Poisoned`: set the job aside, the trigger still waits). `recommend` and
`recommend_once` on a key nothing expects are unchanged. A late
recommendation, after a lapse, a withdrawal or a give-up, comes only from a
try taken before the ending.

```gleam
// Before: the job of an expected key
decisions.recommend_once(desk, tx, key:, proposal:)

// After: take the try, run the model, settle it
let assert Ok(decisions.Open(attempt)) = decisions.attempt(desk, tx, key:)
// ...
decisions.settle(desk, tx, attempt:, with: decisions.Recommend(proposal))
```

### A hand-over's key is not expected

A delegate occurrence's key belongs to its hand-over: `expect`, `attempt`,
`settle` and `withdraw_expectation` refuse it with `ReservedParent(bundle)`,
and a hand-over whose key an application expected first is refused
`KeyExpected`.

### An expectation can be withdrawn

`decisions.withdraw_expectation(desk, tx, key:, reason:)` ends an open
expectation `Withdrawn(reason)`, with one settlement notice. It needs no
try and keeps no failure: after a try that failed, settle it
`GaveUp(failure)` instead, so the record says why. A
recommendation that comes after is kept, starts expired and runs nothing.

### `model.retryable` is `model.repeat_may_differ`

Same answers, a name that says its scope: whether repeating the same call
may give a different answer. It says nothing about a fresh attempt or about
the expectation, which only the application ends.

```gleam
// Before
model.retryable(failure.cause)

// After
model.repeat_may_differ(failure.cause)
```

## decisions_otp

- `isolated.Attempted`'s `Superseded(event)` and `Lapsed(deadline)` are one
  `Ended(cause: ending.ExpiryCause)`.
- `isolated.recommend` and `recommend_when` work an expected key: they take
  the key's try before the model runs and settle it after, with `Recommend`
  or `Failed`, so workers handed one job at once record at most one
  failure per try and one recommendation; a delivery that comes after a
  failure committed takes the next try. Expect the key in the transaction that admits the job: a key
  nothing expects is refused `NotExpected` before the model runs. A key that
  ended answers `Ended(cause)` and runs no model. A precondition that says
  skip leaves the try unsettled. `in:` is now a transaction over the opaque
  `isolated.Step`; `store.transaction(s, _)` and
  `decisions_postgres.refusing(db, _)` are passed as before.
- `decisions_otp/worker` is new: `worker.work(desk, in:, source:, key:,
try:)` is one delivery of an expected key, taking its try, running the
  application's `try` outside any transaction and settling what it came to,
  the path `isolated.recommend` takes (ADR-0097). The try answers
  `Ran(outcome)`, `NotStarted(reason)` (nothing written; delivered again)
  or `Stop(reason)` (the expectation is withdrawn with the reason).
  `worker.handled` turns the result into what `Config.work` returns. A
  `work` that called `attempt` and `settle` by hand calls it instead.
- `runtime.submit(backlog, tx, desk, key:, expecting:, payload:)` admits a
  trigger: it expects the key with the caller's `Expectation`, whose
  `recommend_by` is the trigger's deadline, and submits the job in the same
  transaction, once per key. Replace `Backlog.submit` with it: a trigger
  whose key nothing expects is refused `NotExpected` by the worker, counted
  (`Backoff`) on every delivery and set aside after `attempts`.
- A trigger job 0.5 submitted has no expectation, so the worker meets
  `NotExpected` until it is set aside. Before 0.6 workers start, admit each
  such trigger again with `runtime.submit`: its key is expected, a key that
  holds 0.5's failed attempts keeps them and its next try follows them, and
  no second job is queued for a key already expected.
- Then run `store.bound_legacy(store, desk, recommend_by:, batch:)` once
  per point for the rest: every record 0.5 left undated (failed attempts
  only, or expected with no deadline) is expected again with its own
  trigger and subject and the deadline you choose, as
  `decisions_postgres.bound_legacy` does. `Within(span)` counts from the
  run, as `expect` counts it, at each record's write, so a positive span
  never ends a record at once; a deadline already past ends them all at once, each with its notice.
  It returns how many it bounded, skips a record dated or ended since it
  was selected, and is safe to run again.
- A Grind job that carries an expected key (the recipe in
  `decisions_postgres`'s worker test) withdraws the key's open expectation
  before every discard: a `SetAside` or `Drop` refusal, the snooze limit, a
  `Backoff` on the last attempt. A worker that mapped `SetAside` straight to
  `worker.Discarded` withdraws first, as the recipe does. A withdrawal that
  fails snoozes the job, so give `with_max_snoozes` room past your own
  snooze limit: Grind ends a job snoozed past it without asking.
- A trigger set aside withdraws its key's open expectation in the same
  transaction, with the reason `"set aside: "` and the job's reason: the
  record ends now, `Withdrawn`, with its notice, where it used to lapse at
  its deadline. A follower sees that ending.
- `store.expectations(store, point:, limit:, after:)` lists a point's
  records that have not begun, with the fields and order of
  `decisions_postgres/queue.expectations`.
- The shared stress suite has thirty scenarios: S21a to S21d race
  `attempt`, `settle` and `withdraw_expectation`, and S21e races one job
  through `isolated.recommend`. An adapter that runs the suite by index adds
  five. B1 and B7 now admit with `runtime.submit` and work with
  `worker.work`.

```gleam
// Before
Ok(isolated.Superseded(event)) -> done()
Ok(isolated.Lapsed(deadline)) -> done()

// After
Ok(isolated.Ended(_cause)) -> done()
```

```gleam
// Before
store.transaction(s, fn(tx) { jobs.submit(tx, key, payload) })
runtime.config(jobs, points:, work: fn(submitted) {
  decisions.recommend_once(desk, tx, key: submitted.key, proposal: classify(submitted))
  ..
})

// After
store.transaction(s, runtime.submit(jobs, _, desk, key:, payload:,
  expecting: decisions.expectation(trigger:, about:,
    recommend_by: decisions.Within(duration.hours(1)))))
runtime.config(jobs, points:, work: fn(submitted) {
  worker.work(desk, in: store.transaction(s, _), source: "app",
    key: submitted.key, try: fn(_attempt) {
      worker.Ran(decisions.Recommend(classify(submitted)))
    })
  |> worker.handled
})
```

## decisions_postgres

### Upgrade in this order

1. **Stop every 0.5.0 node.** From migration 5 on, a 0.5.0 node fails: its
   load and append raise SQLSTATE 55000 naming the upgrade, so it neither
   reads nor writes. One left running fails every delivery it takes, and a
   wake-up or notice delivered again past the store's snooze limit is set
   aside, which `sweep` does not bring back.
2. **Migrate** (`decisions_postgres.migrate`, or the shipped
   `priv/migrations` file of version 5). The jobs admitted before wait in
   Grind.
3. **Start the 0.6.0 nodes.** They deliver the waiting jobs. Do not start
   one before migrating: against an older schema every verb fails with a
   `Conflict` that says to run `decisions_postgres.migrate`, and a delivery
   that fails on its last attempt is set aside.
4. **Run `backfill_heads(store, db, batch:)`** once, until it returns. It
   fills the ending, failed attempts and last failure of every head written
   before the migration, from its entries, one transaction per batch, and
   returns how many it filled. 0.6.0 is correct without it, since a head's
   status is always right; until it runs, `decisions_postgres.head`,
   `Inspection.head` and the queue reads show no ending, no attempts and no
   last failure on those heads, and `queue.expectations` no trigger. A second run fills none.
5. **Run `bound_legacy(db, desk, recommend_by:, batch:)`** once per point.
   It gives every record of the point that has not begun and has no
   deadline (one 0.5.0 left holding failed attempts only, or expected with
   no deadline) the deadline you pass, by `expect` with the record's own
   trigger and subject, and returns how many it bounded. A record dated
   or ended since it was selected is left as it is. `Within(span)` counts
   from the moment `bound_legacy` runs, not from when each record began, so
   a positive span never ends a record at once. **A deadline already past,
   an `At` before now or a `Within` of zero or less, ends every such record
   at once** as `Ended(DeadlinePassed)`, each with its notice: one run can end
   many old keys together. Until it runs, such records have no deadline,
   never lapse, and appear last in `queue.expectations`, with no deadline.

### Migration 5 cannot be undone

Migration 5 is the one migration with no way down: its `down` refuses with
an error that decisions 0.6 has no rollback to 0.5. A 0.5.0 node would read
an expectation whose two deadlines differ as one with no deadline, and fail
to read a record that ended `Withdrawn` or `GaveUp`. Take a backup before
you migrate if you may need to go back.

### What migration 5 changes

- It adds the head's `ended` and `last_failure` columns as nullable `text`
  holding JSON, as entries do (`jsonb` refuses U+0000, which a failure's
  reason may hold), and `attempts` as a nullable `integer`. All of its
  columns have no default, so it is a catalog change that reads and rewrites no row; a
  head written before it holds `NULL` in them, which is what
  `backfill_heads` looks for.
- It adds `first_trigger`, the trigger of the record's first entry as JSON
  text, so it holds whatever the trigger holds, which the append writes on a
  record's first write and only `queue.expectations` reads, and the partial index
  `decisions_occurrences_expectations` over the records not begun, by
  deadline. Building the index reads `decisions_occurrences` once inside
  the step.
- `queue.expectations(db, point:, limit:, after:)` lists a point's records
  not begun from the head alone, the soonest `recommend_by` first, each
  with its key, subject, trigger, deadline, failed attempts and last
  failure.
- It renames version 1's `decisions_load` to `decisions_load_v5` and adds
  `decisions_append_v5`, the append that writes them; 0.6.0 calls only these. The old `decisions_load` and the
  old fifteen-argument `decisions_append` become stubs that raise SQLSTATE 55000. No 0.5.0 node writes after the migration, so every head written
  after it is whole.
- Once it holds the migration's advisory lock, the step waits at most five
  seconds for each lock it takes after, first its `ALTER`'s on
  `decisions_occurrences`, so it fails rather than queue every query behind a
  long transaction; if it gives up, run `migrate` again. The wait for the
  advisory lock itself, held while another node migrates, is not bounded.
- `scripts/test-postgres.sh s21` runs the S21 scenarios and the S22
  expectation races against PostgreSQL ten times each.

## decisions_fabric

- `Admission`'s `RecordFailure(failure)` is settled as a try: expect the
  run's key and settle its try with `decisions.Failed(failure)`, or with
  `decisions.GaveUp(failure)` when the run is the key's only try. The
  admitting example in the README does the latter.
- It requires `fabric >= 0.8.1 and < 0.9.0`: a read's argument is Fabric's
  `tool.read_key`, and a reconciliation is read with `tool.reconciled`. What
  counts as a read and how it is named do not change, so records written
  before name their reads the same way.

# Migrating to decisions_fabric 0.2

`decisions_fabric` 0.2.0 (tag `decisions_fabric-v0.2.0`) changes one
signature and fixes a lost read; it still accepts `decisions` 0.5 and
`fabric` 0.8.

- `recommendation` returns `Result(Admission(output), EvidenceFailed)`, not
  `Result(Admission(output), String)`. `EvidenceFailed(read:, reason:)`
  names the read the evidence store failed to keep; map `failed.reason`
  where you used the string.
- A `Succeeded` result of a listed tool is a read whatever the listed
  definition's output codec reads today, once a model attempt was started
  with it (`action.id.turn < snapshot.turns_used`); a delegation to a
  sub-agent is never a read
  ([ADR-0091](adr/0091-a-fabric-runs-reads-are-derived-from-its-record.md#adr-0091)).
  Under 0.1.0, a run recorded before
  a change to a read tool's output was recommended without that read, its
  evidence or the signals computed from it.

  Such an occurrence cannot be repaired by admitting the run again:
  `recommend_once` with its key finds the occurrence already recorded and
  writes nothing, and a record is never rewritten. To find one, look for a
  recommendation explained by a Fabric run (`RunAnswer` or `RunAction`) that
  holds no reads while its run, if Fabric still retains it, made calls of a
  listed read tool. It stays on the record as it was recorded. If it is
  not yet released, an event its point declares (`decisions.superseded_by`),
  reported about its subject with `decisions.happened`, supersedes it as any
  other; either way, a correct
  recommendation comes from a new request under a new key, admitted by
  0.2.0. 0.1.0 was tagged for less than a day, and its only known consumer
  never deployed it.

- A `Reconciled` result, under the same rule, is a read unless it is
  Fabric's form for a reconciled failure or note: an object with exactly
  one member, whose key is `error` or `unconfirmed` and whose value is text,
  of any size. `{"error": 42}`, and an object with more members, are
  reads.
- `replayed` fails with `ReadFailed(read, argument, reason)` when a recorded
  content does not decode with the candidate tool's output codec.

```toml
decisions_fabric = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_fabric-v0.2.0", path = "integrations/decisions_fabric" }
```

# Migrating to decisions 0.5

decisions 0.5.0, decisions_otp 0.5.0 and decisions_postgres 0.6.0 are
breaking releases. A source returns the content of a read and the library
names it (ADR-0089), a run reads a snapshot (ADR-0082), every exported
example replays exactly (ADR-0083), and each read is kept once (ADR-0084). The integrations expose
the core's types, so each accepts only core 0.5; they are tagged once core
0.5.0 is on Hex.

| Package              | From  | To    | What changes for the application                                                                                                                                                                                                                                                                       |
| -------------------- | ----- | ----- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `decisions`          | 0.4.0 | 0.5.0 | `Sources.read` returns content; `model.Captured` and `learning.Read` removed; `vocabulary.Reads`; `Example` is opaque; a run reads a snapshot; `model.Contradicted`, `ContradictoryReads` and `learning.TwoContents`; `widened` is an overlay; each read is kept once; twenty-three conformance checks |
| `decisions_otp`      | 0.4.0 | 0.5.0 | accepts core 0.5; an isolated child reads the snapshot; a killed model keeps its reads                                                                                                                                                                                                                 |
| `decisions_postgres` | 0.5.0 | 0.6.0 | accepts core 0.5; no migration                                                                                                                                                                                                                                                                         |
| `decisions_fabric`   | none  | 0.1.0 | new: the reads a Fabric 0.8 agent run received, as decisions reads (ADR-0091)                                                                                                                                                                                                                          |

```toml
[dependencies]
decisions = ">= 0.5.0 and < 0.6.0"
decisions_otp = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_otp-v0.5.0", path = "integrations/decisions_otp" }
decisions_postgres = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_postgres-v0.6.0", path = "integrations/decisions_postgres" }
```

### Running mixed versions

Do not run 0.4 and 0.5 nodes against one store. Upgrade every node to 0.5
before any 0.5 node can record a failure: a 0.5 node records the new cause
`contradicted` on a failed attempt, and a 0.4 node cannot read that entry,
so it cannot fold the record it sits on. There is no rolling upgrade across
this release for the core's stored entries, as for the `decisions_postgres`
migrations of 0.5.0. Records written by 0.4 need nothing: 0.5 reads them.

## decisions

### A source returns content, and the library names the read

`Sources.read(name, argument)` returns `Result(String, Failure)`: the
content the read returned. The library names the read from the call,
`Ref(kind: name, id: argument, revision: model.digest(content))`, which
`model.reference(name:, argument:, content:)` gives. A source can no longer
put a read under another read's name, so the snapshot, the record and a
replay key every read alike. `model.Captured` is removed.

`model.capture` takes `name:` and `argument:` (for `source:` and
`request:`), stores the content under `model.reference` of them and returns
the content. A source built on it changes only in its labels:

```gleam
// Before
read: fn(name, argument) {
  memory.transaction(store, model.capture(
    memory.evidence(),
    _,
    source: name,
    request: argument,
    fetch: balance,
  ))
  // Result(model.Captured, String): `captured.ref` and `captured.body`
  |> result.map_error(model.ReadFailed(name, argument, _))
  |> result.map_error(model.failure)
}

// After
read: fn(name, argument) {
  memory.transaction(store, model.capture(
    memory.evidence(),
    _,
    name:,
    argument:,
    fetch: balance,
  ))
  // Result(String, String): the content
  |> result.map_error(model.ReadFailed(name, argument, _))
  |> result.map_error(model.failure)
}
```

A source written by hand returns the content and drops its `Ref`:

```gleam
// Before
read: fn(name, argument) {
  Ok(model.Captured(ref: Ref(name, argument, "1"), body: "8000"))
}

// After
read: fn(_name, _argument) { Ok("8000") }
```

A model reads the content directly: `sources.read("balance", id)` is the
content where it was `captured.body`. Where an application needs the
reference of content it captured itself, such as for `decisions.expand`,
it calls `model.reference`. A source that kept evidence under a revision
of its own keeps it under the digest instead.

`learning.Read` is removed: the export's read is its reference, whose kind
is the read's name and whose id its argument. `learning.reads(example)` is
`List(#(Ref, String))` and `Archive.reads` returns `List(Ref)`. For a
record written by 0.4, an archive returns the reference the record holds,
with the revision the 0.4 source gave; one named by `model.reference`
works as well, since the export compares reads by their content and keeps
the record's reference. The
`decision-example.v2` document is unchanged.

### Reads are a type, and an example is opaque

A recommendation's, an abstention's and a failure's `reads` are
`vocabulary.Reads`, an opaque type: each read once, in the order first
received, with one content per read. Take `vocabulary.no_reads` for none,
build them with `vocabulary.reads(list)`, which returns `Result(Reads, vocabulary.TwoContents)`:
a reference given twice is kept once, and two contents for one read are
refused. Read them with `vocabulary.received(reads)`. A run whose reads give
one read two contents fails with the new cause
`model.Contradicted(read, argument)`: a reporting model that reports a read
the run answered must report the reference the library gave it
(`model.reference`), not a revision of its own;
add it where you match every `model.Cause`.

`recommend`, `recommend_once` and `record_failure` refuse reads that give
one read two contents, on the recommendation, across it and the stages
that abstained, or on the failure, with the new refusal
`ContradictoryReads(vocabulary.TwoContents)`, disposition `Poisoned`.
`wire.reads_decoder`, `wire.explanation_decoder` and `wire.decode_recommendation`
decode such reads no more. A record written by 0.4 that holds them is
still read back by the store as stored, its card still decodes on a
client, and every verb on it works; only an application's new proposal or
failure holding such reads is refused.
So a proposal built by hand is what the store gives back. `wire.reads` and
`wire.reads_decoder` write and read `Reads`.

```gleam
// Before
Recommendation(output:, by:, explanation:, signals: [], reads: [])
assert recommendation.reads == [ref]

// After
Recommendation(output:, by:, explanation:, signals: [], reads: vocabulary.no_reads)
assert vocabulary.received(recommendation.reads) == [ref]
```

A record written by 0.4 that holds one read with two contents still
decodes, folds and shows on a card as stored; nothing is migrated, and its
export is refused with `learning.TwoContents`.

`learning.Example` is opaque. Read it with `learning.as_of`,
`learning.known`, `learning.prompt`, `learning.context`, `learning.reads`
and `learning.expansions` (for `example.known` and the other fields); only
`learning.example` builds one and `learning.widened` changes one.

### A run reads a snapshot

Within one `model.run`, a read of a name and argument that already answered
answers again with the content it gave first, whoever makes it: a later
stage of a cascade, a model the model runs, a tool reading through the
`Sources` from a process of its own, or an `isolated.model` child. A read
that failed is not remembered, so a retry receives what the source answers
then. A read made after the run ended is answered by the source and neither
remembered nor recorded, as before. Every run takes its own snapshot of the
sources it is handed (ADR-0087): a run inside a run over the outer run's
sources answers as the outer one does, and a run over sources of its own
receives one content for each of its reads, in whichever process it runs.

A model that reads one value twice in a run to see it change, such as a
model that polls a job until it finishes, now receives the first content
every time. Give each poll its own argument:

```gleam
// Before
let status = sources.read("job", id)

// After
let status = sources.read("job", id <> "#" <> int.to_string(attempt))
```

The snapshot changes no type. Because one run never receives two contents for one read,
a replay of a record written by 0.5 gives every reader, every stage of a
cascade included, the content it received.

### An example replays exactly

`learning.example` refuses a record whose reads hold one read, by name and
argument, with two contents, with the new error
`learning.TwoContents(name, argument, first, second)`. Only a record written
before 0.5 can hold one: a cascade whose stages read a value that moved, or
a model that read one value twice and saw it change. Such a record still
decodes, folds and shows on a card; only its export is refused. A read
held twice with one content is kept. The same holds for a read the
archive's `reads` returns: one the record holds under another reference is
refused when the two references do not resolve to one content, and kept
once when they do. Add a branch where you match every `ExportError`:

```gleam
case learning.example(occurrence, as_of:, from: archive) {
  Ok(example) -> keep(example)
  Error(learning.TwoContents(name:, argument:, ..)) -> skip(name, argument)
  Error(other) -> report(other)
}
```

`learning.widened` lays what validators opened over the reads instead of
appending it: an opened read answers a read of the same name and argument
in that read's place, and one the model never made is added after the
reads. `read_tally` over a widened example counts an opened read once, in
the place of the read it answers.

### Each read is kept once

A recommendation, a cascade's abstentions and a failure hold each read
once, in the order first received; 0.4 kept a read made twice twice. Code
that counted a read's repeats on `recommendation.reads`, `failure.reads`
or `learning.reads(example)` sees one. A recommendation built with a read twice is
stored with it once. An entry written by 0.4 that holds a read twice still
decodes, with the repeat collapsed into the first; nothing is migrated.
`learning.read_tally` counts each distinct read once for the recommendation
that made it and once for each failed attempt that made it, so its counts
drop for a model that read one value several times in a run.
`wire.reads` and `wire.reads_decoder` write and read them.

### A delegate occurrence counts no reads

`learning.read_tally` skips a delegate occurrence (one whose parent is
`ParentBundle`): the bundle's model made its reads, and they are counted
once, on the bundle. A delegate point's read tally is now empty, widened
or not, so what its validators opened is not tallied either. The
delegate still carries the bundle's reads on its recommendation.

## decisions_otp and decisions_postgres

- An adapter of your own changes no function of its `Port`. The conformance
  suite has twenty-three checks: the new one, "a recommendation comes back
  from the store as it was returned", admits a recommendation with reads of
  its own and reads on a cascade stage that abstained, and expects the
  store to give both back as written, in order.
- decisions_postgres 0.6.0 has no migration. Its schema stays at version 4,
  the one decisions_postgres 0.5.0 ends at, and its SQL and its API are
  those of 0.5.0: reads are kept inside the entry documents the core
  encodes. A database at version 4 needs nothing; one below it applies
  migrations 3 and 4 as the 0.4 guide below says.
- `isolated.model` runs its child inside the caller's run and is observed
  there. A model killed at its deadline or for its heap now has on its
  failure the reads an observed model received before the kill, and
  `isolated.recommend` records them on the failed attempt. A killed
  reporting model reported nothing and has none. What a model that answers
  or fails in its process records is unchanged. The model around a killed
  child counts its own later reads (ADR-0088).

# Migrating to decisions 0.4

decisions 0.4.0, decisions_otp 0.4.0 and decisions_postgres 0.5.0 are breaking
releases. The 0.2 and 0.3 member-bundle API is removed, and a bundle is now one
occurrence whose output is an ordered list of named commands (ADR-0077). Its
commands are pre-judged by an item policy, judged item by item, and may be
handed one at a time to a delegate point; a policy may deny (ADR-0078). An
act given on a card can say what it came through (ADR-0081). The
integrations expose the core's types, so each accepts only core 0.4; they are
tagged once core 0.4.0 is on Hex.

| Package              | From  | To    | What changes for the application                                                                                                                            |
| -------------------- | ----- | ----- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `decisions`          | 0.3.0 | 0.4.0 | member bundles removed; `decisions/bundle`, `bundle_point`, `decide_bundle` added; `Point` and `Desk` take a kind; `Deny`; item policies; hand-over         |
| `decisions_otp`      | 0.3.0 | 0.4.0 | accepts core 0.4; no bundle index and no bundle stress scenario                                                                                             |
| `decisions_postgres` | 0.4.0 | 0.5.0 | accepts core 0.4; no `members`; migration 3 drops the head's bundle columns; migration 4 admits the `handed_over` and `returned` entry kinds; `decide_with` |

```toml
[dependencies]
decisions = ">= 0.4.0 and < 0.5.0"
decisions_otp = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_otp-v0.4.0", path = "integrations/decisions_otp" }
decisions_postgres = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_postgres-v0.5.0", path = "integrations/decisions_postgres" }
```

Both integrations accept Sinal 0.2 and 0.3 (`sinal = ">= 0.2.0 and < 0.4.0"`).

## decisions

### Member bundles are removed

`vocabulary.Bundle`, `vocabulary.bundle`, `bundle_key`, `bundle_size`,
`MalformedBundle`, `decisions.recommend_bundle`, `recommend_member`,
`member_key`, `bundle_lock`, `bundle_lock_prefix`, `Member`, `members`,
`is_complete`, the refusal `BadBundle` with `BundleFault`, the `bundle` field
of `entry.Recommended`, `occurrence.Occurrence` and `store.Head`, the port's
`members` function, the two bundle checks of `decisions/conformance` and
invariant I9 of `decisions/testing` are gone. `vocabulary.Item`, `item`,
`item_name` and `MalformedItem` stay: a bundle names its commands with them.
`MalformedItem` loses `SlashInItem`: the slash was refused only to keep a
member's key unambiguous, so `vocabulary.item` now accepts any name that is
not empty. Drop the variant from a `case` that names it.

A `recommended` entry written by 0.3 with a `bundle` member still decodes; the
member is not read. **Drain open 0.3 bundles before upgrading**: their members
stay ordinary occurrences, but nothing reads their bundle any more, so a
follower that waited for `is_complete` would never start the follow-on.

### A point and its desk have a kind

`Point` and `Desk` take one more type parameter, the point's kind:
`Ordinary` for a point declared with `decisions.point`, `Bundled` for one
declared with `decisions.bundle_point`. Add it wherever the types are
written; nothing changes at run time for an ordinary point.

```gleam
// Before (0.3)
pub fn point() -> Point(Refund)
pub fn desk() -> Desk(Refund, Tx)

// After (0.4)
import decisions.{type Desk, type Ordinary, type Point}

pub fn point() -> Point(Refund, Ordinary)
pub fn desk() -> Desk(Refund, Ordinary, Tx)
```

`decide` and `review` take an ordinary desk. Code that works for a desk of
either kind (reading, recommending, opening a card, waking) takes a type
variable: `Desk(o, kind, tx)`.

### A bundle is one occurrence whose output is a list of commands

Make each command data, a value of the application's union type, and declare a
point whose output is the ordered list. One operator judges the whole list in
one verdict; the one release hands the final list to the gated tool.

```gleam
// Before (0.3): one occurrence per line, followed by a follower.
decisions.recommend_bundle(lines, tx, bundle: "report-7", items: [...])

// After (0.4): one occurrence whose output is the list.
let point = decisions.bundle_point("deploy.plan", of: command_codec)
let assert Ok(plan) = bundle.new([#(migrate, Run("migrate")), #(build, Run("build"))])
decisions.recommend_once(desk, tx, key: "deploy-9", proposal: proposal_of(plan))
decisions.decide_bundle(
  desk,
  tx,
  card,
  decisions.judging(card)
    |> bundle.change(build, to: Run("build --release"), reason: Reason("needs the release flag", None)),
)
```

- `decide_bundle` takes a judgment, started from the card with
  `decisions.judging(card)` and built with `bundle.keep`, `change`,
  `remove`, `add`, `move` and `hand_over`, or with `bundle.whole(judging(card),
final:, reasons:)` for an interface that edits the whole list. It gives
  `Approve` when the list the judgment leaves equals the list shown, and
  otherwise `Correct(final, Reason(decisions.revised, None))`: the
  category `"revised"`, with no reason for the whole. Every corrected,
  removed or added item needs a reason; a move alone does not. A judgment
  is refused `BadJudgment` for an item the list does not hold, and
  `NothingLeft` when it removes every item. Reject
  outright with `reject_bundle(desk, tx, card, reason:, reasons:)`, and
  review a sampled release with `review_bundle` or
  `reject_reviewed_bundle`. To approve the list as shown, give the judgment
  as it starts.
- These four are the only verdict verbs of a bundle point: its desk is a
  `Desk(Bundle(o), Bundled, tx)`, which `decide` and `review` do not
  accept, so a list is never corrected without its item reasons. The
  bundle's codec is the point's: read it with `decisions.codec(point)`.
- A correction on a bundle point asks the policy again on the facts of the
  final list: the facts computed from the list, and neither the
  recommender's signals nor a consulted point's answer, which describe the
  list that was replaced. A rule that needs one of those asks the policy's
  default. The corrected list is released only when that answer proceeds
  or the corrected list's approvals meet it; otherwise it waits for whoever
  the new answer asks.
- A bundle is never empty: `bundle.new([])` is `Error(Empty)`. Model
  abstaining as a command of its own.
- The refusals `UnknownItem(item)`, `ReasonGivenTwice(item)` and
  `ReasonMissing(item)` are new, all `Final`. A `case` over `Refusal` that
  lists every variant needs them.
- `entry.Decided` and `entry.Reviewed` gain `reasons: List(#(Item,
Reason))`; a pattern that lists every field needs it.
  `occurrence.item_reasons` returns them as `ItemReason(by, item, reason)`.
- Measure with `bundle.diff(recommended, final)` (`Kept` and `Corrected`
  carry `moved`) and `learning.bundle_tally`, `bundle_precision`,
  `bundle_recall`; the tally reads reviews.

### A policy may deny

`policy.Outcome` gains `Deny(reason)`: add a branch where you match every
outcome. A first answer that denies rejects the occurrence by the policy, and
`occurrence.Rejected` now names its decider: `Rejected(reason:, by:)`, with
`by` `ByPolicy(version)` or `ByValidator(subject)`. Patterns that list its
field change to `Rejected(..)` or name `by`. `occurrence.account` answers
`Denied(version, reason)` for a policy's rejection. A verdict a deny forbids is
refused `PolicyDenies(reason, rollback)`; keep it with `record_refusal`.
`policy.Malformed` gains `DenyWithoutReason` and `policy.Fault` gains
`ReservedFact`.

### Item policies, judgment counts and hand-over are new

A desk without an item policy behaves as before. With one
(`decisions.item_policy(desk, under:)`, facts from `decisions.item_fact`),
each command is pre-judged and a bundle with an item still needing a person
never proceeds. Every bundle point declares seven judgment counts
(`fact.pending()` and the others): an application fact of one of those names
on a bundle point is refused by `publishable`. Hand-over needs the delegate
points declared on the bundle point (`decisions.hands_to`),
`decisions.handing_over` on the bundle desk and `decisions.returning` on the
delegate desk, whose handlers fail with `HandlerFailure` (wrap a verb's
refusal in `DeskRefused`). `HandOver`, `Return` and `Recall` are opaque:
pass them to `take`, `returned` and `recall` as the handlers receive them.
`take` recommends the delegate occurrence itself, and its release runs no
tool: a delegate desk drives whatever tool its point has for occurrences
recommended at it directly. A delegate occurrence hangs from its bundle
with the new `vocabulary.ParentBundle`, which `recommend` and
`recommend_once` refuse (`ReservedParent`); a `case` over `Parent` that
lists every variant needs it. A return only records:
the bundle is then due at once, and its next wake-up asks the policy again
and releases the list it lets through, so deliver wake-ups.

### The record

- `entry.Event` gains `HandedOver` and `Returned`; `entry.kinds` lists twenty
  kinds.
- `entry.PolicyApplied` gains `items`, `item_version`, `standing` and
  `deny_asks`, `entry.Decided` gains `judged`, and `entry.VerdictRefused`
  gains `denied_by`; patterns that list every field need them.
  Records written by 0.3 decode with them empty.
- `vocabulary.ExpiryCause` gains `Recalled`.
- `Refusal` gains `PolicyDenies`, `ItemUnjudged`, `BadJudgment`, `NothingLeft`,
  `ItemHandedOver`, `NotHandedOver`, `HandOverFailed`, `ReturnFailed`,
  `RecallFailed` and `ReservedParent`; `disposition` classifies each.
- `occurrence.Status` gains `WaitingForReturns`, for a bundle that waits
  for the items it handed over (a head keeps it as `recommended`), and
  `ItemState` is as ADR-0078 describes; the card
  document gains `items`.

### An act given on a card can carry the surface it came through

`decisions.through(card, surface)` says what the act given on a card comes
through, such as `"desk"` or `"mcp:claude-desktop"` (ADR-0081). Every entry that
records a person's judgment given on that card keeps it: `decided`, `reviewed`,
`handed_over`, and `verdict_refused` however the verdict was refused. The
library never reads it. A card from `open` or `resume` has none, and an act
given without one is stored with no `surface` member. `through` never fails:
an empty text leaves the card with no surface, and a text longer than
`vocabulary.max_surface_bytes` (255) is cut.

```gleam
card
|> decisions.through("mcp:" <> client)
|> decisions.decide(desk, tx, _, Approve)
```

`entry.Decided`, `entry.Reviewed`, `entry.HandedOver` and
`entry.VerdictRefused` gain a last field,
`surface: Option(vocabulary.Surface)`; `vocabulary.surface_name` gives its
text. A pattern with `..` compiles unchanged; a pattern that names every
field, or a constructor, adds it.

`occurrence.verdicts`, `occurrence.verdict` and `occurrence.reviews` return
`occurrence.Given(by, verdict, surface)` records in place of pairs, so the
surface is read where the verdict is:

```gleam
// Before
list.map(occurrence.verdicts(known), fn(pair) { pair.0 })

// After
list.map(occurrence.verdicts(known), fn(given) { given.by })
```

No migration is needed: the surface is a member of the entry's stored text,
written only when there is one. The export always writes it, as `null` when
there is none (see the export below).

### What a model run received

A model run keeps what it received (ADR-0079).

- A failure has one shape. `model.Failure` is now the record
  `Failure(cause, evidence, reads)`, and its former variants are
  `model.Cause`: `NotRecorded`, `ReadFailed`, `Deadline`, `Raised`,
  `ProviderFailed`, `Undecodable` and `Declined`. `WithEvidence`,
  `model.with_evidence`, `model.evidence_of` and `model.without_evidence` are
  removed: build the record, and read `failure.cause` and `failure.evidence`.

  ```gleam
  // Before
  Error(model.Declined("no statement line"))
  Error(model.with_evidence(model.Undecodable("not json"), [exchange]))
  result.map_error(read(), model.ReadFailed(name, argument, _))
  case model.without_evidence(failure) { model.Deadline(_) -> retry() .. }

  // After
  Error(model.failure(model.Declined("no statement line")))
  Error(model.Failure(model.Undecodable("not json"), [exchange], []))
  read()
  |> result.map_error(model.ReadFailed(name, argument, _))
  |> result.map_error(model.failure)
  case failure.cause { model.Deadline(_) -> retry() .. }
  ```

  A source (`Sources`, `Resolver`, `Reader`) fails with the same record, so
  a model still passes a source's failure on with `result.try`.
  `model.retryable` and `model.describe` take the cause.
  `model.failure_to_json` and `model.failure_decoder` become
  `model.cause_to_json` and `model.cause_decoder`.

- A failure from `model.run` has the reads the model received before it
  failed in `reads`.
- `entry.AttemptFailed` and `occurrence.Attempt` hold the failure whole:
  `attempt.evidence` becomes `attempt.failure.evidence`, the reads are
  `attempt.failure.reads`, and the cause `attempt.failure.cause`. The stored
  entry is unchanged but for its new `reads` member, and attempts written by
  0.3 decode with none.
- `vocabulary.Explanation` gains `Cascaded(first, rest, answer)`: add a
  branch where you match every variant. `vocabulary.abstained` lists its
  abstentions and `vocabulary.answering` gives the explanation of the stage
  that answered.
- A recommendation's reads keep repeats, in the order received.
- `model.cascade` takes models: `cascade(stages: List(Model(output)))`.
  `model.Stage` and `model.stage` are removed. Pass a model where you passed
  `model.stage(model)`, and wrap a stage function in the constructor that
  says how its reads are counted, `model.new(stage)` for a stage that uses
  every answer it reads.
- A stage abstains in one way: it fails with the cause `Declined` and no
  evidence, and the next stage runs (a decline used to stop the cascade). A
  stage that returned `Ok(None)` returns
  `Error(model.failure(model.Declined(reason)))`, and the reason is kept on
  the record. A decline that names evidence still stops the cascade.
- `learning.read_tally` and `learning.times` are new.

### Measurement

`learning.bundle_tally` counts an item no person judged as `unverified`, not
kept, and takes precision and recall over person-judged items. An item
counts as judged when a person judged it on the bundle, in a verdict, a
hand-over or a review, or at the delegate point it was handed to. So a list
no person judged at all, on the bundle or at a delegate point, now has every
item unverified, and precision and recall over such lists change. Such a list
counts in the new `BundleTally.unchecked`, not in `as_proposed`: a list
counts as proposed or as modified only when a person judged it or one of
its items. Code that builds a `BundleTally` names `unchecked`. A proposal the
policy denied counts in `denied`, not `rejected`. `learning.policy_tally`,
`learning.deny_tally` and `learning.escalations` are new.

`learning.bundle_replay(examples, candidate)` scores a candidate's lists by
the rules of `bundle_tally`, and `learning.answer(example, candidate)`
returns a candidate's answer on one example; both are new.

### The export is `decision-example.v2`

`learning.example_to_json` writes `"format": "decision-example.v2"`, and
`v1` is not written any more. Every member of `v1` is there unchanged. Six
members follow them on every document: `item_policy_version` (`null`
without an item policy), `pre_judgments`, `items`, `item_reasons`,
`hand_overs` and `returns`, each an empty array when there is nothing to
say. Each element of `verdicts` gains a `surface` member, and each element
of `hand_overs` has one: the surface the act came through, or `null`. A
reader that matched the format name accepts the new one; a reader that
refuses unknown members accepts these six and `surface`.

## decisions_otp and decisions_postgres

- An adapter of your own drops `members` from its `Port` and `bundle` from
  its `Head`. The conformance suite has twenty-two checks, and the invariant
  check I1 to I8.
- decisions_postgres has **migration 3**
  (`priv/migrations/20261203000000-decisions_postgres_v3.sql`). It drops
  what migration 2 added for member bundles: the head's `bundle_key` and
  `bundle_size` columns, their check, their index and the `decisions_append`
  of seventeen arguments. **Upgrade every node to 0.5.0 first, then apply
  it**: 0.5.0 calls the append of fifteen arguments, which exists at schema
  version 2, 3 and 4, and a 0.4.0 node calls the one the migration drops, so
  it would refuse every append afterwards. Dropping the columns rewrites
  nothing. Run `migrate(db)`, or the SQL file with the application's tool.
- decisions_postgres has **migration 4**
  (`priv/migrations/20261203010000-decisions_postgres_v4.sql`), applied with
  migration 3. It replaces `decisions_entries_kind` with a check over the
  twenty kinds, added `NOT VALID` and left so: it reads and rewrites no row,
  every earlier row passed the narrower check, and every new row is checked.
  `ALTER TABLE decisions_entries VALIDATE CONSTRAINT decisions_entries_kind`,
  in a transaction of its own, marks it valid without blocking a write. Until it is applied an append that holds a
  `handed_over` or `returned` entry is refused, so apply it before a bundle
  desk hands an item over.
- `decisions_postgres.decide` takes an ordinary point's desk.
  `decisions_postgres.decide_with(db, desk, give)` runs any verdict verb,
  such as `decide_bundle`, in a transaction of its own and keeps a tool's
  refusal on the record the same way.
- The shared stress suite has twenty-five scenarios: "each bundle starts
  exactly one follow-on" is gone.

# Migrating to decisions 0.3

decisions 0.3.0, decisions_otp 0.3.0 and decisions_postgres 0.4.0 are
breaking releases. The core's API changes as the sections below describe. The
integrations expose the core's types, so each accepts only core 0.3, and each
adds a committed `head` read; decisions_postgres adds `with_settlement`.

| Package              | From  | To    | What changes for the application                                                                                               |
| -------------------- | ----- | ----- | ------------------------------------------------------------------------------------------------------------------------------ |
| `decisions`          | 0.2.0 | 0.3.0 | a bundle item is a `vocabulary.Item`; a tool can answer `Contended`; `decisions.showing` is public                             |
| `decisions_otp`      | 0.2.0 | 0.3.0 | accepts core 0.3; `store.head` reads a committed head without a lock                                                           |
| `decisions_postgres` | 0.3.0 | 0.4.0 | accepts core 0.3; `head` reads a committed head without a lock; `with_settlement` runs verbs in Grind's settlement transaction |

```toml
[dependencies]
decisions = ">= 0.3.0 and < 0.4.0"
decisions_otp = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_otp-v0.3.0", path = "integrations/decisions_otp" }
decisions_postgres = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_postgres-v0.4.0", path = "integrations/decisions_postgres" }
```

decisions_postgres 0.4.0 adds no migration: a database at this package's
migration 2 is current.

## decisions

### A bundle item holds no slash

A bundle member's item is a `vocabulary.Item`, built with
`vocabulary.item(name:)`, which refuses an empty name (`NoItemName`) and a name
with a slash (`SlashInItem`). In 0.2 an item was free text, so bundle `a` with
item `b/c` and bundle `a/b` with item `c` named the same key, `a/b/c`, and the
second was refused as `BadBundle(KeyOutsideBundle)`, `Poisoned`. Member ids keep
their form: the bundle's key, a slash and the item.

```gleam
// Before (0.2)
decisions.recommend_member(desk, tx, of: bundle, item: "l1", proposal:)
decisions.recommend_bundle(desk, tx, bundle: "report-7",
  items: [#("l1", line_1), #("l2", line_2)])
decisions.member_key(bundle, "l1")

// After
let assert Ok(l1) = vocabulary.item(name: "l1")
let assert Ok(l2) = vocabulary.item(name: "l2")
decisions.recommend_member(desk, tx, of: bundle, item: l1, proposal:)
decisions.recommend_bundle(desk, tx, bundle: "report-7",
  items: [#(l1, line_1), #(l2, line_2)])
decisions.member_key(bundle, l1)
```

Where item names come from data, build the `Item` where the data enters and
refuse a name `item` refuses there. An application that escaped slashes in its
item names no longer needs to.

### A tool can say it was contended

`vocabulary.Stop` has a third case, `Contended(detail)`: the guard, the release
check or the executor wrote nothing and may be sent again at once, because a
lock of its own waited too long or a verb it ran was contended. The verb fails
with `StoreFailed(store.Contended(detail))`, which a runtime delivers again
uncounted and `decisions_postgres` reports as `Contended`. In 0.2 a tool could
only answer `Unsure`, so the verb failed with `ToolUnsure`, counted toward
setting the job aside, and was described as a tool that could not tell.

`decisions.stop_for(refusal)` maps a nested verb's refusal, or a store error of
the tool's own (`StoreFailed(error)`), to a `Stop`: contention stays
`Contended`, another `Transient` or `Retry` refusal is `Unsure`, and a
`Poisoned` or `Final` one is `Refuse`.

```gleam
// Before (0.2)
decisions.inform(payouts, tx, occurrence: id, from: "risk", facts:)
|> result.map_error(fn(refusal) {
  case decisions.disposition(refusal) {
    decisions.Transient | decisions.Retry ->
      vocabulary.Unsure(decisions.describe(refusal))
    decisions.Poisoned | decisions.Final ->
      vocabulary.Refuse(decisions.describe(refusal))
  }
})
store.lock(tx, "party:" <> id)
|> result.map_error(fn(error) { vocabulary.Unsure(store.describe(error)) })

// After
decisions.inform(payouts, tx, occurrence: id, from: "risk", facts:)
|> result.map_error(decisions.stop_for)
store.lock(tx, "party:" <> id)
|> result.map_error(fn(error) { decisions.stop_for(decisions.StoreFailed(error)) })
```

A `case` over `Stop` adds the `Contended` branch.

### The "same showing again" rule is a function

`decisions.showing(occurrence, by: validator, latest:)` returns the ticket of
the validator's latest showing while `open` would return that showing again,
and `None` when `open` would record a new one: when another entry than a
showing was recorded after it, or an input drifted to another revision. `open`
applies this function, so the answer is the one `open` gives. It is new, so no
call changes; an application that restated the rule to decide whether a card it
would present is the showing already recorded calls it instead.

```gleam
// Before: the application's own copy of the rule
let unchanged = my_unchanged_showing(current, validator, latest)

// After
let unchanged = decisions.showing(current, by: validator, latest:)
// Some(ticket): `open` returns that showing again and records nothing.
// None: `open` records a new showing.
```

## decisions_postgres

### A worker's settlement can run verbs in Grind's transaction

`decisions_postgres.with_settlement(worker, settle)` is
`worker.with_settlement` for an application's worker whose settlement runs
verbs: `settle` receives Grind's settlement transaction as a `Tx`. In 0.3 a
`Tx` could only be opened on the pool, so such a settlement ran its verbs in a
second transaction, which committed even when Grind rolled its own decision
back and tried again. Nothing changes for code that does not use it.

```gleam
// Before (0.3): two transactions.
|> worker.with_settlement(fn(_transaction, job) {
  use _ <- result.try(
    decisions_postgres.transaction(pool, decisions.report(desk, _,
      occurrence: abandoned.input(job), effect: Uncertain("abandoned")))
    |> result.map_error(decisions_postgres.describe),
  )
  Ok(worker.ConfirmFailure("abandoned"))
})

// After: one.
|> decisions_postgres.with_settlement(fn(tx, job) {
  use _ <- result.try(
    decisions.report(desk, tx,
      occurrence: abandoned.input(job), effect: Uncertain("abandoned"))
    |> result.map_error(decisions.describe),
  )
  Ok(worker.ConfirmFailure("abandoned"))
})
```

## decisions_otp and decisions_postgres

### An application reads a committed head with `head`

`decisions_otp/store.head(store, id)` and
`decisions_postgres.head(pool, occurrence: id)` return the committed head of one
record without a lock: where it stands, the sets it waits for, who may not
decide it. The inspection (`store.inspection()`, `decisions_postgres.inspection()`)
is for `decisions/conformance` and `decisions/testing`; do not route cards or
check whether an occurrence waits through it.

```gleam
// Before: the test-only inspection, in a transaction.
store.transaction(s, store.inspection().head(_, id))

// After
store.head(s, id)
decisions_postgres.head(pool, occurrence: id)
```

A head may be out of date a moment after it is read. No verb takes one: a verb
loads and locks the record itself, so a card opened on a stale head is refused
(`NotAwaiting`, `AlreadyDecided`) rather than decided.

# Migrating to decisions 0.2

decisions 0.2.0, decisions_otp 0.2.0 and decisions_postgres 0.3.0 are breaking
releases. They move the three packages onto json_blueprint 3, Sinal 0.2 and
Grind 0.3, which are breaking releases themselves. The public API of each
package exposes types of those libraries (`json_blueprint`'s `Codec` in
`decisions/wire` and `decisions/view`, Sinal's `Event` in both `telemetry`
modules, Grind's `Grind` in `decisions_postgres.new`), so an application must
move to the same majors.

| Package              | From  | To    | What changes for the application                                                                                                                                 |
| -------------------- | ----- | ----- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `decisions`          | 0.1.1 | 0.2.0 | json_blueprint 3; card documents encode outputs of any depth and size; a policy's default asks a person; a verb on `decisions/memory` runs only in a transaction |
| `decisions_otp`      | 0.1.1 | 0.2.0 | Sinal 0.2: a handler belongs to the process that attached it; a verb runs only in a transaction; ids are UUIDs; accepts core 0.2                                 |
| `decisions_postgres` | 0.2.1 | 0.3.0 | Sinal 0.2 as above; Grind 0.3 and its schema version 15; a verb runs only in a transaction; accepts core 0.2                                                     |

## Install

`decisions` is on Hex. The integrations are taken from this repository by Git
tag.

```toml
[dependencies]
decisions = ">= 0.2.0 and < 0.3.0"
json_blueprint = ">= 3.0.0 and < 4.0.0"

decisions_otp = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_otp-v0.2.0", path = "integrations/decisions_otp" }
sinal = ">= 0.2.0 and < 0.3.0"

decisions_postgres = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_postgres-v0.3.0", path = "integrations/decisions_postgres" }
grind = ">= 0.3.0 and < 0.4.0"
pog = ">= 4.1.0 and < 4.2.0"
pgo = ">= 0.20.0 and < 0.21.0"
```

List `json_blueprint` and `sinal` only when the application imports them.
Then run `gleam deps update decisions json_blueprint sinal grind`,
`gleam build --warnings-as-errors` and `gleam test`.

## decisions 0.2.0

### json_blueprint 3 is required

The core requires `json_blueprint >= 3.0.0 and < 4.0.0`. A point's codec built
with `wire.codec` and the card codec from `view.codec` are json_blueprint 3
codecs, so the application's own json_blueprint code moves to 3.0 with them.
json_blueprint's
[migration guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md)
lists its changes; the codec combinators that a point's codec is written with
are unchanged.

```toml
# Before
json_blueprint = ">= 2.2.0 and < 3.0.0"

# After
json_blueprint = ">= 3.0.0 and < 4.0.0"
```

### A card document encodes an output of any depth or size

json_blueprint 3 adds a 128-level depth bound to `value.default_limits()`,
which already bounded text to 1 MiB. When the card document, or a codec from
`wire.blueprint`, held a value in its JSON form (a `wire.plain` output, the
recommender, the explanation, the facts), the core re-read the text it had
just encoded with those limits. On json_blueprint 3 an output nested deeper
than 128 levels would therefore fail to encode. The core now parses that text,
which it wrote itself, with `value.unlimited()`.

```gleam
// An output whose wire.plain encoder writes 200 nested arrays.
let codec = wire.blueprint(wire.plain(encode, decoder))

// Before: the core re-read the text with value.default_limits(), so an output
// over 1 MiB failed, and on json_blueprint 3 so does one nested deeper than 128
// levels: Error(EncodeError([], Custom("the value does not encode")))
blueprint.to_json(codec, deep_output)

// After (0.2.0): Ok, with the encoder's own JSON.
blueprint.to_json(codec, deep_output)
```

Nothing to change in the application. An output schema deeper than 128 levels
also no longer stops `view.codec` from encoding a card.

### Decoding a client's card text is bounded

Decoding text that a client sent stays the application's call, with
json_blueprint's limits. `codec.decode_json(view.codec(output), text)` now
refuses a document nested deeper than 128 levels with
`InvalidJson(DepthLimitExceeded(128))`, as well as one larger than 1 MiB. Raise
the bound when the outputs need it:

```gleam
// Before (json_blueprint 2): only the 1 MiB bound applied.
codec.decode_json(view.codec(output), text)

// After: pass the bounds the outputs need.
let limits = value.default_limits() |> value.with_max_depth(512)
codec.decode_json_with_limits(view.codec(output), text, limits)
```

`view.verdict` and `wire.parse` now read through json_blueprint too; see below.

### A policy's default asks a person, and an unknown condition asks it

A policy's `otherwise` is now an `Eligible`: who is asked when no rule holds.
A policy proceeds or consults only through a rule whose condition holds. A
condition over an absent or mistyped fact is unknown, and the first unknown
condition stops the reading: the policy asks `otherwise`, whatever the later
rules say. In 0.1 an unknown condition only failed to match, so a policy whose
default proceeded released a recommendation that lacked the fact it tested.

`Policy` is opaque. Build it with `policy.new`, which refuses what no point
could use (fewer than one approval, a nested `Several`, an empty `Either`, a
sample outside 0 to 100, a hold of zero or less) with `List(Malformed)`. Read
it with `policy.version`, `policy.rules` and `policy.otherwise`. A default that
proceeded or consulted becomes a last rule with the new `Always` condition.

```gleam
// Before (0.1)
Policy(
  version: 1,
  rules: [When(policy.at_least(risk, 0.5), Ask(AnyoneHolding("risk")))],
  otherwise: Proceed(Never, None),
)

// After (0.2): the same policy, and a missing or mistyped risk asks `risk`.
policy.new(
  version: 1,
  rules: [
    When(policy.at_least(risk, 0.5), Ask(AnyoneHolding("risk"))),
    When(policy.Always, Proceed(Never, None)),
  ],
  otherwise: AnyoneHolding("risk"),
)
```

- A policy that would consult the same point twice now asks `otherwise`.
- A rule over a fact that is only sometimes present, such as a consulted
  point's answer, which exists only after the consult, stops the reading when
  the fact is absent. Guard it with `known` inside an `All`: a condition in
  `All` that fails makes the whole `All` fail rather than unknown, so the rule
  is skipped and the policy reads on.

  ```gleam
  // Before (0.1): an absent risk answer did not match, and later rules applied.
  When(policy.is(risk_level, "high"), Ask(AnyoneHolding("head")))

  // After (0.2): without the guard, an absent risk answer asks `otherwise`.
  When(
    All([policy.known(risk_level), policy.is(risk_level, "high")]),
    Ask(AnyoneHolding("head")),
  )
  ```

- `policy.waited(minutes)` reads `fact.waited_minutes`, which only
  `policy.timeline` supplies. `policy.evaluate` has no waited time, so a
  condition over it is unknown there and the policy asks `otherwise`. A test or
  a tool that reads a policy with an escalation step reads it through
  `policy.timeline(policy, by, facts, waited: minutes)`, as the desk does.
- `policy.Fault` keeps `UndeclaredFact` and `WrongKind`, which `publishable`
  and `inform` report. `TooFewApprovals`, `SampleOutOfRange`, `NestedSeveral`,
  `EmptyEither` and `NonPositiveHold` move to `policy.Malformed`, described by
  `policy.describe_malformed`. `Unpublishable` no longer carries them.
- The stored JSON changes: `otherwise` holds an eligibility (`{"t": "anyone",
"set": "finance"}`) instead of an outcome, and `{"t": "always"}` is a
  condition. A policy stored by 0.1 does not decode; publish each version
  again in the new form. A stored policy that `new` refuses does not decode.

### Each fact has one source: signals, answers and output facts

A point declares a consulted point's answer with `decisions.answer`, apart
from the model's signals. In 0.1 both were declared with `signal` and read
from one list, so a model's signal with the answer's name stood in for the
consulted point and could skip the consult.

```gleam
// Before (0.1)
decisions.point("billing.payment", codec) |> decisions.signal(cleared)

// After (0.2)
decisions.point("billing.payment", codec)
|> decisions.answer(cleared, from: "compliance")
```

- `recommend` refuses a recommendation whose signals hold a fact not declared
  with `signal`, or of another type, with `InvalidFacts` (`Poisoned`). Declare
  every signal the model sends.
- `inform` accepts a fact only when it is declared as an answer from the
  point that informs.
- Declaring a name again, with `fact`, `signal` or `answer`, replaces its
  earlier declaration.
- `decisions.facts_of(point, output)` is replaced by
  `decisions.policy_facts(point, recommendation, informed:)`, which reads each
  fact from its declared source only.

### A client's verdict is read strictly, and outputs stay exact

`view.verdict` and `wire.parse` read a client's text through json_blueprint
within `value.default_limits()`: more than 1 MiB or 128 levels is refused, a
key given twice is refused, and numbers are exact. In 0.1 they used
`gleam/json`, which kept one of two repeated keys and rounded a correction such
as `12345678901234567.89` to a float.

An output is also stored exactly. A recommendation, a verdict or an assessment
is written as a json_blueprint `Value`, so a point whose codec uses exact
numbers keeps them through the store and the release.

```gleam
// Before (0.1)
let assert Ok(verdict) = view.verdict(text, codec)   // Error: json.DecodeError
let assert Ok(body) = view.verdict_to_json(verdict, codec)
json.to_string(body)

// After (0.2)
let assert Ok(verdict) = view.verdict(text, codec)   // Error: codec.DecodeError
let assert Ok(text) = view.verdict_to_json(verdict, codec)
```

- `view.verdict` and `wire.parse` return json_blueprint's `codec.DecodeError`.
- `view.verdict_to_json` and `learning.example_to_json` return JSON text.
- `wire.encode`, `wire.recommendation`, `wire.verdict` and `wire.assessment`
  return a json_blueprint `Value`; write it with `value.to_string`.
- `wire.decoder`, `wire.verdict_decoder`, `wire.recommendation_decoder` and
  `wire.assessment_decoder` are removed. Read a `Value` with `wire.decode`,
  `wire.decode_verdict`, `wire.decode_recommendation` and
  `wire.decode_assessment`, or use `wire.verdict_codec` with json_blueprint.
- Records stored by 0.1 decode unchanged.

### A bundle member is admitted under its bundle's lock and key

Admitting a member of a bundle now holds the bundle's lock, so members
admitted by concurrent transactions never exceed its size. In 0.1 two
transactions could each see room and both commit, and the bundle then never
completed. A member's key is scoped by its bundle, so a member delivered again
is found.

```gleam
// Before (0.1)
let bundle = vocabulary.Bundle(key: "report-8", size: 2)
decisions.recommend_once(desk, tx, key: "report-8/l1",
  proposal: proposal |> decisions.in_bundle(bundle))
decisions.recommend_bundle(desk, tx, bundle: "report-7",
  items: [#("report-7/l1", line_1), #("report-7/l2", line_2)])

// After (0.2)
let assert Ok(bundle) = vocabulary.bundle(key: "report-8", size: 2)
decisions.recommend_member(desk, tx, of: bundle, item: "l1", proposal:)
decisions.recommend_bundle(desk, tx, bundle: "report-7",
  items: [#("l1", line_1), #("l2", line_2)])
```

- `vocabulary.Bundle` is opaque: build it with `vocabulary.bundle`, which
  refuses an empty key or a size below one, and read it with `bundle_key` and
  `bundle_size`.
- `decisions.in_bundle` is removed; `recommend` and `recommend_once` admit no
  bundle member. The member's key is `decisions.member_key(bundle, item)`;
  expect it or record its failed attempts under that key.
- `BundleFault` loses `NoBundleKey` and `EmptyBundle`, which are now
  `vocabulary.MalformedBundle` (carried by `Malformed` from
  `recommend_bundle`), and `RepeatedItem` names the item.
- `bundle_lock_prefix` is reserved, as `subject_lock_prefix` is.

A member's id changes form. In 0.1 the application chose each member's key, in
any form (`report-8:summary`); in 0.2 it is `member_key(bundle, item)`, the
bundle's key, a slash and the item (`report-8/summary`). The library derives
it, so the application stores the bundle and the item, not the id.

- A member recorded by 0.1 keeps its old id. A trigger admitted under 0.1 and
  delivered again under 0.2 is admitted under the new key, as a second
  occurrence of the same item: `recommend_member` looks for the member under
  `member_key(bundle, item)`, and in PostgreSQL a head written before the
  package's migration 2 carries no bundle, so `members` does not count the old
  member either. Let every bundle that 0.1 admitted settle, and its triggers
  stop being redelivered, before 0.2 admits members.
- Code that parsed a member's id, or built it by hand, calls
  `decisions.member_key` instead.
- A member's id holds a slash and every character of the bundle's key, so it
  is not safe as one segment of a URL path. An application that puts an
  occurrence id in a path encodes it (`uri.percent_encode` from `gleam/uri`)
  and decodes it before it looks the occurrence up.

### What an application may read

An occurrence id is opaque, except that a bundle member's id is
`member_key(bundle, item)`. The inspection (`decisions/memory.inspection`,
`decisions_otp/store.inspection`, `decisions_postgres.inspection`) is for
`decisions/conformance` and `decisions/testing`: an application does not route
cards, list occurrences or check whether one still waits through it, and its
shape may change with the conformance suite. Read through a verb
(`decisions.read`, `read_record`), or through the reads each store offers
outside a verb: `decisions_otp/store`'s queues, pages, `entries` and `heads`,
and `decisions_postgres/queue`. To list every record of a point for an export,
page through `decisions_postgres/queue.occurrences_of` (or
`decisions_otp/store.occurrences_of`) and read each record in a short
transaction of its own, rather than reading every record in one transaction,
which holds each record's lock until the export ends.

### A tool answers `vocabulary.Stop`, and the port passes it back typed

`Stop`, with `Refuse` and `Unsure`, moves to `decisions/vocabulary`, and the
port's `atomically` carries it typed. In 0.1 the desk sent it to the port as
prefixed text and parsed it back, so an adapter that changed the text turned
`Unsure` into a refusal for good.

```gleam
// Before (0.1)
Error(decisions.Refuse("refunds go to companies"))
atomically: fn(tx, body: fn(Tx) -> Result(List(Ref), String)) { .. }

// After (0.2)
Error(vocabulary.Refuse("refunds go to companies"))
atomically: fn(tx, body: fn(Tx) -> Result(List(Ref), vocabulary.Stop)) { .. }
```

### A card opened again is the same showing

`open` returns the validator's latest showing, with the same ticket and no new
entry, when nothing but showings was recorded after it and the inputs drifted
no further. A released, sampled occurrence opens only to someone `review`
admits; anyone else gets `NotEligible`. A model's raise is recorded with a
reason of at most 1 024 bytes (`model.max_reason_bytes`).

### The conformance suite runs every check in a transaction

`decisions/conformance.Adapter` has no `handle`: no port call runs outside a
transaction. `transaction` returns what its body returned, so the checks pass
a value such as a new id out of it. An adapter's `transaction` that wraps a
generic transaction function compiles unchanged once the field is gone.

```gleam
// Before (0.1)
conformance.Adapter(port:, inspect:, handle: store,
  transaction: fn(body) { memory.transaction(store, body) }, cleanup:)

// After (0.2)
conformance.Adapter(port:, inspect:,
  transaction: fn(body) { memory.transaction(store, body) }, cleanup:)
```

### A verb on the in-memory store runs only in a transaction

`decisions/memory` has a transaction type, `memory.Tx`, which only
`memory.transaction` makes. In 0.1 the `Memory` was also the port's
transaction value, so a verb called on it outside `transaction` kept whatever
it wrote before it failed: a release that ran the tool and appended its
entries, then failed on the settlement notice, left the record and the effect
behind. Now `memory.port()`, `memory.inspection()` and `memory.evidence()` are
over `Tx`, and so are a desk, a gated tool and an audit built on them.

```gleam
// Before (0.1)
let desk: Desk(Refund, Memory) = decisions.desk(point, .., over: memory.port())
decisions.read(desk, store, occurrence: id)
memory.put(store, "account", "open")
memory.get(store, "account")
testing.check(store, memory.inspection(), audits)

// After (0.2)
let desk: Desk(Refund, Tx) = decisions.desk(point, .., over: memory.port())
memory.transaction(store, decisions.read(desk, _, occurrence: id))
memory.transaction(store, fn(tx) { Ok(memory.put(tx, "account", "open")) })
memory.transaction(store, memory.get(_, "account"))
memory.transaction(store, testing.check(_, memory.inspection(), audits))
```

- The reads a test makes outside a verb take the `Memory`: `queue`,
  `queue_for`, `review_queue`, `entries`, `heads`, `wakes`, `notices` and the
  clock's `now`. The test controls `set_clock`, `advance`, `take_due`,
  `snooze`, `tamper` and `restart` take it too.
- Application rows (`get`, `put`) stay on `Tx`, as in `decisions_otp`: a gated
  tool reads and writes them in the transaction that releases it. Inside a
  tool, read the clock through the port, `memory.port().now(tx)`.
- `model.capture(memory.evidence(), ..)` takes a `Tx`: capture a read in a
  transaction of its own, `memory.transaction(store, model.capture(memory.evidence(), _, ..))`.

### The store's clock can fail, and a lock timeout is a `LockTimeout`

The port's `now` returns `Result(Timestamp, StoreError)`; the desk turns its
error into `StoreFailed`. In 0.1 an adapter that could not read its clock had to
make up a time. `store.LockTimeout` is the longest a transaction waits for an
occurrence's lock, a whole number of milliseconds of at least one, built with
`store.lock_timeout(milliseconds:)`; `store.default_lock_timeout` is 4 seconds.

```gleam
// Before (0.1)
now: fn(tx) { read_clock(tx) },

// After (0.2)
now: fn(tx) { Ok(read_clock(tx)) },
let assert Ok(timeout) = store.lock_timeout(milliseconds: 250)
```

## decisions_otp 0.2.0

### A handler belongs to the process that attached it

The package depends on `sinal >= 0.2.0 and < 0.3.0`. Its events
(`decisions_otp/telemetry`) and the moments they are emitted are unchanged.
Sinal 0.2 detaches a handler when the process that attached it exits, for any
reason, including a normal return. A handler attached by a setup function that
a short-lived process runs stops observing as soon as that process ends, and
no error says so.

```gleam
// Before (Sinal 0.1): the handler outlived the process that ran setup.
pub fn setup() -> Nil {
  let _ = sinal.observe(telemetry.job_set_aside(), alert)
  Nil
}

// After (Sinal 0.2): attach from the process that stays alive, such as an
// actor's initialiser under the application's supervisor.
actor.new_with_initialiser(1000, fn(subject) {
  let _attachment = sinal.observe(telemetry.job_set_aside(), alert)
  actor.initialised(Nil) |> actor.returning(subject) |> Ok
})
```

`sinal.detach` now returns `Error(Nil)` for an attachment that is already
gone: detached before, removed after a failure, or released because its owner
exited. Treat it as "already gone". Sinal's diagnostics are counted rather than
logged on every occurrence; read them with `sinal.diagnostics()`. See Sinal's
[migration guide](https://github.com/gleam-dream/sinal/blob/main/docs/MIGRATION.md).

### A verb runs only in a transaction

`store.handle` and `store.store_of` are removed. A verb run on the handle took
its lock, ran the gated tool and recorded the release in three separate
commits, so racing processes could each release the same occurrence. Only
`store.transaction` makes a `Tx`, and it takes the `Store`, never a `Tx`.

```gleam
// Before (0.1)
decisions.read(desk, store.handle(s), occurrence: id)
store.queue(store.handle(s), "finance")
store.get(store.handle(s), "accounts", "ana")

// After (0.2)
store.transaction(s, decisions.read(desk, _, occurrence: id))
store.queue(s, "finance")
store.transaction(s, fn(tx) { Ok(store.get(tx, "accounts", "ana")) })
```

- The reads `queue`, `queue_page`, `queue_for`, `queue_page_for`,
  `review_queue`, `review_queue_of`, `occurrences_of`, `settled_since`,
  `entries`, `heads`, `wakes` and `notices` take the `Store` and see committed
  rows.
- Application rows (`get`, `put`, `add`, `remove`, `rows`, `count`) and
  `inspection` stay on `Tx`.
- `decisions_otp/stress.Target` keeps its fields; `stress.transaction(target,
body)` runs a body in one of the target's transactions and returns its
  value.

### Occurrence ids are UUIDs

A new occurrence id (`recommend`, `expect` with a fresh id, the port's
`new_id`) is a UUID version 7 made on the node, as in `decisions_postgres`. In
0.1 it was `occ-` and a counter of the store's owner, which started again at 1
when a supervised owner restarted empty, so an external effect keyed by an
occurrence's id could meet an earlier occurrence's key. Code that parsed the
`occ-` form, or expected ids in counter order, reads them as opaque text;
ids made later still sort later.

### A lock timeout is a `LockTimeout`

`store.Config.lock_timeout` is a `decisions/store.LockTimeout`, at least one
millisecond, instead of a `Duration`; a zero or negative duration, which 0.1
clamped to "refuse at once", cannot be built. `store.defaults()` waits 4
seconds (`decisions/store.default_lock_timeout`) instead of 5.

```gleam
// Before (0.1)
store.Config(..store.defaults(), lock_timeout: duration.milliseconds(50))

// After (0.2)
let assert Ok(lock_timeout) = port_types.lock_timeout(milliseconds: 50)
store.Config(..store.defaults(), lock_timeout:)
```

### An isolated model has a heap limit

`isolated.model` takes `heap:`, an `isolated.HeapLimit` of whole megabytes and
at least one. A model whose heap passes it is killed at once and its call is
`model.Raised`. In 0.1 a model could allocate without bound within its
deadline.

```gleam
// Before (0.1)
isolated.model(classifier, within: duration.seconds(5))

// After (0.2)
let assert Ok(heap) = isolated.heap_limit(megabytes: 256)
isolated.model(classifier, within: duration.seconds(5), heap:)
```

### A wake-up whose record cannot be acted on sets its occurrence aside

`backlog.Backlog` has `set_aside_occurrence(tx, occurrence, reason)`. The
runtime calls it, beside `set_aside`, when a wake-up's record cannot be acted
on: the occurrence leaves every queue and `waiting`, and its other wake-ups are
set aside. An implementation of `Backlog` other than the in-memory store's adds
it.

### The core range accepts 0.2

`decisions_otp` accepts `decisions` below 0.3.0, so it runs with core 0.2.0. The stress suite (`decisions_otp/stress`) attaches its own handler
from the process that runs the scenario, which waits for it, so it is
unaffected.

## decisions_postgres 0.3.0

### A handler belongs to the process that attached it

As for `decisions_otp`: the package depends on `sinal >= 0.2.0 and < 0.3.0`,
and a handler on `decisions_postgres/telemetry` events must be attached from a
long-lived supervised process.

### Grind 0.3 and its schema version 15

The package depends on `grind >= 0.3.0 and < 0.4.0`, because Grind 0.3 is the
release on Sinal 0.2. `decisions_postgres.new` takes Grind 0.3's `Grind`.

```toml
# Before
grind = ">= 0.2.0 and < 0.3.0"

# After
grind = ">= 0.3.0 and < 0.4.0"
```

Apply Grind's schema version 15 before starting a 0.3 node that runs the wake-up
and settlement workers: a Grind 0.3 runtime with consumers refuses a schema
below 15. Version 15 builds an index with `CREATE INDEX CONCURRENTLY`, so run
`grind.migrate` (or Grind's two mirrored files) outside a transaction and
through a session-mode connection. Grind's
[migration guide](https://github.com/gleam-dream/grind/blob/main/docs/MIGRATION.md)
gives the rolling-upgrade order. This package's own schema changes too; see
the next section.

The workers keep `ReplayAfterLeaseExpiry(10)`, so Grind 0.3 still replays a
delivery whose handler crashed through lease-expiry recovery, and the
package's settlement of an abandoned delivery is unchanged. Two Grind 0.3
changes are visible: a delivery that loses its lease is stopped at Grind's next
lease renewal instead of running to its timeout, and Grind claims into every
free slot with one statement.

### The package's migration 2 keeps a head's bundle

Apply the package's migration 2 (`priv/migrations/20261127000000-decisions_postgres_v2.sql`)
before a 0.3 node writes. It adds `bundle_key` and `bundle_size` to
`decisions_occurrences`, an index on them, and the `decisions_append` function
0.3 calls with a record's bundle. A database at migration 1 refuses every append
from 0.3, because migration 1 defines only the 15-argument `decisions_append`. Run `migrate(db)`, or
apply the file with the application's tool, as for migration 1. The index is
built with a plain `CREATE INDEX`, which blocks writes to `decisions_occurrences`
while it builds.

### A verb runs only in a transaction the package opened

The port's transaction value is `decisions_postgres.Tx`, which only the
transaction helpers and the workers make. A verb run on the pool took its
lock, ran the gated tool and recorded the release in separate commits, so
racing processes each released the same occurrence. The helpers take a
`Pool`, made from the pool's name, so a helper handed a transaction's
connection can no longer commit that transaction early.

```gleam
// Before (0.2)
let db = grind.connection(jobs)
decisions_postgres.transaction(db, decisions.recommend(desk, _, proposal))
decisions.read(desk, db, occurrence: id)
pog.transaction(db, fn(tx) {
  use waiting <- result.try(decisions.recommend(desk, tx, proposal))
  save_request(tx, waiting.id)
})

// After (0.3)
let db = decisions_postgres.pool(pool_config.pool_name)
decisions_postgres.transaction(db, decisions.recommend(desk, _, proposal))
decisions_postgres.transaction(db, decisions.read(desk, _, occurrence: id))
decisions_postgres.transaction_with(db, fn(tx) {
  use waiting <- result.try(
    decisions.recommend(desk, tx, proposal) |> decisions_postgres.desk,
  )
  save_request(decisions_postgres.connection(tx), waiting.id)
  |> result.map_error(decisions_postgres.Own)
})
```

- `transaction`, `transaction_with`, `refusing`, `decide`, `migrate`,
  `sweep`, `deliver_due`, `deliver_notices`, `set_aside` and every
  `decisions_postgres/queue` read take the `Pool`.
- `port(store)` is `Port(Tx)` and `inspection()` is `Inspection(Tx)`. A gated
  tool's executor, a `Waker` and a `Follower` receive a `Tx`; run their own
  statements, and `grind.submit_in`, on `connection(tx)`.
- A verb inside the application's own `pog.transaction` no longer compiles;
  move the body into `transaction_with`.

### A lock timeout is a `LockTimeout`, and more failures are contention

`with_lock_timeout` takes an `Option(decisions/store.LockTimeout)`, at least
one millisecond. In 0.2 a duration under one millisecond was sent as `0ms`,
which PostgreSQL reads as "wait for ever", and a negative one made every
`load` fail.

```gleam
// Before (0.2)
decisions_postgres.with_lock_timeout(store, Some(duration.milliseconds(250)))

// After (0.3)
let assert Ok(timeout) = store.lock_timeout(milliseconds: 250)
decisions_postgres.with_lock_timeout(store, Some(timeout))
```

- A statement the server cancelled (`57014`), a statement in a transaction an
  earlier statement aborted (`25P02`) and a pool with no connection to give are
  `Contended`, not `Unavailable`: nothing was written. A caller that retried
  only `Contended` now retries these too.
- The port's `now` returns the clock query's error instead of the node's clock.
- A settlement delivery that finds its notice held by another delivery snoozes
  instead of waiting for it, and the sweep skips such a notice.

### The core range accepts 0.2

`decisions_postgres` accepts `decisions` below 0.3.0, so it runs with core
0.2.0.
