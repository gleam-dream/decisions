# A bundle is one occurrence whose output is an ordered list of named commands

<a id="adr-0077"></a>

Recorded on 2026-11-29. Supersedes [ADR-0058](0058-occurrences-proposed-together-are-a-bundle-completed-by-a-follower.md#adr-0058) and [ADR-0062](0062-bundle-admission-holds-the-bundle-lock-and-a-member-key-is-scoped.md#adr-0062). Keeps the item rule of [ADR-0072](0072-a-bundle-item-holds-no-slash.md#adr-0072).

## Decision

- **A bundle is one occurrence whose output is an ordered list of named commands, judged by one operator in one atomic verdict.** A command is data: a value of the application's union type with its parameters, such as `Run(script)` or `IssueInvoice(to, amount)`. It describes an action to run later; nothing runs while the list is judged.
- **The value.** The pure module `decisions/bundle` holds `Bundle(o)`, an opaque ordered list of `#(Item, o)` in which no item name appears twice; `new(items)` refuses a repeated name with `RepeatedItem(item)`, and the list may be empty. `items` reads it. `codec(of:)` writes a JSON array of `{"item": name, "command": <the command>}` in order, each command exactly through the item codec, and refuses on decoding a name `vocabulary.item` refuses and a name given twice.
- **The point.** `decisions.bundle_point(name, of: codec)` is an ordinary point whose output is a `Bundle(o)`, allowing approve, reject and correct. Its policy reads facts of the whole list with the existing `decisions.fact(point, key, from: fn(Bundle(o)) -> a)`. Everything an occurrence has applies unchanged: one card, one verdict, deadlines, holds, one release, assessments, the tally and replay.
- **The verdict.** `decisions.decide_bundle(desk, tx, card, final:, reasons:)` is the operator's atomic approval: the final list as it stands after their changes, and a reason per changed item. It gives `Approve` when `final` equals the list the card showed, otherwise `Correct(output: final, reason: Reason("revised", None))`, through the same path as `decide`, with all its checks and refusals. A rejection outright is `decide(..., Reject(reason))`. `decide` and a plain `Correct` stay allowed on a bundle point; a raw correction is a valid final list with no item reasons.
- **Item reasons.** The `decided` entry gains `reasons: List(#(String, Reason))`, item name to reason, written only when non-empty and decoded as `[]` when absent; every other verb writes `[]`. `occurrence.item_reasons` reads them for the output that stands: from the last verdict that corrected the output, or, when none did, from the last verdict.
- **Measurement.** `bundle.diff(recommended, final)` matches items by name and says for each `Kept`, `Corrected(from, to)`, `Removed` or `Added`, in the final list's order and then the removed items in the recommended order. `moved` is true for a kept or corrected item outside the longest common subsequence of the names both lists hold, so the fewest items read as moved. `learning.bundle_tally` counts, per recommender, proposals approved as proposed, approved as modified and rejected outright, and in accepted proposals the items proposed, kept, corrected, removed, added and moved; `bundle_precision` is kept over proposed, `bundle_recall` is kept and corrected over kept, corrected and added. `learning.tally` is unchanged: a modified list is a correction there, so a disagreement.
- **Nothing for bundles alone in the port, the stores or the schema.** The 0.2 and 0.3 member-bundle API is removed: `vocabulary.Bundle`, `recommend_bundle`, `recommend_member`, `member_key`, `bundle_lock`, `members`, `is_complete`, `BadBundle`, the bundle on the `recommended` entry, the occurrence and the head, the port's `members`, its conformance checks, invariant I9, the OTP store's bundle index and stress scenario, and the PostgreSQL `members` query. A `recommended` entry written by 0.3 with a `bundle` member still decodes; the member is not read. PostgreSQL gets no migration: the head's bundle columns of schema version 2 stay, written NULL by the version 2 `decisions_append` and never read, and their partial index, which only rows with a bundle key enter, stays harmless.

## The owner's decisions

The decisions as `issues/bundles/PRD.md` records them:

1. Is the bundle's follow-on the plan's own release? Settled 2026-11-29: yes; the bundle's release is the hand-off.
2. Do an item's effects run when it is released, or only with the plan? Superseded by 9: nothing runs before the verdict.
3. Is the bundle a declared, opaque value with its rules as data? Superseded by 9: it is a point whose output is a `Bundle(o)`.
4. Edits: add at a place, move, remove; one act per meaning. Kept, as per-item judgments in one verdict.
5. What does rejecting the whole do to items? Superseded by 10: a rejection is the one verdict; nothing ran.
6. Does the size leave members' heads? Superseded by 9: there are no members.
7. What does the bundle tally count, and where does it live? Kept: `learning.bundle_tally`, from the item diff.
8. Do bundles admitted by 0.3 keep a completion rule? Kept: no legacy path; the 0.3 member-bundle API is removed.
9. Are commands data, judged before anything executes? Settled 2026-11-29: yes; one union type, items of one point.
10. Who judges? Settled 2026-11-29: one operator, items and the whole in one atomic act.

## Why

- Commands are data that only make sense together, and nothing should execute until the whole list is approved. An output of one occurrence is exactly that: nothing is released before the verdict, and the release is once.
- One operator judges in one act, so there is one verdict to record and one moment to release. Per-item verdicts on separate occurrences would let half a list be decided while the rest waits, and need a rule for when the whole is done.
- Reusing the occurrence keeps every guarantee the library already proves (exactly one release, deadlines, holds, policy steps, the settlement notice, replay) without a lock, a key scheme, a port function or a schema column of its own.
- The record keeps the recommended list beside the released one, so the system learns item by item from `diff`: a corrected or removed command is a wrong step, an added one a miss, a list rejected outright a wrong approach.

## History

The branch went through two earlier designs. The first gave every bundle a **composition**: an ordinary occurrence at a composition point, grown by `add_member` with a `grown` entry and approved by `close_bundle`, beside the 0.3 member occurrences, with the application's follower starting the follow-on once the bundle was complete. The second made the bundle a **declared plan with member occurrences**: a hidden plan occurrence whose output was the ordered list of items, item occurrences admitted under the plan's lock, revisions recorded on the plan, and the plan's release as the one follow-on, with migration 3 and a port read without a lock. After an independent review of the plan design, the owner settled decisions 9 and 10: commands are data judged before anything runs, by one operator in one act. This design replaces both builds.

## Alternatives

- **A composition occurrence beside member occurrences.** Rejected: the composition was an occurrence in a costume, blocked verb by verb; membership had two truths that could disagree; the follow-on stayed each application's.
- **A plan desk with item occurrences.** Rejected: it needs a hidden plan, locks across the plan and its items, a key scheme, a port function and a migration, and splits one operator's judgment into many verdicts, when decision 10 makes the judgment one act.
- **A bundle record of its own, beside occurrences.** Rejected: it would need its own notice, delivery, set-aside and replay rules in every store, all of which an occurrence already has.

## What changes for consumers

- The member-bundle API is removed. Declare a point with `bundle_point(name, of: codec)` over the application's command type, recommend a `Bundle(o)` built with `bundle.new`, and judge it with `decide_bundle` (or `decide` with `Reject`). Measure with `bundle.diff` and `learning.bundle_tally`.
- Drain open 0.3 bundles before upgrading: their members decode as ordinary occurrences, but nothing reads their bundle any more.
- `entry.Decided` has a new field, `reasons`; a pattern that lists every field needs it.
- `store.Head` loses `bundle` and `store.Port` loses `members`, so an adapter drops both. PostgreSQL needs no migration.
- decisions_otp 0.4.0 and decisions_postgres 0.5.0 accept core 0.4.
