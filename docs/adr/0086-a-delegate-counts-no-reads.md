# A delegate occurrence counts no reads

<a id="adr-0086"></a>

Recorded on 2026-12-03. Supersedes the statements of [ADR-0079](0079-a-run-keeps-what-it-received.md#adr-0079) and [ADR-0080](0080-learning-reads-a-bundle-item-by-item.md#adr-0080) that `learning.read_tally` counts a bundle's reads once per occurrence, so once more for each delegate.

## Decision

- **`learning.read_tally` skips a delegate occurrence**, one whose parent is `ParentBundle`: it counts none of its reads and does not count it among the examples. The delegate still carries the bundle recommendation's reads whole (ADR-0079), so its card and its export show what the bundle's model had when it proposed the item.
- So a bundle's reads are counted once, on the bundle, and a delegate point's tally is empty; added together they count each read once.
- **What a delegate point's validators opened is not tallied either.** A `widened` delegate example holds what they opened among its reads, and the delegate is skipped whole. Counting only those expansions was rejected: a widened example lays an opened read over the read it answers, so the tally could not tell an opened read from the bundle's without reading the record again, and a delegate point has no model whose reads the count would inform.

## Why

- A read tally says which reads a point's model makes, to decide which reads to fetch before it runs. A delegate point has no model of its own for a handed-over item: the bundle's model made the reads, once. Counting them again per delegate made a read look more used the more items were handed over.

## Alternatives

- **The delegate occurrence points at the bundle's reads instead of copying them.** It would count once with no rule in the tally. Rejected: the delegate's card, its export and a replay of it need the reads on its own record, and pointing would add a lookup across occurrences to each of them. Skipping in the one fold that double-counts is the smaller change.
- **Keep counting per occurrence and tell the caller to tally one point at a time** (ADR-0080). Rejected: a tally across points is a natural thing to add up, and it was wrong by construction.

## Consequences

- A delegate point's `read_tally` is empty, widened or not; its examples still count in `tally` and `replay` as before. What a delegate's validators open is visible in the export's `expansions`, not in the read tally.

## What changes for consumers

- `decisions` 0.5: `learning.read_tally` counts nothing for a delegate occurrence.
