# A delegate is connected by its desk

<a id="adr-0111"></a>

Recorded on 2026-12-27. Replaces the handlers with which [ADR-0078](0078-a-bundle-is-pre-judged-per-item-and-may-hand-an-item-to-a-delegate-point.md#adr-0078) connects a bundle desk and a delegate desk. What a hand-over, a return and a recall do is unchanged.

## Decision

- `decisions.delegating(desk, to: fn() { delegate_desk })` connects a bundle desk to the desk of one delegate point. The library recommends the item there and recalls it there.
- `decisions.returning_to(desk, fn() { bundle_desk })` connects the delegate desk back. The library records the result on the bundle.
- Each is called once for each point. A hand-over and a recall go to the desk whose point the hand-over names. A return goes to the desk whose point holds the bundle.
- A step without its connection is refused: `HandOverFailed`, `RecallFailed` or `ReturnFailed`.
- The verbs `take`, `recall` and `returned`, their values, and the two functions that take handlers are internal. The library's tests use them to make one step fail.

## Rationale and alternatives

- Every handler had the same content: call the matching verb on the other desk and wrap its refusal. A handler that did less was a defect. One that ignored the recall ended the bundle and left the delegate waiting. One that called a desk of another point was found only when it ran.
- Each desk is a function, because each of the two desks names the other.
- One function that connects both desks was rejected. The bundle desk and the delegate desk are built and used apart, so each must hold its own connection.
- Doing nothing for a missing recall or return, as before, was rejected. It let one record settle while the other waited for it, until a deadline or for ever.

## Consequences

- An application cannot run its own code between a hand-over and the recommendation at the delegate point. No known application does.
- A desk built only to judge must also be connected, since its verdict can settle a bundle or a delegate.
- No stored record changes.

## Verification

- `test/delegating_test.gleam`: a bundle with two delegate points, a delegate point with two bundle points, and each missing connection.
- `test/superseding_handlers_test.gleam` and `test/ended_while_handing_over_test.gleam`: a step that fails settles neither record.
