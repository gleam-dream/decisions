# Bundles that grow, shrink and change

Status: built on claude/bundle-grows-654924, awaiting review

AI-assisted contribution.

## The need

One recommendation often proposes several separable items: the lines of an
expense report, the commands of a plan, the entities found in a document. Each
item must be judged, released and measured on its own, and the set as a whole
is judged too. A person may:

- approve, correct or reject each item;
- add an item the recommender missed, at a place in the order;
- remove an item, or move one;
- approve the whole set, or reject it outright because the approach is wrong.

The record must let an application measure what the recommender got wrong:
items it proposed that were wrong (corrected or removed), items it missed
(added), and a whole proposal that was wrong (rejected outright). Whatever
follows the set, such as running a plan or paying out a report, must happen
exactly once, when the set is final, and never before an item it depends on
has settled.

Removing an item and adding one are feedback on the recommendation, so they
belong on the record, not only in the application.

## Where 0.4.0 stands (PR gleam-dream/decisions#42)

The branch gives every bundle a composition, an occurrence whose output is
the ordered item list. A validator adds a member with `add_member`, which
appends `grown` to the composition; `close_bundle` approves the composition;
the bundle is complete when the composition and every member have settled;
the application's follower starts the follow-on with `recommend_once`.

An independent review (2026-11-29) kept the shape, the composition built on
the occurrence's machinery, and found it wrong at the edges:

1. The composition is an ordinary occurrence in a costume. Its gated tool,
   `decide`, `Correct`, ordinary admission and plain desks are blocked one by
   one with runtime refusals and a `composes` flag in about seven verbs.
2. Membership has two sources of truth: the composition's `grown` entries and
   the size recorded on each member. Nothing cross-checks them.
3. Removing an item is invisible at the bundle level, so a bundle whose every
   item was rejected reads as agreed with.
4. The bundle cannot be rejected as a whole.
5. The composition's tool runs at the close, possibly before members settle.
6. A listed item that never arrives can never end, so the bundle never
   completes.
7. `diff` locks every member it reads.
8. Additions only append, and the order is a list, not a schedule.

This feature replaces the edges and keeps the centre.

## The model

**A bundle is declared, as a point is.** `decisions.bundle(name)` declares
what reviewers may change (add, remove, move) and the verdicts on the whole
(approve, reject). `decisions.bundle_desk(bundle, members:, drives:, under:,
over:)` binds it to the member points, the plan's gated tool, the plan's
policy and a port. The plan's occurrence is behind the opaque `BundleDesk`:
no `Desk(Composition)` exists, so the verbs that make no sense on it cannot
be called.

**The plan's list is the only truth about membership.** Its record holds the
proposed list and every edit (an item added at a place, removed, or moved),
each by a named validator. A member is admitted only while the plan lists
its item. Removing an item that never arrived ends it.

**The bundle's effect is the plan's release, once.** Closing approves or
rejects the plan. An approved plan waits, `accepted`, until every listed item
has settled, then releases once with the final ordered list. The library
provides the follower that finishes a bundle; the application wires it to the
member points. A rejected plan ends its open items in the same act.

**Items keep their own lifecycle, and the bundle says when their effects
run.** Each item has its point's policy and verdicts. The declaration says
which of two modes the bundle uses:

- `items_run(WithThePlan)`: an item's approval or correction records a future
  action, as data. Nothing takes effect until the plan as a whole is
  approved; then the plan's release carries the final, corrected items, in
  order, and is the only effect. The item points have no gated tool. The
  items are of one point, because the plan's tool receives one output type.
- `items_run(Individually)`: each item is released through its own point's
  tool when it is accepted, as an expense line is paid; the plan's release
  follows once every item has settled. The items may span points.

Decision 2 (owner, 2026-11-29): the bundle declares it. Approvals in a plan
are commands, data that define future actions; only the bundle approved as a
whole, or as corrected, takes effect. Decision 3 follows: the mode is
declared, so the bundle is a declared value, an opaque `BundleDesk`.

**Reviewers change the plan with one act per meaning.** Rejecting an item
removes it from the final plan, with its reason on the item's own record.
The plan's edits cover only what has no item record: `Add(item, at:)` and
`Move(item, at:)`, a place named by another item (`Before(x)`, `After(x)`,
`AtEnd`), and `Drop(item)` for an item that never arrived. Nothing executes
before the final verdict on the plan. That verdict approves the plan as it
stands, the original or the modified one, and the plan's one release carries
exactly what was approved: the original plan, or the plan with commands
corrected, added, removed or moved. Only a plan rejected outright executes
nothing. The record keeps what the recommender proposed beside what was
executed, and the system learns from the difference (decision 4, owner,
2026-11-29).

**Rejecting the plan ends what is still open.** The rejection, with its
reason, ends every open item in the same act: each records `expired` with the
cause `BundleEnded`. Items already decided keep their verdicts; nothing
more runs and the plan is never released. When items run individually, items
already released stand: the library does not undo an effect. The tally counts
the proposal as rejected outright, apart from the item verdicts. The
rejection takes the plan's lock and then each open item's, in id order
(decision 5, owner, 2026-11-29).

**A member names its bundle by key alone.** The plan's record is the only
truth about membership, so no head records a size: `vocabulary.Bundle` is
the key. PostgreSQL migration 3 relaxes the head's bundle check so a new row
writes no size; rows written by 0.3 keep theirs, and no column is dropped, so
a 0.3 node keeps writing during a rolling deploy (decision 6, follows from
the model).

**Measurement is first-class.** `diff` reads committed state without locks.
A bundle tally counts proposed, kept, corrected, removed and added items and
whole rejections, so precision, recall and "the approach was wrong" are each
measured.

**What is learned.** `learning.bundle_tally` counts, per recommender, from
each plan's `diff`: plans proposed, approved as proposed, approved as
modified, rejected outright; and, in approved plans only, items proposed,
kept, corrected, removed and added. Precision (proposed items kept unchanged)
and recall (final items the recommender proposed) are functions over the
counts. A rejected plan counts only as rejected outright, so a wrong approach
is not also counted as wrong steps (decision 7, owner, 2026-11-29).

**No legacy path.** Nobody uses 0.3 bundles yet. A bundle admitted under 0.3
has no plan: its members stay ordinary occurrences, nothing completes it, and
admitting anything more to it is refused (`PredatesPlans`). The
migration guide says to drain such bundles before upgrading (decision 8,
owner, 2026-11-29).

## Interface

Declaring, in `decisions`:

```gleam
// What the plan as a whole may undergo; every edit is allowed by default.
let plan =
  decisions.bundle_point("deploy.plan")
  |> decisions.editable([Adding, Moving, Dropping])
  |> decisions.bundle_valid_for(duration.hours(4))

// Items run with the plan: the item point has no gated tool, and the
// plan's tool receives the final items, typed and in order.
let plans: BundleDesk(List(#(Item, Command)), Tx) =
  decisions.plan_desk(plan,
    items: decisions.point("deploy.command", command_codec),
    items_under: fn(_) { Ok(command_policy) },
    drives: fn(_) { run_plan },     // Gated(List(#(Item, Command)), Tx)
    under: fn(_) { Ok(plan_policy) },
    over: port)

// Items run individually, at one or several points; the plan's tool
// receives the final item list once every item has settled.
let reports: BundleDesk(List(Item), Tx) =
  decisions.bundle_desk(report,
    members: [decisions.member_point(lines), decisions.member_point(receipts)],
    drives: fn(_) { pay_report },   // Gated(List(Item), Tx)
    under: fn(_) { Ok(report_policy) },
    over: port)
```

Verbs on a `BundleDesk(payload, tx)`:

| Verb                                                                               | Does                                                                                                             |
| ---------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `propose(plans, tx, key:, proposal:, items:)`                                      | Admits the plan and every item of a plan desk, one transaction                                                   |
| `propose_bundle(reports, tx, key:, proposal:, items:)`                             | Admits the plan of a bundle desk; `recommend_member` admits each member at its point, refused unless listed      |
| `items_of(plans)`                                                                  | The item `Desk(o, tx)`: `open` and `decide` items as any occurrence                                              |
| `open_plan`, `resume_plan`                                                         | A `PlanCard`, a showing of the plan to a validator                                                               |
| `revise(desk, tx, card, Add(item, at:, output:) \| Move(item, at:) \| Drop(item))` | Changes the plan; refused unless the declaration allows the edit                                                 |
| `close(desk, tx, card, Approve \| Reject(reason))`                                 | The plan's verdict; a rejection ends every open item                                                             |
| `finish(desk, tx, key:)` and `follower(desk)`                                      | Releases an accepted plan once every item is decided; safe to repeat; the follower is wired to the member points |
| `read_bundle(desk, tx, key:)`                                                      | The plan, its items and their changes, read committed, without a lock                                            |

Statuses. A plan follows the occurrence lifecycle: `awaiting` while it is
reviewed and may be revised, `accepted` once approved (by `close` or its
policy) until its items are decided, `released` once, `rejected`, or
`expired`. In a plan desk an item's approval ends it `accepted`, a future
action; the plan's release marks each kept item `released` under the plan's
release key, and a rejected or expired plan ends each item `expired` with the
cause `BundleEnded`.

Locks. The plan's key first, then items in ascending id order. No verb takes
an item's lock before the plan's. Deciding an item takes only the item's.

Records. `revised` (an entry kind) holds the plan's standing list after an
add, a move or a drop, and who made it. The port gains `entries(tx, id)`, a
committed read of a record without a lock, which `read_bundle` and `diff`
use; the conformance suite checks it in every store.

## Worked examples

1. **A plan that grows and shrinks.** The model proposes `deploy-9` =
   [migrate, build, deploy]. A person corrects `build` to `build --release`,
   removes `deploy`, adds `smoke` after `build`, and approves the plan. The
   plan's tool receives [migrate, build --release, smoke] once, after `smoke`
   settles. The tally counts one kept, one corrected, one removed and one
   added item.
2. **An expense report.** Each line pays out when it is approved; the
   report's payout runs once, after every line has settled.
3. **A bundle across two points.** A reply and a ticket to open, each at its
   own point and under its own policy, are one bundle.
4. **A plan rejected outright.** The person rejects `deploy-10` with the
   reason "wrong approach". Its open items end, nothing more runs, and the
   tally counts one rejected proposal.
5. **An item that never arrives.** The worker admitting one item of a
   bundle across points fails for good. A person removes the item, and the
   bundle completes.

## Decisions

| #   | Decision                                                                                          | State                                       |
| --- | ------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| 1   | Is the bundle's follow-on the plan's own release, run once by the library when the plan is final? | Settled 2026-11-29: yes                     |
| 2   | Do an item's effects run when it is released, or only with the plan?                              | Settled 2026-11-29: the bundle declares it  |
| 3   | Is the bundle a declared, opaque `BundleDesk`, with its edits and verdicts as data?               | Settled 2026-11-29: yes, follows from 2     |
| 4   | What are the edits: add at a place, remove, move? Is removing an item the same as rejecting it?   | Settled 2026-11-29: one act per meaning     |
| 5   | What does rejecting the plan do to items still open, and to items already released?               | Settled 2026-11-29: ends them, on record    |
| 6   | Does the size leave members' heads (a PostgreSQL migration), now that the plan is the truth?      | Settled: follows from the single truth      |
| 7   | What does the bundle tally count, and where does it live?                                         | Settled 2026-11-29: `learning`, from `diff` |
| 8   | Do bundles admitted by 0.3 keep their completion rule, or are they refused?                       | Settled 2026-11-29: refused, no legacy path |

## What done looks like

- The five worked examples are tests over the in-memory store, and the
  conformance suite and the shared stress suite run them against the OTP
  store and PostgreSQL.
- No verb that makes no sense on a plan can be called on one: it does not
  compile, or the declaration refuses it as data.
- Membership has one truth, and I9 checks it.
- A fresh independent review finds no defect the design admits.
- ADR 0077 records the decisions; the design layer, the README, the usage
  example and the migration guide show the final interface.
