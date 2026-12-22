# An act given on a card carries the surface it came through

<a id="adr-0081"></a>

Recorded on 2026-12-02, as ADR-0077 on its branch, and renumbered when the bundle decision took that number. Extended on 2026-12-03 by the owner's review: the surface is on every act a person gives on a card, it is never empty and it is bounded, and the export always names it. Extends [ADR-0011](0011-a-verdict-is-bound-to-the-showing-it-was-given-on.md#adr-0011).

## Decision

- A card can say what the act given on it comes through: `decisions.through(card, surface)` takes a text and returns the card with the surface set, and `decisions.surface(card)` reads it back (`Option(Surface)`). A card from `open` or `resume` has none, and `expand` and `note` keep the card's surface.
- **Every entry that records a person's judgment given on a card carries the card's surface.** There are four: `decided` (`decide`, `decide_bundle`, `reject_bundle`), `reviewed` (`review`, `review_bundle`, `reject_reviewed_bundle`), `handed_over` (an operator, or their agent, hands an item of a bundle over through a card) and `verdict_refused`, on every path that refuses a verdict: a refusal at release, a policy's deny of a changed list, and its deny of an approval of a list a return left denied. `entry.Decided`, `entry.Reviewed`, `entry.HandedOver` and `entry.VerdictRefused` gain a last field, `surface: Option(Surface)`.
- **The card is the one source.** `Decided` and `HandedOver` are written in one expression of the one function every verdict verb goes through, `Reviewed` in the one function every review verb goes through, and both read the card. The rollback token is built in one private function, which takes the card and reads from it who gave the verdict, on which showing and through which surface, so no refusal path passes a surface by hand or can leave it out. `bundle.Judgment` holds the operator's acts and the showing it answers and no surface: the card it is given with has it.
- **`returned` carries none.** A `returned` entry is written on the bundle when a delegate's verdict comes back. The person's act there is the delegate's own `decided` entry on the delegate occurrence, which carries the surface of the card it was given on; the bundle's `returned` entry names the point and who judged, and the delegate occurrence is found by its key. A surface on `returned` would repeat that fact in a second place, where it could only agree or be wrong. A return with no person behind it (the delegate point's own policy, an expiry, a recall) has no surface to carry at all.
- **`opened`, `expanded` and `noted` carry none.** They record what a validator was shown, looked up and wrote down, not a judgment, and dash-crm's question is which judgments came from an agent. `through` is said on the card `open` returns, after its showing is recorded.
- **A surface is never empty and never longer than 255 bytes.** `vocabulary.Surface` is opaque and built only by `vocabulary.surface(name)`, which returns `None` for an empty name and cuts a name longer than `vocabulary.max_surface_bytes` (255, the length the PostgreSQL store keeps for a name) on a character boundary. So "no surface" has one form, `None`, on the card, on every entry and in the stored text, and an entry cannot grow without limit. `through` is total: an empty text leaves the card with no surface, and a long one is cut. It returns no `Result`, because a surface decides nothing and a badly spelled one must not cost a person their verdict; the caller has one line and no error to handle. Said again on a card, it replaces what the card said.
- The library never reads the surface. No check, policy, eligibility, tally, replay or invariant depends on it; what a surface means and how it is spelled (`"desk"`, `"mcp:claude-desktop"`) belong to the application.
- The surface lives in the entry's stored text, as a `surface` member written only when there is one. The member is a text or it is absent: the decoder is the encoder's exact inverse, so an entry whose `surface` is `null`, empty or longer than a surface holds does not decode. An act given without one is stored with no such member, and an entry written by 0.3 reads with `None`. The storage port and the PostgreSQL schema do not change, so the surface needs no migration of its own.
- **The export always names the surface.** In `decision-example.v2` each element of `verdicts` (the verdicts, then the reviews) is `{by, verdict, surface}` and each element of `hand_overs` is `{item, point, by, surface}`: `surface` is the name, or `null` when the application gave none. This follows the rule of [ADR-0080](0080-learning-reads-a-bundle-item-by-item.md#adr-0080) that every member is always there, so a reader has one shape and does not tell "none" from "not written". The stored entry and the export differ on purpose: the entry leaves the member out so that records without a surface stay as they were written, and the export, which nothing reads back and which is not yet published, writes it always. A refused verdict is not exported, as before; its surface is on the record.
- **One reader.** `occurrence.verdicts`, `occurrence.verdict` and `occurrence.reviews` return `occurrence.Given(by, verdict, surface)` in place of a pair, so an application reads a verdict's surface where it reads the verdict, and the export reads the same functions: no second walk over the entries can disagree with the first.
- **The same act sent again through another surface is the same act.** A verdict or a hand-over sent again on the same card stands as before, whatever surface it is sent through, and its entry keeps the surface it was first given through: the comparison that recognises a retry leaves the surface out on purpose. A refusal is the same: `record_refusal` given the same refused verdict with the same reason through another surface appends nothing.

## Why

- dash-crm takes verdicts from its desk screens and from an operator's AI agent over MCP, and its learning record and export must keep the agent's verdicts apart, naming the agent's client. Only the application knows which surface carried a verdict, and the verdict's entry is the record the system learns from, so the surface belongs on that entry and nowhere beside it.
- An agent that can approve can also hand an item over, and a hand-over changes who judges; a record that marked the agent's verdicts and not its hand-overs would hide half of what the agent did. A refused verdict is kept so that a rule that is too strict shows, and it shows only if it says who tried and through what.

## Verification

The tests named without a file are in `test/verdict_surface_test.gleam`; those marked uc22 are in `test/uc22_bundle_policies_test.gleam`. `scripts/test.sh` runs them.

- **The card.** `a_card_has_no_surface_until_told_test`: none from `open`, kept through `note` and `expand`, and a second `through` replaces the first.
- **Never empty, never long.** `an_empty_surface_is_no_surface_test`, `a_long_surface_is_cut_test`, `a_malformed_stored_surface_does_not_decode_test` and `a_null_surface_does_not_decode_test`. The fixture `build_a_surface` fails to compile, so a surface is built only through `vocabulary.surface` (`scripts/check_negative.sh`).
- **Every act.** `a_verdict_records_its_surface_test`, `a_review_records_its_surface_test`, `a_refused_verdict_keeps_its_surface_test` for a refusal at release; in uc22, `a_bundle_verdict_keeps_its_surface_test`, `a_bundle_review_keeps_its_surface_test`, `a_denied_verdict_keeps_its_surface_test` for a policy's deny, `an_approval_a_return_left_denied_keeps_its_surface_test` for the deny of an approval, and `a_hand_over_and_the_delegates_verdict_keep_their_surfaces_test` for the hand-over and the delegate's own verdict. The two bundle tests also show that `preview` through a card with a surface writes nothing.
- **Sent again.** `a_verdict_sent_again_through_another_surface_keeps_the_first_test`, and in uc22 the hand-over and the refusal sent again in the tests above.
- **Stored as before.** `a_verdict_without_a_surface_is_stored_as_before_test` and `a_verdict_stored_before_surfaces_reads_without_one_test`. A store keeps an entry's text as it is given (`decisions/conformance`), so no store needs a test of its own.
- **The export.** `the_export_carries_the_surface_test`, and in uc22 `the_export_always_names_the_surface_test`, which asserts the member names of each exported verdict and hand-over.
- **Usage.** `examples/usage/src/decisions_usage/surface.gleam`, run by `a_verdict_says_what_it_came_through_test`.

## Alternatives

- **A field on `Validator`.** A surface is a fact of the session, as the decision sets are, but every application constructs `Validator`, so a new field breaks each of those calls. The card is opaque and already carries the session's validator into the verb.
- **A new verb, `decide_through`, beside `decide`, and one beside `review`.** Two verbs for one optional value, and a third path through the refusal; a card that carries the surface reaches all three.
- **A separate entry kind for the surface.** A release that knows no such kind cannot read the record, and the database's kind constraint would need a migration. A member of the act's own entry needs neither, and is absent from every entry that has no surface.
- **A typed surface, such as `Desk | Agent(client)`.** The library would own a vocabulary that is the application's, and a new surface would need a release. A text the application spells keeps the meaning where it is decided.
- **`through` returning a `Result`, refusing an empty or over-long text.** It would tell an application its surface was malformed. Rejected: every caller would handle an error for a value that decides nothing, and a verdict could fail on its label. Cutting follows how the library bounds a reason it takes on its own (`model.max_reason_bytes`).
- **`Option(String)` on the entries, with `through` normalising.** Rejected: `Some("")` stays a value anyone can build and encode, a third state beside none and a surface, which the decoder would then have to refuse. The opaque type makes it unwritable, as `vocabulary.Item` does for an item name.
- **The export's `surface` written only when present,** as the stored entry does. Rejected: it is the conditional member ADR-0080 removed from the export.
- **A JSON value instead of a text.** Nothing yet needs structure; a text that names the surface, with the client in it, is enough, and a structured value can be added later without changing stored verdicts.

## Consequences

- An application that never calls `through` records what it recorded before.
- What a surface says is not checked: an application that wants a closed set of surfaces builds the text from its own type.
- A name over 255 bytes is cut silently, so two long names that share their first 255 bytes read as one surface.

## What changes for consumers

- `decisions` 0.4: new `decisions.through`, `decisions.surface`, `vocabulary.Surface`, `vocabulary.surface`, `vocabulary.surface_name` and `vocabulary.max_surface_bytes`.
- `occurrence.verdicts`, `occurrence.verdict` and `occurrence.reviews` return `occurrence.Given` records: `given.by` and `given.verdict` replace `pair.0` and `pair.1`.
- Source changes: `entry.Decided`, `entry.Reviewed`, `entry.HandedOver` and `entry.VerdictRefused` gain a `surface` field, so a pattern that names every field, or a constructor, must add it (as `entry.Expected` gained `valid_until` in [ADR-0054](0054-an-occurrence-may-carry-its-own-deadline.md#adr-0054)). A pattern with `..` compiles unchanged.
- Stored records: none change, and the surface needs no migration. `decisions_otp` and `decisions_postgres` need no change for it.
