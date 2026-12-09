# A key has one door, and every record begins with its expectation

<a id="adr-0098"></a>

`withdraw_expectation` is replaced by the outcome `Abandon(reason)` ([ADR-0101](0101-one-work-per-delivery-and-abandon-is-an-outcome.md#adr-0101)).

Recorded on 2026-12-09. Builds on [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094) and [ADR-0097](0097-0-6-is-a-fresh-baseline-with-no-upgrade-path.md#adr-0097). Replaces the `KeyExpected` refusal of [ADR-0095](0095-the-old-expectation-verbs-are-removed-and-the-call-scope-helper-is-named.md#adr-0095).

## Decision

- **One verb starts a record.** `recommend_once(desk, tx, key:, expectation:, proposal:)` takes the key's expectation beside the proposal. On a key that holds nothing it writes the `expected` entry and the `recommended` entry in one append. On a key that holds anything it is the expectation's redelivery: `expect`, then `settle` of the open try with the proposal. It answers a `Standing`. `recommend`, which began a record under a new id with no expectation, is removed; a key with no natural name is `new_key(desk, tx)`. `KeyExpected` is removed.
- **A recommendation written in the same append as its expectation is never late.** Lateness is a recommendation that comes after its expectation ended; one written with its expectation comes after nothing, so its `recommend_by` is not checked against it. `recommend_once` on a new key with a passed `recommend_by` still records the occurrence. A passed decision deadline (`decided_by`, or the proposal's `valid_until`) still expires the occurrence at once: that deadline bounds the decision, not the recommendation. `take` writes the delegate's expectation with `recommend_by: At(now)` and its recommendation in one append under the same rule.
- **The trigger and the subject are the expectation's.** `decisions.proposal(context:, recommending:)` names neither, and the stored `recommended` entry no longer repeats them; the fold reads them from the record's `expected` entry. `settle` with `Recommend(proposal)` therefore refuses nothing for the subject: `ExpectedOtherwise` comes only from `expect` and `recommend_once`.
- **A key is a `decisions.Key`**, an opaque type. `decisions.key(text)` refuses the empty text (`EmptyKey`), text over 255 bytes (`KeyTooLong(bytes:)`) and text that holds U+0000 (`KeyHoldsNul`); `new_key` takes one from the port's `new_id`; `key_to_string` gives the text back. Every verb that names a record by its key takes one: `recommend_once`, `expect`, `attempt`, `withdraw_expectation` and `read_record`. The verbs that name an occurrence by its id keep the id as text.
- **A hand-over's key is the hand-over's.** `take` on a key that holds anything but its own occurrence, an application's expectation included, is refused `KeyTaken(point)`.

## Why

- Two doors to one key made two shapes of record: one that began with an expectation and one that did not. Every reader had to handle both (`was_expected`, a coverage that counted some records and not others), and an expected key needed a refusal of its own so a proposal about another subject could not take it. With one door every record has one shape, the refusal goes, and coverage counts every record.
- A proposal that repeated the trigger and the subject could disagree with the expectation it settled; the check that caught it was the only reason `settle` looked at the subject. Naming them once removes the disagreement rather than detecting it.
- The rules of a key are the stores': PostgreSQL keeps at most 255 bytes of a name (`max_name_bytes`) and no NUL in text, and the OTP runtime joins keys with U+0000. A text key let a verb reach the store with a key it would refuse; a `Key` cannot be one.

## Verification

- **A new key holds its expectation before its recommendation, both written by one call; a second call writes nothing; a passed `recommend_by` still records on time; the stored recommendation names no trigger or subject; the key rules; `new_key` gives fresh keys**: `test/one_door_test.gleam`.
- **`recommend_once` on an expected key is its redelivery: another subject is refused `ExpectedOtherwise`, an ended key answers how it ended**: `test/expectation_standing_test.gleam`, `test/endings_test.gleam`, `test/expectation_late_test.gleam`.
- **A hand-over writes the delegate's expectation first, and a key an application expected is refused `KeyTaken`**: `test/uc22_bundle_policies_test.gleam`.
- **The settle rule table without a subject check**: the S20 random walks in `test/expectation_property_test.gleam`.
- **`recommend`, a key as text, a key built by hand and a proposal that names its subject do not compile**: `fixtures/negative/`.

## Alternatives

- **Keep `recommend` with a generated key and no expectation.** Rejected: it keeps the second shape of record this decision removes.
- **Keep the trigger and subject on the proposal and check them against the expectation.** Rejected: a check for a state that need not exist.
- **Count a recommendation written with a passed `recommend_by` late.** Rejected: nothing ended before it, so it would start expired with no ending on the record to say why.
- **Keep keys as text and refuse a bad one at the store.** Rejected: every store would refuse it differently, and late.

## Consequences

- Every record's first entry is `expected`, so a record holds one more entry than a 0.5 record that began with `recommend`.
- `decisions.key(released)`, the idempotency key of a release, is renamed `release_key`, since `key` makes a record's key.
