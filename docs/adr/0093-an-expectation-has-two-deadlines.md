# An expectation has two deadlines: recommend-by ends it, decide-by bounds the decision

<a id="adr-0093"></a>

Recorded on 2026-12-06. Supersedes the expectation's deadline of [ADR-0054](0054-an-occurrence-may-carry-its-own-deadline.md#adr-0054), whose proposal deadline and effective deadline stand.

## Decision

- An expectation carries two instants. **`recommend_by`** is when a recommendation must exist under the key: the record not begun is due at it and lapses at it, by the store clock, whether or not its wake-up is delivered. **`decide_by`** is the decision deadline it gives the occurrence that follows; it is one bound of the effective deadline, with the point's validity counted from the recommendation and the proposal's `valid_until`. `recommend_by` ends the expectation only: an occurrence recommended before it is not expired by it.
- The application sets `recommend_by` on every expectation (`decisions.expectation(.., recommend_by:)`, `Within(duration)` on the store clock or `At(instant)`) and `decide_by` only when it wants one (`decisions.decided_by`; given twice, the earlier instant is kept, as a deadline only moves earlier). An expectation without `decide_by` does not bound the decision.
- The `expected` entry stores each deadline as a member of its own. Preservation: when the two coincide the entry is written byte for byte as 0.5.0 wrote its one deadline, and every entry 0.5.0 wrote is read as 0.5.0 read it and written back unchanged. Exclusivity: the one-deadline member and the two-deadline members never appear together, a member is present or absent and never null, no deadline is past the year 9999, and a decision deadline needs a recommend-by deadline and is never earlier than it (`decided_by` brings `recommend_by` to it); an entry that breaks one of these does not decode and is not written. `decisions/entry` holds the codec and its member names.
- An entry 0.5.0 wrote keeps both meanings: its `valid_until` is `recommend_by` and `decide_by` at once, and one without `valid_until` has neither, as before. The fold reads both from every entry, and the record's deadline of each kind is the earliest its expectations carry, so a later expectation only ever brings either earlier.
- `occurrence.Pending` holds `recommend_by` and `decide_by` (formerly one `valid_until`) and the trigger of the record's first entry.

- **Entries are stamped when the desk writes them, and the lapse instant is `recommend_by`.** An expiry written late, by the first verb that finds the record past its deadline because no wake-up came, carries the time it was written, as every entry does (ADR-0008): the record stays append-only truth and its times stay in order. When the expectation lapsed is `recommend_by`, on the record (`occurrence.Pending.recommend_by`); nothing reads the expiry's time as the lapse instant: the settlement notice carries no time, and coverage counts endings, not times.

## Why

- 0.5.0's one deadline meant both "give up recommending" and "the decision is worth nothing after this". Consumers needed them apart: a reply drafted within fifteen minutes may be decided for hours; one deadline either expired good drafts before anyone saw them or left work pending for hours.
- Writing the coinciding case exactly as 0.5.0 did keeps every stored 0.5.0 entry readable and re-writable unchanged, and keeps one way to store each meaning. Separate members, instead of `valid_until` plus a `decide_by` that may be null, avoid a three-way member (absent, null, instant) whose absent case means something else again.

## Verification

The tests named without a file are in `test/stored_expectation_test.gleam`; those marked deadline are in `test/deadline_per_occurrence_test.gleam`, and those marked standing in `test/expectation_standing_test.gleam`. `scripts/test.sh` runs them.

- **Preservation.** `coinciding_deadlines_are_stored_as_0_5_0_stored_one_test`, and `every_entry_0_5_0_wrote_is_read_and_written_unchanged_test` over every row Hex decisions 0.5.0 wrote; `every_record_0_5_0_wrote_folds_to_its_head_test` for the records they make.
- **Exclusivity and strict decoding.** `differing_deadlines_are_stored_apart_test`, `every_stored_shape_decodes_test`, `valid_until_beside_another_deadline_does_not_decode_test` (either side an instant or null), `a_null_valid_until_does_not_decode_test` (no release wrote a null `valid_until`) and `the_new_deadline_members_decode_strictly_test` (a decision deadline alone or earlier, a null member, an instant past the year 9999, and that such a pair is not written).
- **Both meanings of a 0.5.0 deadline.** `a_deadline_0_5_0_wrote_ends_the_expectation_and_bounds_the_decision_test`.
- **The lapse.** `recommend_by_ends_the_expectation_and_decide_by_bounds_the_decision_test`: the record not begun is due at `recommend_by`, and an occurrence recommended before it is bounded by `decide_by`, not expired at `recommend_by`. Deadline `the_clock_decides_without_the_wake_up_test` for the store clock without the wake-up.
- **The earliest deadline of each kind.** Deadline `repeating_the_expectation_keeps_the_first_deadline_test` for a coinciding pair; standing `s07_an_earlier_recommend_by_appends_and_moves_the_wake_up_test`, `s07_an_earlier_decided_by_appends_test`, `s05_an_earlier_decided_by_clamps_recommend_by_test` and `decided_by_twice_keeps_the_earlier_instant_test` for the two apart.
- **Entries are stamped when written.** Standing `a_lazily_written_expiry_is_stamped_when_it_was_written_test`: an expiry written late carries the time it was written, and the record keeps `recommend_by` as the lapse instant.

## Alternatives

- **One deadline, as in 0.5.0.** Rejected: it couples two decisions applications make separately.
- **`valid_until` for `recommend_by` and an optional, nullable `decide_by`.** The prototype's form. Rejected: a null that differs from an absent member is easy to write wrong and to read wrong.
- **A recommendation expired whenever it comes after `recommend_by`, and nothing else.** That is what this does; the alternative of also expiring an occurrence recommended in time at `recommend_by` was rejected, because the expectation is kept, and it ended the moment the recommendation existed.

## Consequences

- No version before 0.6.0 reads a `recommend_by` or `decide_by` member: a 0.5.0 node reads such an expectation as one without a deadline. Every node runs 0.6.0 before the first 0.6.0 write, and there is no rollback.
- `occurrence.Pending.valid_until` is `recommend_by`, beside `decide_by` and `trigger`.
