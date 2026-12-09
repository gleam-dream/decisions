# One `work` per delivery, and abandoning a key is an outcome

<a id="adr-0101"></a>

Recorded on 2026-12-09. Supersedes [ADR-0034](0034-the-superseding-window-is-closed-by-a-recipe-and-a-precondition.md#adr-0034). Changes the rule table of [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094) and the causes of [ADR-0092](0092-an-expectation-states-how-it-ended.md#adr-0092). Builds on [ADR-0098](0098-a-key-has-one-door.md#adr-0098) and [ADR-0100](0100-an-expectation-holds-its-tries.md#adr-0100).

## Decision

- **`decisions.work(desk, in:, key:, try:)` is the one delivery of an expected key**, in every runtime: `attempt` in one transaction of `in`, `try(attempt)` outside any transaction, `settle` with what it answered in another, and the key's `Standing` as the answer. A key not open answers its standing and `try` does not run; a key nothing expects is refused `NotExpected`. It takes no context and has no "not started" answer: `Open(next)` after a failed try is an answer, and a job queue delivers the key again on it. `work` is for a try that runs outside any transaction, such as a model call; a step whose output must be kept in the transaction that settles it, as Fabric's evidence is, writes `expect` or `attempt` and `settle` itself.
- **`Abandon(reason)` is an `Outcome`, and replaces `withdraw_expectation`.** On an open key, fresh or stale, `settle` with `Abandon(reason)` writes only the ending, `Abandoned(reason)`, with one notice, and answers `Ended(Abandoned(reason))`, the way a stale `GaveUp` ends the key. On a key that is not open it writes nothing, as every outcome. `ending.Withdrawn` is renamed `Abandoned` (stored as `"abandoned"`), and `learning.Coverage.withdrawn_before` is `abandoned_before`.
- **No precondition in the settling transaction.** `isolated.recommend_when`, its `Unmet`, `Skip` and `CouldNotCheck` are removed with `isolated.recommend`. The superseding window is closed by expecting the key when the trigger arrives and by `happened`'s subject lock ([ADR-0050](0050-a-trigger-is-admitted-before-the-model-runs.md#adr-0050)); a try that finds its work moot answers `Abandon(reason)`.
- **Two budgets.** A failed try that leaves the key `Open` is delivered again without counting against the job queue's attempts, on OTP and on Grind: the expectation's tries say when failures end the key, given up with the last failure. The queue's attempts count only what the expectation cannot see, a try that crashes and a refusal the queue backs off from, and when they run out the queue abandons the key.
- **`decisions.admit(desk, tx, key:, expectation:, enqueue:)` and `decisions.abandon(desk, tx, key:, reason:)`** are the two rules a runtime around `work` needs, written once: `admit` expects the key and calls `enqueue` only when the key is newly expected; `abandon` is `attempt` and then `settle` with `Abandon(reason)`, and leaves a key that is not open as it is. Both runtimes call them.
- **`isolated.try(source:, context:, sources:, model:)`** is the try of an isolated model: `Recommend` of the proposal around its recommendation, or `Failed`; a deadline or a raise is reported as `[decisions, model, failed]` there, under the point and key of the attempt it is handed (`decisions.attempt_point`, `decisions.attempt_key`), so a caller cannot label the report with another key.
- **`hanging_from(proposal, parent: HangsFrom)`** takes `FromRun(run)` or `FromOccurrence(id)`. A proposal cannot be made to hang from a bundle, so `recommend_once` needs no check for it; `take` still records `ParentBundle` itself, and the verbs still refuse a delegate's key with `ReservedParent`.
- **The OTP runtime**: `runtime.submit(backlog, tx, desk, key:, expectation:, payload:)` admits through `decisions.admit`; the backlog's job carries a `decisions.Key`. `Config.work` answers `runtime.Delivered`: `Done`, or `Again(failures:, reason:)` to deliver the job again after a backoff without counting it (`Backlog.postpone`). `runtime.handled` turns `work`'s answer into it: recommended or ended is `Done`, `Open` is `Again`, a refusal is `DeskRefused`. A trigger job set aside abandons its key with `decisions.abandon` (`"set aside: " <> reason`), in the transaction that sets it aside. `store.expectations(store, point:, limit:, after:)` pages the keys still expected, the soonest `recommend_by` first.
- **PostgreSQL**: `decisions_postgres/trigger` has `submit` (the same door, admitting a Grind job in the caller's transaction) and `worker(triggers, desk:, try:)`, a Grind worker running `work`. A failed try is snoozed without counting, one second after the first failure and doubled after each, at most 64; a try that raises is a counted attempt (`with_attempts`, 20 unless set). The last counted attempt, a refusal that sets the job aside, and a lease that keeps expiring each abandon the key with `decisions.abandon`, the last in Grind's settlement transaction. The worker's two closures carry the desk, so each job copies it with the worker definition: accepted, as `wake_worker` carries its wakers, because `work` and `abandon` need the desk, and bounded by a copy-size test.
- **Fabric**: `decisions_fabric.outcome(received, output:, by:, signals:, proposing:, keeping:, in:)` answers the try's `decisions.Outcome`: `Recommend` of the proposal `proposing` builds, or `Failed`. It is not a `work` try: it keeps the run's reads as evidence in the transaction `in`, and the caller settles the outcome in that same transaction, so nothing names evidence that was not kept. It is the other shape of a delivery, a documented step with `expect` and `settle`, and needs no API of its own. The expectation's tries decide when a failure ends the key, so it takes no attempt or budget. `Admission`, `Recommend`, `RecordFailure` and `recommendation` are removed.
- **`EndedBefore` stays** for `read` and the verbs that refuse a record not begun. Only the glue that turned a standing back into `EndedBefore` around `recommend_once` is dropped: the harnesses and examples match its `Once`.

## Why

- Each runtime had its own shape of one delivery: `isolated.recommend` with a request and its own result type in OTP, hand-written `attempt` and `settle` in PostgreSQL and Fabric. One function over any transaction gives every runtime the same three steps and the same answer.
- A failed try is a fact the expectation records and counts against its tries. Counting it a second time against the queue's attempts let whichever budget was smaller end the key, and a queue whose attempts ran out first abandoned a key the expectation would have given up, with the failure, a try later.
- A withdrawal was a second verb beside `settle` for a fourth way to end a try. As an outcome it is settled by the rule table under the lock, as the others are, and the queue that gives up on a job says so in the transaction that sets it aside, so no expectation is left to lapse silently.
- The precondition existed for keys not expected first. Since every trigger is expected when it arrives (ADR-0098), the subject lock closes the window, and the precondition's two results were a third outcome no runtime used.
- A bundle parent is the library's mark of a delegate; taking it out of the application's input type removes the check and its refusal from the application's path.

## Verification

- **`work` takes one try per delivery, runs no try on a key not open, refuses a key nothing expects; `Abandon` ends a key fresh or stale with one notice**: `test/work_test.gleam`, `rt_*_abandon_*` in `test/expectation_rule_table_test.gleam`, the property walk in `test/expectation_property_test.gleam`.
- **A bundle parent does not compile**: `fixtures/negative/`.
- **`abandon` ends an open key and leaves any other as it is; `admit` enqueues only for a key newly expected; the try is handed its key and point and runs between two transactions**: `test/abandon_and_admit_test.gleam`, `test/work_test.gleam`.
- **A failed try counts against the tries, not the job's attempts**: `a_failed_try_counts_against_the_tries_not_the_attempts_test` in `integrations/decisions_otp/test/submit_test.gleam`, and `a_failed_try_is_delivered_again_until_the_tries_give_up_test` in the PostgreSQL `trigger_test.gleam`.
- **Submits racing on one key admit one job**, on real processes and connections: `submits_racing_on_one_key_*` in both.
- **`submit` queues once, `handled`, a set-aside abandons its key, `expectations` pages**: `integrations/decisions_otp/test/submit_test.gleam`; S21b races `Abandon` against the other outcomes.
- **The PostgreSQL trigger worker recommends, delivers a failed try again, abandons after the last counted attempt, after a refusal that sets it aside and after its lease keeps expiring, and its definition copies the desk twice and little else**: `integrations/decisions_postgres/test/decisions_postgres/trigger_test.gleam`.

## Alternatives

- **Keep `withdraw_expectation` beside `settle`.** Rejected: a fourth way to end a try outside the table, with its own lock and its own stale case. A runtime still needs to abandon a key it holds no try of, so `abandon` came back as a helper over `attempt` and `settle(Abandon)`: it goes through the table, and adds no stale case of its own.
- **Count a failed try against the job's attempts too.** Rejected: two budgets for one fact, and the smaller one decides how the key ends.
- **A `work` variant that settles in the caller's transaction, for Fabric.** Rejected: one caller, whose step is three calls the docs show.
- **`work` answers a fourth state for a try that did not start.** Rejected: a try either ran and settled, or the key was not open; both are standings.
- **Keep the precondition in `work`.** Rejected: the window it closed is closed by the expectation; a moot try abandons.
- **A stale `Abandon` writes nothing, as a stale `Failed`.** Rejected: an abandon is a decision about the key, not about one try's number; the queue that gives up must end it.

## What changes for consumers

- `decisions` 0.6: `Outcome.Abandon(reason)`; `work`; `admit`; `abandon`; `attempt_key`; `attempt_point`; `ending.Abandoned`; `learning.Coverage.abandoned_before`; `HangsFrom`; `withdraw_expectation` removed.
- `decisions_otp`: `isolated.try` replaces `recommend`, `recommend_when` and `Request`; `runtime.submit`, `runtime.handled`, `runtime.Delivered`; `Backlog.postpone`; `backlog.Submitted.key` and `submit` take a `decisions.Key`; `store.expectations`.
- `decisions_postgres`: the `trigger` module; a failed try is snoozed, not counted.
- `decisions_fabric`: `outcome` replaces `recommendation`.
