# An expectation states how it ended

<a id="adr-0092"></a>

Recorded on 2026-12-06. Builds on [ADR-0050](0050-a-trigger-is-admitted-before-the-model-runs.md#adr-0050) and [ADR-0054](0054-an-occurrence-may-carry-its-own-deadline.md#adr-0054); its stored deadlines are [ADR-0093](0093-an-expectation-has-two-deadlines.md#adr-0093).

## Decision

- **An expectation is a promise that a recommendation for a key will exist by an instant.** It ends exactly one of five ways: **Recommended**; **Lapsed** (`DeadlinePassed`: its `recommend_by` passed by the store clock, which time alone guarantees); **Superseded** (a newer event the point declares); **Withdrawn(reason)** (the application ended it); **GaveUp(failure)** (the application's try failed and it will not try again). A failed attempt is history and ends nothing. Nothing ends an expectation implicitly.
- **The cause of an ending is `decisions/ending.ExpiryCause`**: `DeadlinePassed`, `Superseded(event)`, `Recalled`, `Withdrawn(reason)` and `GaveUp(failure: model.Failure)`, with its codec (`ending.cause_to_json`, `ending.cause_decoder`). It moved out of `decisions/vocabulary`, and its codec out of `decisions/wire`, because a give-up carries `model.Failure`, and `decisions/model` imports `vocabulary` and `wire`: the cause could not name the failure where it was.
- **A give-up keeps its failure on its ending**: the `expired` entry holds the whole failure, its cause, evidence and reads, as a failed attempt holds it, whether or not a failed attempt was also written for the try, and reads it back equal. A withdrawal keeps its reason the same way. `ending.cause_to_json` and `ending.cause_decoder` are the codec.
- **A recommendation after a lapse, a withdrawal or a give-up is kept** as the record's first and only `recommended` entry, and the occurrence it begins is `Expired` with that cause: no policy runs, nothing is shown, decided, released, woken or superseded, and no second settlement notice is admitted. After a supersession or a recall nothing is recommended, and a record that holds such a recommendation does not fold. `occurrence.ended_before(occurrence)` names the ending a late recommendation followed.
- **One refusal names every ending before a recommendation**: `EndedBefore(cause: ExpiryCause)`, `Final`, replaces `SupersededBefore(event)` and `DeadlinePassedBefore(deadline)`. `read` and every verb that needs an occurrence refuse a key that ended before it began this way. The lapse instant is on the record (`occurrence.Pending.recommend_by`), not on the refusal.
- **Coverage counts a record by the ending before its recommendation**: `learning.Coverage` gains `withdrawn_before` and `gave_up_before`, and a record whose expectation lapsed, was withdrawn or given up counts as such also when a late recommendation came after it.
- **The head keeps the ending, the failed attempts and the last failure's cause** (`store.Head.ended`, `attempts`, `last_failure`), so a store's reads tell the endings apart without decoding an entry. `ended` is `ending.Ending`: `BeforeRecommendation(cause)` when the expectation ended, `AfterRecommendation(cause)` when the occurrence expired after it began; it is set exactly when the head's status is `expired`. One exception covers all three: a PostgreSQL head written before its migration 5, or since by a node of the previous release, holds no ending, no attempts and no last failure until its record is written again or the head is backfilled; its status is right whatever they say.
- **One cause type serves both stages, and a rule says which pairs exist.** Before a recommendation an expectation lapses, is superseded, withdrawn or given up; after it an occurrence's validity passes, it is superseded or its bundle recalls it. `ending.admits(ending)` states the rule; `ending.decoder` refuses any other pair, and the fold refuses a record not begun that says it was recalled. A head's status and its ending agree because the fold derives both from one value (`occurrence.head`, `occurrence.pending_head`); an adapter stores them as given, with the PostgreSQL exception above.

## Why

- Every consumer hand-wrote the same loop around an expectation and each invented its own "final but not ended" state: a request that gave up still read as pending, and one an operator dropped had no way to say so. An expectation that names its endings, and only those, leaves nothing to invent.
- A give-up written by a try that was not the latest (a stale try) wrote no failed attempt, so a record that ended that way did not say why. The failure belongs to the ending.
- `WithdrawnBefore("gave up")`, the prototype's answer for a give-up, made a give-up read as a withdrawal. One refusal that carries the cause cannot misname it, and it is one refusal for an application to handle instead of four.
- Counting a late recommendation only as "expected" hid a withdrawal or a give-up from coverage as soon as a slow model answered.
- The type says why an expectation ended, with no field that only one cause fills; and the cause of an ending has one home.

## Verification

The tests named without a file are in `test/endings_test.gleam`; those marked deadline are in `test/deadline_per_occurrence_test.gleam`, those marked late in `test/expectation_late_test.gleam`, those marked standing in `test/expectation_standing_test.gleam`, and those marked table in `test/expectation_rule_table_test.gleam`. `scripts/test.sh` runs them, and `scripts/test-postgres.sh` the PostgreSQL tests.

- **Each ending is stored with what it carries.** `the_new_endings_are_stored_with_what_they_carry_test`, `a_withdrawn_expectation_ends_with_its_reason_test`, and `a_give_up_says_why_even_without_an_attempt_of_its_own_test` for a give-up with no failed attempt of its own.
- **One refusal names the ending.** `read_on_a_key_given_up_refuses_it_as_given_up_test`, `recommend_once_after_a_withdrawal_is_refused_test`, and late `recommend_once_after_a_give_up_is_refused_test`; for a supersession, deadline `a_key_superseded_before_its_deadline_stays_refused_after_it_test` and `an_expected_key_superseded_while_the_model_runs_is_refused_test` in `test/owner_round_test.gleam`.
- **A late recommendation is kept after a lapse, a withdrawal or a give-up.** `a_late_recommendation_begins_expired_with_the_ending_before_it_test` (the fold); late `late_after_a_lapse_is_inert_test`, `late_after_an_unwritten_lapse_is_inert_test`, `late_after_a_withdrawal_is_inert_test` and `late_after_a_give_up_is_inert_test`, each also showing no second settlement notice; standing `s14_a_try_settled_after_a_withdrawal_is_kept_late_test`; deadline `a_recommendation_after_the_expiry_is_recorded_expired_test`.
- **Nothing follows a supersession or a recall.** `nothing_follows_a_supersession_test` (the fold); table `rt_superseded_recommend_older_test`, `rt_superseded_recommend_fresh_test` and `rt_superseded_recommend_newer_test`, and standing `s13_superseded_in_flight_recommend_writes_nothing_test` (a try settled after a supersession is refused and writes nothing).
- **The stage admits the cause.** `an_ending_holds_only_a_cause_its_stage_admits_test`: the decoder refuses the three other pairs, and the fold refuses a record not begun that says it was recalled.
- **Coverage.** `coverage_counts_a_record_by_the_ending_before_its_recommendation_test` and `coverage_counts_endings_only_of_expected_records_test`.
- **The head keeps the ending.** `the_head_of_a_record_0_5_0_wrote_says_how_it_ended_test` in `test/stored_expectation_test.gleam`; the conformance check "the head comes back as written", which every adapter runs, and `an_adapter_that_drops_how_a_record_ended_fails_the_head_check_test` in `test/conformance_test.gleam`. Against PostgreSQL, in `integrations/decisions_postgres/test/decisions_postgres/migrations_test.gleam`: `a_failure_holding_a_nul_is_kept_on_the_head_test`, and for the exception, `a_head_written_before_version_5_reads_its_new_columns_as_none_test` and `the_old_append_leaves_the_new_head_columns_unknown_test`.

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
