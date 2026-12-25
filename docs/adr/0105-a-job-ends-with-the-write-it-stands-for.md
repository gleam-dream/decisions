# A job ends with the write it stands for

<a id="adr-0105"></a>

Recorded on 2026-12-23. Replaces how the PostgreSQL workers and their settlements set a row aside ([ADR-0056](0056-an-abandoned-delivery-is-replayed-a-bounded-number-of-times-then-set-aside.md#adr-0056), [ADR-0045](0045-a-pending-row-always-has-a-job.md#adr-0045), [ADR-0070](0070-a-wake-up-whose-record-cannot-be-acted-on-sets-its-occurrence-aside.md#adr-0070)) and how the trigger worker abandons a key ([ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101)). When they do so is unchanged.

## Decision

- The wake-up, settlement and trigger workers of `decisions_postgres` declare an ending (Grind's `worker.with_ending`). Grind runs it in the transaction that ends a job without success. It sets the wake-up or the notice aside, or abandons the trigger's key; both commit or neither does. It is the only place that writes for a failed job: its handler and its settlement only answer.
- The trigger worker's settlement asks `decisions.attempt` whether the key is open, the rule every delivery uses. A key whose `recommend_by` passed is not open. `attempt` records the lapse when the wake-up has not come yet, in the transaction that ends the job succeeded, so the job's result does not depend on which comes first. When `recommend_by` passes after the settlement failed the job and before its ending commits, the ending records the lapse instead of the abandon, and the job ends failed: the settlement's answer is stored first and is not asked again.
- Grind stores the answer before it runs the ending. A write the store refuses is tried again alone, without the handler and without asking the settlement again.
- `with_snooze_limit` and the counted attempts are Grind's own limits. The workers no longer guess that an attempt is the last.
- A wake-up is set aside with its occurrence when the job was discarded although its point has a waker and its id is a key: only a record that cannot be acted on leads there. When the wake-up is no longer pending, another delivery has acted on the record since, and it is left alone.
- `telemetry.set_aside` is emitted by a second job of the same worker, admitted in the ending's transaction. It names the row and reads the rest from it, and keeps the correlation of the job that ended.
- A job cancelled writes nothing, whether it waits (then Grind runs no ending) or runs: the row stays pending for `sweep`, as in [ADR-0056](0056-an-abandoned-delivery-is-replayed-a-bounded-number-of-times-then-set-aside.md#adr-0056), and a trigger's key stays open. A wake-up or a notice whose delivery was abandoned while a cancellation was pending stays pending too. A trigger's key is abandoned then, because no `sweep` would work it again.
- A trigger whose record no longer decodes sets the record aside, with its wake-ups, since the abandon reads the same record. A job of the trigger's own worker reports it. A record of another point under the key (`KeyTaken`) is sound and is left as it is. A refusal nobody expected there is an error, so the job does not end as if its key had.
- Some jobs end without their ending; Grind lists the ways at `worker.with_ending`. Here they are: a cancellation before the job runs, an operator's act through `grind/admin`, an input that does not decode, and a node of an earlier release that ends or settles the job. That node writes the row itself, in a transaction of its own, and ends the job also when the write is refused. `sweep` gives a row left pending a new job, whichever way its job ended. A trigger's key left open lapses at its `recommend_by`.
- The workers keep their version and their codec versions, so nodes of both releases take the same jobs during a rolling deployment.
- `decisions_postgres.with_ending(worker, write)` is public, beside `with_settlement`: it hands `write` the transaction in which Grind ends the job as a `Tx`. An application's own worker had the gap this decision closes: without a `Tx` there, it could end its key only in a second transaction.
- `deliver_due` and `deliver_notices` have no job, so they set aside in a transaction of their own and report at once. Nothing tries again for them, so they answer a write the store refuses.

## What changes for consumers

- A job out of attempts or snoozes ends failed, not discarded.
- A write the store refuses no longer ends the job. Grind tries it again after one lease of the queue, then twice as long each time, up to the larger of one hour and one lease, and the handler does not run for it. The job is `Executing` until the write succeeds or an operator ends the job.
- `telemetry.set_aside` comes a little later, from a job of its own, and may repeat, or in rare cases be lost.
- A row set aside after repeated lease expiries is reported.
- `WakeJob` and `NoticeJob` each have a second variant, and a trigger's jobs have a type of their own, `TriggerJob`.

## Rationale and alternatives

- One door for every failed job. A settlement that wrote the row itself had to repeat the reason and the report, and forgot the report.
- The write and the job's ending were two transactions. When the database refused the first, the second still committed: the job was over, its row pending or its key open, and nobody was told.
- **Snoozing until the write succeeds** was rejected: a write refused for good retried every 2 seconds without end, and each worker still repeated Grind's two limits.
- **Emitting the event in the ending** was rejected: the ending runs before the commit and may run again, so an event could announce a write that rolled back.
- **A worker of its own for the event** was rejected: an application that did not register it would lose the event silently.
- **The reason in the report's input** was rejected: a reason can fill a payload by itself. Grind would then refuse the report every time, and the ending with it.
- **A typed discard, so that the wake-up worker's ending need not infer that the record was at fault,** was left out: it changes the error codec of a released worker, and jobs queued under the old one would wait.
- **A new worker version,** so that no old node ends a job without its ending, was rejected: a node takes only jobs of the versions it registers, so every application would have to register the old version beside the new one until its jobs were gone. The gap it closes is one that `sweep` and `recommend_by` already repair.
- **A settlement that compares the deadline itself and writes nothing** was rejected: it needs the store's clock, which a desk does not give out, and it would be a second rule for when a key has lapsed.
- The trigger worker carries its desk a third time, for the ending; the copy-size test bounds it.

## Verification

- `integrations/decisions_postgres/test/decisions_postgres/grind_ending_test.gleam` ends an application's jobs through Grind: a verb in the ending commits with the job's end, and an ending that returns an error keeps neither.
- `integrations/decisions_postgres/test/decisions_postgres/ending_test.gleam` refuses the write once at a discard, at the last attempt and at the snooze limit, and for a record with its wake-up; it also cancels a running job. It refuses a write three times and counts the follower's runs, and gives a reason as large as a payload. `lease_expiry_test.gleam` refuses the write of a settled job and checks that a settlement's set-aside is reported. `trigger_test.gleam` does the same for an abandon, and gives up a trigger whose record does not decode, by its ending and by its settlement, and one whose key another point holds.
