# A pre-judgment is one value on the policy's answer

<a id="adr-0110"></a>

Recorded on 2026-12-27. Amends how [ADR-0078](0078-a-bundle-is-pre-judged-per-item-and-may-hand-an-item-to-a-delegate-point.md#adr-0078) keeps the pre-judgments on `policy_applied`. When a bundle is pre-judged and what follows are unchanged.

## Decision

- `entry.PolicyApplied` holds `prejudged: Option(entry.Prejudged(output))` in place of `items`, `item_version` and `standing`. `Prejudged` holds the item policy's version, its answer per item, and the list as it would be released.
- The stored entry keeps its members `item_version`, `items` and `standing`. A stored entry with items or a standing list and no `item_version` is refused as unreadable.

## Rationale and alternatives

- The three fields are written by one answer and by no other. Apart, they could say that a list was reduced by an item policy that never ran, and each reader had to know which of the three to test.
- Nesting the stored form too was rejected: it would need a migration, and changes nothing for a reader of the type.

## Consequences

- Code that matches on `PolicyApplied` fields changes. No stored record changes.

## Verification

- `test/stored_members_test.gleam`: a pre-judgment is read back as it was written, and one without its version does not decode.
