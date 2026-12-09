# Migrating to decisions 0.6

decisions 0.6.0 is a breaking release, and the integrations that ship with
it are too. An expectation now states how it ended: it is recommended, or it
lapses, is superseded, withdrawn by the application, or given up with the
failure (ADR-0092). It carries two deadlines, one that ends the expectation
and one that bounds the decision (ADR-0093). A try is an attempt the record
numbers, settled by one rule table (ADR-0094), and the verbs
it replaces are removed (ADR-0095). Every record begins with its
expectation, and a key has one door, `recommend_once`, which takes a `Key`
(ADR-0098). The integrations expose the core's types, so each accepts only
core 0.6.

### Upgrading: a fresh start, no upgrade path

0.6.0 reads no record an earlier release wrote, and ships no code that
converts one (ADR-0097). To move a deployment:

1. Drain the 0.5 queues, and let the open expectations and occurrences
   settle or expire. An expectation made with 0.5's `expect` has no
   deadline and never lapses: recommend it, or give it a deadline with
   `expect_until`; one already passed ends it at once. One left open stays
   `pending` in the old schema, and the 0.6 store does not know its key.
2. Stop every 0.5 node.
3. Keep the old PostgreSQL schema, or a dump of it, for the history.
4. Run `decisions_postgres.migrate` on a fresh schema, with a
   `search_path` that names it and not the old one, as every 0.6 connection
   must: the tables are named without a schema. A migration whose path
   leads with the old schema fails on its tables and changes nothing: 0.6 keeps its
   versions in `decisions_postgres_migrations`, a table 0.5 never had.
5. Start the 0.6 nodes.
6. Admit again on 0.6 each key left open on 0.5 whose recommendation is
   still wanted, as any trigger is admitted: `expect` the key and, in the
   same transaction, admit the job that will try it. `expect` alone starts
   no work, and the key would lapse unrecommended.

decisions_otp's store is in memory: a node restarted on 0.6 starts empty.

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
lapses at it; always present) and `decide_by` (a bound of the occurrence's
effective deadline, or `None`), and so are `occurrence.Pending`'s, beside
the `trigger` of the record's first entry. `pending.valid_until` is
`pending.recommend_by`, a `Timestamp`, and so is `attempt_due(attempt)`.
Each is stored in its own member, read strictly: no null, no instant past
the year 9999, no `decide_by` earlier than `recommend_by`.

### The head says how a record ended

`store.Status.Expired` carries how the record ended, `Expired(ending)`,
and `store.Head` gains `failures: Option(store.Failures)`: the failed
attempts and the last one's cause as one value, `None` when no attempt
failed (`store.failed_attempts` gives the count). `Failures` is opaque:
`store.failures(count:, last:)` makes one and refuses a count below one,
and `store.failure_count` and `store.last_failure` read it, so no store
can be handed a head that counts no failure beside a cause.
`decisions_postgres/queue.Expectation` holds the same `failures` in place
of `attempts` and `last_failure`. The ending is
`BeforeRecommendation(cause)` when the expectation ended and
`AfterRecommendation(cause)` when the occurrence expired after it began;
no other status has one. A store keeps it beside the status's name:
`store.ending_of(status)` gives it, and `store.status_of(name, ended:)`
reads both back, refusing an expired name without an ending or an ending
beside another name. `store.status_names` replaces `store.statuses`, and
`parse_status` is gone. `decisions_postgres/queue.Count.status` is the
status's name. `occurrence.head_status` is private: `occurrence.head(o)`
gives the whole head, its `status` included, and `occurrence.status_name`
the name. `decisions_postgres.status_decoder` is gone: it read a status
from fixed column positions, which only the package's own queries know.
Read a head with `decisions_postgres.head` or the `queue` functions.
A stage admits only some causes (`ending.admits`): `Withdrawn` and
`GaveUp` end only an expectation, `Recalled` only an occurrence;
`ending.decoder` refuses any other pair. A constructor of a head
adds the field. An adapter of your own stores and returns them: the
conformance check "the head comes back as written" now writes an ended head
with a give-up's failure and expects it back whole.

### Coverage counts the new endings

`learning.Coverage` gains `recommended_in_time`, `withdrawn_before` and
`gave_up_before`, and a record whose expectation lapsed, was withdrawn or
given up counts as such also when a late recommendation came after it;
before, it counted only as expected. An expected record recommended before
its expectation ended counts as `recommended_in_time`, so the other
columns partition `expected`: each expected record counts in exactly one.
A constructor or a pattern that names every field adds the three.

### `expect` takes an expectation with its deadline

`expect` takes one `Expectation`, built by `decisions.expectation`, which
always carries `recommend_by`: `Within(duration)`, counted on the store clock
after the key's lock, or `At(instant)`, and its `tries` (see "An expectation
holds its tries"). It answers where the key stands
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
    tries:,
  ),
))
// One instant that ends the expectation and bounds the decision, as
// `expect_until` did:
use _standing <- result.try(decisions.expect(
  desk, tx, key:,
  expectation: decisions.expectation(
    trigger:, about: subject, recommend_by: decisions.At(closes), tries:,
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
// Ok(Open(next)) to try again later, or Ended(GaveUp(failure)) after the
// last try; GaveUp(failure) to stop early; Recommend(proposal) for an answer.
```

`record_failure_with(.., evidence:)` is the failure's own `evidence`:
`decisions.Failed(model.Failure(..failure, evidence: [exchange, ..failure.evidence]))`.

### `occurrence.Attempt` is `occurrence.FailedAttempt`

A failed attempt on the record is `occurrence.FailedAttempt` (fields
unchanged), so it is not mistaken for `decisions.Attempt`, the right to
settle one try. `Pending.attempts`, `Occurrence.attempts` and
`NotRecommended(attempts)` hold `FailedAttempt`s.

### An expectation holds its tries

An application that counted the failed attempts on the record to decide
when to give up gives the count to the expectation instead.
`decisions.expectation` takes `tries:`, made by `decisions.tries(count)`,
which refuses a count below one with `decisions/tries.TooFewTries(count)`. A try that fails
with tries left answers `Open` with the next; the last try's `Failed`
writes the failed attempt and the ending, and answers
`Ended(GaveUp(failure))`, as `GaveUp` does. `GaveUp(failure)` stays, to stop
early. A key expected again keeps the tries it was first given, as it keeps
its earliest deadline. The stored `expected` entry and `occurrence.Pending`
hold `tries` as a `Tries`; `decisions/tries.count` gives the number.
`decisions/testing.check` adds I9: a record not begun keeps to its tries.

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

// After: once, from configuration
use tries <- result.try(decisions.tries(budget))
// In the transaction that receives the trigger
decisions.expectation(trigger:, about: subject, recommend_by:, tries:)
// And for every try
decisions.settle(desk, tx, attempt:, with: decisions.Failed(failure))
// Ok(Open(next)) while tries are left; Ok(Ended(GaveUp(failure))) after
// the last.
```

`attempt_number(attempt)` is the try's number, and `attempt_due(attempt)`
when the expectation lapses, to plan a backoff within it.

### A key is a `decisions.Key`

A record's key is its id, and every verb that names a record takes a
`decisions.Key`: `recommend_once`, `expect`, `attempt`,
`withdraw_expectation`, `read_record`, `read`, `open`, `decide`, `report`,
`assess` and the rest. `decisions.key(text)` makes one, and refuses the empty
text (`EmptyKey`), text over 255 bytes (`KeyTooLong(bytes:)`) and text
that holds U+0000 (`KeyHoldsNul`): no store keeps such a key.
`decisions.new_key(desk, tx)` takes a fresh one from the store, as a
`Result(Key, Refusal)` that is `Unreadable` when the store gives text
that is not a key, and
`decisions.key_to_string` gives the text back. What gives a record's id
gives a `Key` too: `Occurrence.id`, `occurrence_of(released)`, a
hand-over's and a return's keys, a PostgreSQL follower's id, the in-memory
and OTP stores' reads (`entries`, `head`, `heads`, the queues, the review
queues, the pages of `occurrences_of` and `settled_since`, `tamper`),
PostgreSQL's `head`, `set_aside` and `decisions_postgres/queue` rows, and
both runtimes' live hints and topics, a card's `View.occurrence`, a
parent's id (`ParentOccurrence`, `ParentBundle`, `ReservedParent`'s
bundle), `testing.Violation.occurrence` (now `Option(Key)`, `None` for a
violation of the point as a whole, beside a new `point` field), the
handler `waker` returns (and `decisions_postgres.Waker`), and
`subject_lock`. `decisions_postgres.max_name_bytes` is
`decisions/key.max_bytes`.

A port adapter takes a `Key` in `load`, `append`, `schedule`, `settled`
and the inspection's `head`: call `key.to_string` at the boundary. The
rows it hands back keep the id as text (`waiting`, `new_id`, the
inspection's `occurrences`, `Wake`, `Notice`); the core reads each once
with `decisions/key.from_store`, and one that is not a key is a corrupt
record. `decisions/key.stored` is gone. `decisions.ToRelease.key`, the
release's idempotency key, is `release_key`, as on `Released`.
`decisions.Supersession` gains `corrupt: List(String)`: the ids `waiting`
returned that are not keys, as the store holds them; `happened` reports
them and supersedes the others.

```gleam
// Before
decisions.expect(desk, tx, key: message.id, expectation:)

// After
case decisions.key(message.id) {
  Ok(key) -> decisions.expect(desk, tx, key:, expectation:)
  Error(_) -> drop_the_message()
}
```

`decisions.key(released)`, the idempotency key of a release, is
`decisions.release_key(released)`.

### One door per key: `recommend_once` writes the expectation

`recommend` is removed, and `recommend_once` takes the key's expectation
beside the proposal. On a key that holds nothing it writes the expectation
and the recommendation in one append; on a key already expected it is that
expectation's redelivery and settles the key's open try. It answers where
the key stands (`Once`) instead of the occurrence: `OnceRecommended(first)`
on a recommended key, whatever the proposal, `OnceEnded(cause)` on a key
that ended before anything was recommended, and `ExpectedOtherwise` for an
expectation about another subject, or, while the key is open, for another
trigger. `decisions.once_occurrence` turns a `Once` into the occurrence or
`EndedBefore(cause)`, the refusal `read` gives an ended key. `KeyExpected`
is removed.

A recommendation written in the same append as its expectation is never
late: `recommend_once` on a new key records the occurrence even when the
expectation's `recommend_by` has passed. A passed `decided_by` or
`valid_until` still expires the occurrence at once.

```gleam
// Before
decisions.recommend(desk, tx, proposal)
decisions.recommend_once(desk, tx, key:, proposal:)

// After
use key <- result.try(decisions.new_key(desk, tx))
decisions.recommend_once(
  desk, tx,
  key:,
  expectation: decisions.expectation(
    trigger:, about: subject, recommend_by: decisions.Within(duration.hours(1)),
    tries:,
  ),
  proposal:,
)
```

### A proposal names no trigger or subject

`decisions.proposal(context:, recommending:)` takes the context and the
recommendation only: the occurrence's trigger and subject are its
expectation's. `settle` with `Recommend(proposal)` therefore refuses
nothing for the proposal's subject; `ExpectedOtherwise` comes only from
`expect` and `recommend_once`. The stored `recommended` entry no longer
repeats the trigger and the subject.

```gleam
// Before
decisions.proposal(trigger:, about: subject, context:, recommending:)

// After
decisions.proposal(context:, recommending:)
```

### Every record is expected

Every record begins with its expectation, so `occurrence.was_expected` is
removed, and `learning.Coverage.expected`, which counted every record,
is `records`.

### A hand-over's key is not expected

A delegate occurrence's key belongs to its hand-over: `expect`, `attempt`,
`settle` and `withdraw_expectation` refuse it with `ReservedParent(bundle)`.
`take` writes the delegate's expectation, due at once, with its
recommendation, and a hand-over whose key already holds anything else, an
application's expectation included, is refused `KeyTaken(point)`.

### An expectation can be withdrawn

`decisions.withdraw_expectation(desk, tx, key:, reason:)` ends an open
expectation `Withdrawn(reason)`, with one settlement notice. It needs no
try and keeps no failure: after a try that failed, settle it
`GaveUp(failure)` instead, so the record says why. A
recommendation that comes after is kept, starts expired and runs nothing.

### `learning.TwoContents` is `CorruptRecord` or `ArchiveDisagrees`

The export names whose read disagrees. `CorruptRecord(name, argument,
first, second)` is a record whose own reads give one read two contents, a
record the library would not have written. `ArchiveDisagrees(name,
argument, kept, archive)` is an archive whose `reads` give a read the
export holds another content, or one the archive cannot resolve.
`vocabulary.TwoContents` stays.

```gleam
// Before
Error(learning.TwoContents(name:, argument:, first:, second:)) -> skip()

// After
Error(learning.CorruptRecord(name:, argument:, first:, second:)) -> skip()
Error(learning.ArchiveDisagrees(name:, argument:, kept:, archive:)) ->
  fix_the_archive()
```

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
- The shared stress suite has thirty scenarios: S21a to S21d race
  `attempt`, `settle` and `withdraw_expectation`, and S21e races one job
  through `isolated.recommend`. An adapter that runs the suite by index adds
  five.

- `isolated.Request`'s `key` is a `decisions.Key`, and it has no `trigger` or
  `about`: the key's expectation names them, and nothing read them.
- `runtime.point` sets a job aside whose occurrence id is not a key.

```gleam
// Before
Ok(isolated.Superseded(event)) -> done()
Ok(isolated.Lapsed(deadline)) -> done()

// After
Ok(isolated.Ended(_cause)) -> done()
```

## decisions_postgres

- The schema is one baseline migration, version 1, which creates the 0.6
  tables and functions whole. It upgrades no earlier schema: migrate a
  fresh one (see [Upgrading](#upgrading-a-fresh-start-no-upgrade-path)).
- The head keeps its ending, failed attempts and last failure, and the
  trigger of the record's first entry, as JSON text, as entries are kept.
  A pending head always has a due time, its `recommend_by`.
- `queue.expectations(db, point:, limit:, after:)` lists a point's records
  not begun from the head alone, the soonest `recommend_by` first, each
  with its key, subject, trigger, deadline, failed attempts and last
  failure.
- `scripts/test-postgres.sh s21` runs the S21 scenarios and the S22
  expectation races against PostgreSQL ten times each.

## decisions_fabric

- `Admission`'s `RecordFailure(failure)` is settled as a try: expect the
  run's key and settle its try with `decisions.Failed(failure)`. When the
  run is the key's only try, expect it with one try, and the failure ends
  the expectation. The admitting example in the README does this.
- It requires `fabric >= 0.8.1 and < 0.9.0`: a read's argument is Fabric's
  `tool.read_key`, and a reconciliation is read with `tool.reconciled`. What
  counts as a read and how it is named do not change, so records written
  before name their reads the same way.
