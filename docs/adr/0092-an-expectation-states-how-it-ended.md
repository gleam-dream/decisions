# An expectation states how it ended

<a id="adr-0092"></a>

`Withdrawn(reason)` is renamed `Abandoned(reason)`, and comes from `settle` with the outcome `Abandon(reason)` in place of `withdraw_expectation` ([ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101)).

Its rules for records 0.5.0 wrote are superseded by [ADR-0097](0097-0-6-is-a-fresh-baseline-with-no-upgrade-path.md#adr-0097): 0.6 reads only what it writes.

Recorded on 2026-12-06. Builds on [ADR-0050](0050-a-trigger-is-admitted-before-the-model-runs.md#adr-0050) and [ADR-0054](0054-an-occurrence-may-carry-its-own-deadline.md#adr-0054); its stored deadlines are [ADR-0093](0093-an-expectation-has-two-deadlines.md#adr-0093).

## Decision

- **An expectation is a promise that a recommendation for a key will exist by an instant.** It ends exactly one of five ways: **Recommended**; **Lapsed** (`DeadlinePassed`: its `recommend_by` passed by the store clock, which time alone guarantees); **Superseded** (a newer event the point declares); **Withdrawn(reason)** (the application ended it); **GaveUp(failure)** (the application's try failed and it will not try again). A failed attempt is history and ends nothing. Nothing ends an expectation implicitly.
- **The cause of an ending is `decisions/ending.ExpiryCause`**: `DeadlinePassed`, `Superseded(event)`, `Recalled`, `Withdrawn(reason)` and `GaveUp(failure: model.Failure)`, with its codec (`ending.cause_to_json`, `ending.cause_decoder`). It moved out of `decisions/vocabulary`, and its codec out of `decisions/wire`, because a give-up carries `model.Failure`, and `decisions/model` imports `vocabulary` and `wire`: the cause could not name the failure where it was.
- **A give-up keeps its failure on its ending**: the `expired` entry holds the whole failure, its cause, evidence and reads, as a failed attempt holds it, whether or not a failed attempt was also written for the try, and reads it back equal. A withdrawal keeps its reason the same way. `ending.cause_to_json` and `ending.cause_decoder` are the codec.
- **A recommendation after a lapse, a withdrawal or a give-up is kept** as the record's first and only `recommended` entry, and the occurrence it begins is `Expired` with that cause: no policy runs, nothing is shown, decided, released, woken or superseded, and no second settlement notice is admitted. After a supersession or a recall nothing is recommended, and a record that holds such a recommendation does not fold. `occurrence.ended_before(occurrence)` names the ending a late recommendation followed.
- **One refusal names every ending before a recommendation**: `EndedBefore(cause: ExpiryCause)`, `Final`, replaces `SupersededBefore(event)` and `DeadlinePassedBefore(deadline)`. `read` and every verb that needs an occurrence refuse a key that ended before it began this way. The lapse instant is on the record (`occurrence.Pending.recommend_by`), not on the refusal.
- **Coverage counts a record by the ending before its recommendation**: `learning.Coverage` gains `recommended_in_time`, `withdrawn_before` and `gave_up_before`, so its columns partition the expected records, and a record whose expectation lapsed, was withdrawn or given up counts as such also when a late recommendation came after it.
- **The head keeps the ending, the failed attempts and the last failure's cause** (`store.Head.ended`, `attempts`, `last_failure`), so a store's reads tell the endings apart without decoding an entry. `ended` is `ending.Ending`: `BeforeRecommendation(cause)` when the expectation ended, `AfterRecommendation(cause)` when the occurrence expired after it began; it is set exactly when the head's status is `expired`. One exception covers all three: a PostgreSQL head written before its migration 5 holds no ending, no attempts and no last failure until a node of this release writes its record again or `backfill_heads` fills it. No node of the previous release writes after the migration, which fences it out ([ADR-0096](0096-postgres-fences-the-previous-release-at-migration-5.md#adr-0096)). Its status is right whatever they say.
- **One cause type serves both stages, and a rule says which pairs exist.** Before a recommendation an expectation lapses, is superseded, withdrawn or given up; after it an occurrence's validity passes, it is superseded or its bundle recalls it. `ending.admits(ending)` states the rule; `ending.decoder` refuses any other pair, and the fold refuses a record not begun that says it was recalled. A head's status and its ending agree because the fold derives both from one value (`occurrence.head`, `occurrence.pending_head`); an adapter stores them as given, with the PostgreSQL exception above.

## Why

- Every consumer hand-wrote the same loop around an expectation and each invented its own "final but not ended" state: a request that gave up still read as pending, and one an operator dropped had no way to say so. An expectation that names its endings, and only those, leaves nothing to invent.
- A give-up written by a try that was not the latest (a stale try) wrote no failed attempt, so a record that ended that way did not say why. The failure belongs to the ending.
- `WithdrawnBefore("gave up")`, the prototype's answer for a give-up, made a give-up read as a withdrawal. One refusal that carries the cause cannot misname it, and it is one refusal for an application to handle instead of four.
- Counting a late recommendation only as "expected" hid a withdrawal or a give-up from coverage as soon as a slow model answered.
- The type says why an expectation ended, with no field that only one cause fills; and the cause of an ending has one home.

## Verification

`scripts/test.sh` runs the core's tests and every adapter's conformance suite; `scripts/test-postgres.sh` runs the PostgreSQL tests and the S21 and S22 scenarios.

- **Each ending is stored with what it carries**, a withdrawal its reason and a give-up its whole failure, also with no failed attempt of its own: `test/endings_test.gleam` and `test/expectation_standing_test.gleam`.
- **One refusal names every ending before a recommendation**, with its cause: `test/endings_test.gleam` and `test/expectation_late_test.gleam`; for a supersession, `test/deadline_per_occurrence_test.gleam` and `test/owner_round_test.gleam`.
- **A recommendation after a lapse, a withdrawal or a give-up is kept and begins expired with that cause, and admits no second settlement notice**: the fold in `test/endings_test.gleam`; the verbs in `test/expectation_late_test.gleam`, `test/expectation_standing_test.gleam` and `test/deadline_per_occurrence_test.gleam`; under concurrency, the S21 scenarios.
- **Nothing follows a supersession or a recall**: the fold in `test/endings_test.gleam`; a try settled after a supersession, which answers `Ok(Ended(Superseded(..)))` and writes nothing, in `test/expectation_rule_table_test.gleam` and `test/expectation_standing_test.gleam`.
- **A stage admits only its causes**, in the decoder and in the fold: `test/endings_test.gleam`.
- **Coverage counts a record by the ending before its recommendation, and its columns partition `expected`**: `test/endings_test.gleam` and `test/expectation_late_test.gleam`.
- **The head keeps the ending, the failed attempts and the last failure**: `test/stored_expectation_test.gleam` for records 0.5.0 wrote; the conformance suite (`decisions/conformance`, its check that the head comes back as written, which every adapter runs, and `test/conformance_test.gleam`, which shows the check catches an adapter that drops the ending). Against PostgreSQL, that a head keeps whatever a failure holds, and the exception for heads written before migration 5: `integrations/decisions_postgres/test/decisions_postgres/migrations_test.gleam`; their backfill: `upgrade_test.gleam` beside it.

## Alternatives

- **Move `model.Cause` and `model.Failure` into `vocabulary`.** Rejected: it breaks every construction of a failure, about 180 places, to serve one variant.
- **A payload-free `GaveUp`, with the failure only on the stored entry.** Rejected: `Ended(GaveUp)` would not say why, and reading why would need the entries.
- **`GaveUp(reason: String)`.** Rejected: it loses the typed cause, the evidence and the reads.
- **Keep `SupersededBefore` and `DeadlinePassedBefore` and add two more refusals.** Rejected: four refusals with one meaning and one disposition.
- **Two cause types, one per stage, with `Ending` carrying each and an occurrence's `Expired` carrying the `Ending`.** It would make the invalid pairs unrepresentable. Rejected for now: Gleam gives each constructor one name per module, so the two types need two modules or two names for the two causes they share (`DeadlinePassed`, `Superseded`); a late recommendation starts the occurrence expired with the expectation's cause, so `Expired` would carry the `Ending` and every match on it change; and the change touches about 310 matches on a cause and 90 on `Expired` across the core and the integrations, for three pairs the fold never writes. The rule, its decoder check and the single derivation point hold them out instead.

## Consequences

- `vocabulary.ExpiryCause` and its variants are `ending.ExpiryCause`; `wire.expiry_cause` and `wire.expiry_cause_decoder` are `ending.cause_to_json` and `ending.cause_decoder`. About forty places in the integrations and tests changed their import.
- `SupersededBefore(event)` is `EndedBefore(ending.Superseded(event))`; `DeadlinePassedBefore(deadline)` is `EndedBefore(ending.DeadlinePassed)`. `decisions_otp/isolated.Attempted`'s `Superseded(event)` and `Lapsed(deadline)` are one `Ended(cause)`.
- A 0.5.0 node cannot decode `withdrawn` or `gave_up`: it reads such a record as unreadable. Every node runs 0.6.0 before the first 0.6.0 write, and there is no rollback.
- A store's head gains three fields; an adapter stores and returns them (`decisions/conformance` checks it).
