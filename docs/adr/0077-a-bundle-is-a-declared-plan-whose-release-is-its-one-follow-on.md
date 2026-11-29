# A bundle is a declared plan, and the plan's release is its one follow-on

<a id="adr-0077"></a>

Recorded on 2026-11-29. Refines ADR-0058 and ADR-0062.

## Decision

- **A bundle is declared, as a point is.** `decisions.bundle_point(name)` names the bundle and its plan's point. `editable(edits)` says which edits reviewers may make (`Edit`: `Adding`, `Moving`, `Dropping`; all by default), and `bundle_valid_for(duration)` gives the plan a validity. The plan's verdicts are approve and reject.
- **The bundle declares when its items take effect (`Runs`).** `plan_desk(point, items:, items_under:, drives:, under:, over:)` is `WithThePlan`: the items are of one point; an item's approval or correction ends it `accepted`, a recorded future action; a hold on the item point does not apply; the plan's tool receives `List(#(Item, o))`, the kept items with their final outputs, in order. `bundle_desk(point, members:, drives:, under:, over:)` is `Individually`: each member, at any of its `member_point(desk)` points, is released through its own point's tool when accepted, and the plan's tool receives the released items, `List(Item)`. Both return an opaque `BundleDesk(payload, tx)`. `items_of(plans)` is a plan desk's item `Desk(o, tx)`, which admits no item itself (`ItemsOfAPlan`).
- **The plan is hidden.** The plan is an occurrence at the bundle's point, under `plan_key(bundle)`, the bundle's key and a slash, whose output is the ordered `List(Item)`. No `Desk` of it exists. `open_plan` and `resume_plan` give an opaque `PlanCard` (`plan_ticket`, `plan_shown`, `plan_holder`), which `decide` does not take.
- **Admission.** `propose(plans, tx, key:, items:)` admits a plan desk's plan, recommended by the first item's recommender, then every item, in one transaction. `propose_bundle(reports, tx, key:, proposal:)` admits a bundle desk's plan, and `recommend_member` each member at its point. A member is admitted only while the plan's standing list names its item (`NotListed`); no plan yet is `NoPlan` (`Retry`); a plan rejected or expired before the member arrived is `Closed`. Every admission loads the plan's key first, then the member's.
- **One act per meaning.** Rejecting an item, its own verdict, removes it from the plan's release. `revise(desk, tx, card, revision)` changes only what has no item record: `Add(item, at:, output:)` (`addition(output, signals:)` for a plan desk, `member_addition(at: desk, output:, signals:)` for a bundle desk) admits an item as the validator's own act (`Person(subject)`, `OwnAct`); `Move(item, at:)` moves one; `DropItem(item)` drops one that never arrived (`Arrived` otherwise). A place is `Before(item)`, `After(item)` or `AtEnd`. A revision appends `revised(by, output)`, the list that stands after it: like a correction it replaces the standing list and voids earlier approvals, but it is nobody's approval, and a card shown before someone else's revision is refused with `OutputChanged`. An edit the declaration forbids is `NotEditable(edit)`; a plan already decided is `Closed`; a revision sent again by the same validator is found and writes nothing.
- **The plan's verdict and release.** `close(desk, tx, card, ApprovePlan | RejectPlan(reason))` is the plan's verdict. An approved plan, by the close or by its policy, including a policy that proceeds later, is `accepted` until every listed item is decided (plan desk: accepted, rejected or expired; bundle desk: settled), then released once with the payload as it stands; each kept item of a plan desk is then marked `released` under the plan's release key. `finish(desk, tx, bundle:)` does this when it holds and nothing otherwise; `follower(desk)` calls it from any settlement notice of the plan or an item, and `plan_waker(desk)` delivers the plan's wake-ups. The plan follows the occurrence lifecycle; no head status is new.
- **Rejecting the plan ends what is open.** A rejected or expired plan ends every open item in the same act, `expired` with the new `ExpiryCause` `BundleEnded`, and for a plan desk every accepted item too. Items already decided keep their verdicts; items already released stand; the plan is never released. A refusal by the plan's tool ends the plan `refused`, with its items ended the same way.
- **Locks.** The plan's key first, then items in ascending id order. Deciding an item takes only the item's lock. `close` and `finish` re-check under the plan's lock, so they and the last item's verdict meet in either order and the plan is released once. The separate bundle lock of ADR-0062 is gone: every admission loads the plan's key first.
- **Notices.** A plan desk's item admits its one settlement notice when it is decided, and none when the plan marks it released (`notified`). A bundle desk's member and the plan admit theirs when they settle.
- **One truth about membership.** `vocabulary.Bundle` is the key alone, `vocabulary.bundle(key:)`; no head records a size. PostgreSQL migration 3 relaxes `decisions_occurrences_bundle` so a key without a size is allowed and accepts the `revised` kind; the column and the version 2 append stay for rolling deploys, and new appends write no size.
- **Measurement.** The port gains `entries(tx, id)`, a committed read of a record without a lock. `read_bundle(desk, tx, bundle:)` returns `Bundled(plan:, members:, changes:)` through it and `members`, without a lock; `diff` returns the changes: `Change(item, origin, outcome)` with origin `Proposed` or `Added(by)` and outcome `NotArrived`, `Open`, `Kept`, `Corrected`, `Removed`, `Ended` or `Dropped`, in the plan's final order, then the removed and dropped items. `learning.bundle_tally` counts per recommender plans proposed, approved as proposed, approved as modified and rejected outright, and in released plans the items proposed, kept, corrected, removed (rejected or dropped) and added; `bundle_precision` and `bundle_recall` are functions over the counts.
- **No legacy path.** A bundle admitted under 0.3, members and no plan, is refused with `PredatesPlans` by `propose`, `propose_bundle` and `recommend_member`. I9 checks the single truth: every member is an item its plan lists, at most one per item, and no dropped item has a member (`testing.audit_plan`).

## The owner's decisions (2026-11-29)

1. The bundle's follow-on is the plan's own release, run once by the library when the plan is final. Applications wire the library's follower; `recommend_once` under a derived key is no longer the pattern.
2. The bundle declares when items' effects run: with the plan, as commands that are data until the plan as a whole is approved, or individually, as expense lines paid one by one.
3. The bundle is a declared, opaque value with its rules as data; the plan's occurrence is hidden, so verbs meaningless on a plan cannot be called.
4. One act per meaning: rejecting an item removes it; plan edits cover only what has no item record (add at a place, move, drop an item that never arrived). The final verdict approves the plan as it stands, and that is what executes. Only a plan rejected outright executes nothing.
5. Rejecting the plan, with a reason, ends every open item in the same act, recorded on each item as `expired` with `BundleEnded`; decided items keep their verdicts, released ones stand.
6. Membership has one truth, the plan's record, so the member's head records no size.
7. `learning.bundle_tally`, per recommender, built from each plan's `diff`. A rejected plan counts only as rejected outright, so a wrong approach is not also counted as wrong steps.
8. No legacy path: a bundle admitted under 0.3 is refused if anything tries to grow or re-admit it; drain such bundles before upgrading.

## Why

- A plan's items are often commands that only make sense together. An approval of one command is a decision about the future, not an effect; running it at once would act on a plan nobody had approved. A report's lines are the opposite: each pays out alone. Only the bundle knows which it is, so it declares it.
- The plan reuses what an occurrence already has: eligibility, showings, deadlines, policy steps, the settlement notice, the tally. Hiding it behind a bundle desk keeps the reuse and removes the verbs that make no sense on it, which the first build blocked one by one with runtime refusals.
- The plan's list is the only thing that says which items the bundle holds. An admission checks against it under the plan's lock, a drop is refused once an item exists, and I9 checks it. No count on a member can disagree with it.
- Releasing the plan when it is final, under its lock, after re-checking its items, makes "exactly once, never before an item it depends on has been decided" a property of the library instead of each application's follower.
- A revision is recorded on the plan, so the record keeps what the recommender proposed beside what was executed: an added item is a miss, a corrected or removed one a wrong step, a rejected plan a wrong approach. `diff` reads committed state without locks, so measuring never delays a verdict.

## History

The first build of this ADR gave every bundle a composition: an ordinary occurrence at a `composition_point`, grown by `add_member` with a `grown` entry and approved by `close_bundle`, with the application's follower starting the follow-on through `recommend_once` once `is_complete` held. Its first form derived a correction at the close, so a policy that proceeded on its own released the list as proposed and left out what was added; the `grown` entry fixed that. An independent review on 2026-11-29 then kept the centre and found the edges wrong: the composition was an occurrence in a costume, blocked verb by verb behind a `composes` flag; membership had two truths (the `grown` entries and each member's size); removing an item was invisible at the bundle level; the bundle could not be rejected as a whole; the composition's tool ran at the close, possibly before its members settled; an item that never arrived could never end; `diff` locked every member it read; additions only appended. The owner settled the eight decisions above, and this design replaces that build.

## Alternatives

- **Keep the composition as a plain occurrence at a declared point.** It needs no new desk type, but every verb that makes no sense on it needs a refusal, and the follow-on stays the application's.
- **Size on each member's head.** It keeps the port unchanged, but two truths about membership can disagree, and nothing cross-checks them.
- **A remove edit beside rejection.** Two acts would mean the same thing, and the reason would live on the plan instead of the item's own record.
- **A separate seal or follow-on record.** It needs its own notice, delivery and set-aside rules in every store; the plan's own release already has them.
- **Ending open items asynchronously after a rejection.** The record would show a rejected plan with items still waiting for verdicts that can no longer matter.
- **Keeping 0.3 bundles completing by size.** It keeps a second completion rule alive for bundles nobody uses yet.

## Interface choices

- `DropItem` instead of `Drop`, which `decisions.Handling` already names; `ApprovePlan` and `RejectPlan(reason)` instead of `Approve` and `Reject`, which `vocabulary.Verdict` already names.
- `propose(plans, tx, key:, items: List(#(Item, Proposal(o))))` takes the plan's proposal from the first item's, as `recommend_bundle` did, so each item keeps its own signals.
- A refused plan release ends the plan `refused` whoever triggered it, a close or the follower, since the release may come after the validator has left.
- The tally counts a plan as approved only once it is released, when its items can no longer change.

## What changes for consumers

- `decisions` 0.4.0 (breaking). Declare the bundle and build a plan desk or a bundle desk; propose through it; revise and close on a plan card; wire `follower(desk)` to the settlements of the plan's point and the items' points, and `plan_waker(desk)` to the plan's wake-ups. `composition_point`, `Composition`, `compose`, `recommend_bundle`, `recommend_composition`, `add_member`, `close_bundle`, `members`, `Members`, `is_complete`, `change`, `composition_key`, `bundle_lock` and `bundle_lock_prefix` are gone. `entry.Event` gains `Revised` (kind `revised`), `ExpiryCause` gains `BundleEnded`, `store.Port` gains `entries`, `Refusal` gains `ItemsOfAPlan` and loses `BundleComposition`, `BundleFault` gains `NoPlan`, `Arrived`, `NotEditable`, `NotAMember` and `PredatesPlans` and loses `SizeDiffers`, `NoComposition`, `NotAComposition` and `PredatesCompositions`. Drain 0.3 bundles first.
- `decisions_otp` implements `entries` and adds `runtime.plan(desk)`, which wires a plan's point (its waker and the library's follower), and `runtime.member(desk, of: bundle)`, which wires an item or member point to the same follower. `decisions_postgres` implements `entries` and adds migration 3; apply it, and upgrade every node, before the first plan is proposed.

## Evidence

- `test/uc21_plan_test.gleam` and `test/uc22_bundle_desk_test.gleam`, the PRD's five worked examples and the three-plan tally; `decisions/conformance` (entries reads a record as committed; a plan desk releases once; a bundle desk releases once); `decisions/testing` (I9); the shared stress scenario on bundles in `decisions_otp/stress`, run against the OTP store and PostgreSQL; `integrations/decisions_otp/test/bundle_lock_test.gleam`; `integrations/decisions_postgres/test/decisions_postgres/bundle_test.gleam`; `examples/usage/src/decisions_usage/bundle.gleam`; `issues/bundles/PRD.md`.
