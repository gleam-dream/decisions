# A verdict carries the surface it came through

<a id="adr-0081"></a>

Recorded on 2026-12-02, as ADR-0077 on its branch, and renumbered when the bundle decision took that number. Extends [ADR-0011](0011-a-verdict-is-bound-to-the-showing-it-was-given-on.md#adr-0011).

## Decision

- A card can say what the verdict given on it comes through: `decisions.through(card, surface)` returns the card with the surface set, and `decisions.surface(card)` reads it back (`Option(String)`). A card from `open` or `resume` has none, and `expand` and `note` keep the card's surface.
- `decide` and the bundle verdict verbs record the card's surface on the `decided` entry, `review` and the bundle review verbs on the `reviewed` entry, and a refused verdict, at release or by a policy's deny, carries it in the rollback token to the `verdict_refused` entry. `entry.Decided`, `entry.Reviewed` and `entry.VerdictRefused` gain a last field, `surface: Option(String)`.
- The library stores the surface as given and never reads it. No check, policy, eligibility, tally, replay or invariant depends on it; what a surface means and how it is spelled (`"desk"`, `"mcp:claude-desktop"`) belong to the application.
- The surface lives in the entry's stored text, as a `surface` member written only when there is one. The member is a text or it is absent: the decoder is the encoder's exact inverse, so an entry whose `surface` is `null` does not decode. A verdict without one is stored byte for byte as before; an entry stored before surfaces existed reads with `None`; a release that knows no surface reads a newer verdict, since its decoders leave unknown members out. The storage port and the PostgreSQL schema do not change, so `decisions_postgres` needs no migration.
- The `decision-example.v2` export writes a verdict's `surface` member only when it has one.
- A verdict sent again on the same card stands as before, whatever surface it is sent through, and keeps the surface it was first recorded with.

## Why

- dash-crm takes verdicts from its desk screens and from an operator's AI agent over MCP, and its learning record and export must keep the agent's verdicts apart, naming the agent's client. Only the application knows which surface carried a verdict, and the verdict's entry is the record the system learns from, so the surface belongs on that entry and nowhere beside it.

## Alternatives

- **A field on `Validator`.** A surface is a fact of the session, as the decision sets are, but every application constructs `Validator`, so a new field breaks each of those calls. The card is opaque and already carries the session's validator into the verb.
- **A new verb, `decide_through`, beside `decide`, and one beside `review`.** Two verbs for one optional value, and a third path through the refusal; a card that carries the surface reaches all three.
- **A separate entry kind for the surface.** A release that knows no such kind cannot read the record, and the database's kind constraint would need a migration. A member of the verdict's own entry is ignored by older releases.
- **A typed surface, such as `Desk | Agent(client)`.** The library would own a vocabulary that is the application's, and a new surface would need a release. A text the application spells keeps the meaning where it is decided.
- **A JSON value instead of a text.** Nothing yet needs structure; a text that names the surface, with the client in it, is enough, and a structured value can be added later without changing stored verdicts.

## Consequences

- An application that never calls `through` records what it recorded before.
- The surface is not checked: an application that wants a closed set of surfaces builds the text from its own type.

## What changes for consumers

- `decisions` 0.4: new `decisions.through` and `decisions.surface`.
- Source changes: `entry.Decided`, `entry.Reviewed` and `entry.VerdictRefused` gain a `surface` field, so a pattern that names every field, or a constructor, must add it (as `entry.Expected` gained `valid_until` in [ADR-0054](0054-an-occurrence-may-carry-its-own-deadline.md#adr-0054)). A pattern with `..` compiles unchanged.
- Stored records: none change, and none need a migration. `decisions_otp` and `decisions_postgres` keep their code.
