# Bundles that grow, shrink and change

Status: built

AI-assisted contribution.

## The need

One recommendation often proposes several commands together: a reply and an
invoice to issue, the steps of a plan, the lines of a report. Each command is
data, a value of the application's union type with its parameters, such as
`Reply(text)`, `NoReply(reason)` or `IssueInvoice(to, amount)`; it describes
an action to be executed later, not an action taken now. A person judges the
proposal:

- keeps or corrects each command;
- removes a command;
- adds a command the recommender missed, at a place in the order;
- moves a command;
- approves the whole list as it then stands, or rejects it outright because
  the approach is wrong.

Nothing executes while the proposal is judged. Once the person's verdict
approves the list, as proposed or as modified, the final list is handed once
to whatever executes it. The decision's job ends at that hand-off. The record
keeps what the recommender proposed beside what was approved, and the system
learns from the difference: commands it got wrong (corrected or removed),
commands it missed (added), and a proposal whose approach was wrong (rejected
outright).

## The model

**A bundle is one occurrence whose output is an ordered list of named
commands, judged by one operator in one atomic verdict** (decisions 9 and 10,
owner, 2026-11-29). Everything an occurrence already has applies to it
unchanged: one card, verdicts given through it (one operator's atomic verdict
may be followed by another approval when the policy, asked again on a changed
list, requires one), the point's policy over facts of the whole list, deadlines, holds, release exactly once, assessments, the tally, replay.

- `decisions.Bundle(o)` is an opaque, ordered list of `#(Item, o)`: every item
  named by a `vocabulary.Item`, no name twice. `decisions.bundle_point(name,
of: codec)` declares a point whose output is a `Bundle(o)`; it allows
  approve, reject and correct. The point's kind is in its type (`Bundled`,
  where `decisions.point` declares an `Ordinary` point), so only the bundle
  verbs give a verdict on it and they accept no other point.
- The operator's judgment is one value: per item, keep, change (with the new
  command and a reason), remove (with a reason), add (with the command, a
  place and a reason) or move (to a place), and a verdict on the whole:
  approve or reject (with a reason). `decide_bundle` turns an approval into
  one ordinary verdict on the occurrence (`Approve` when nothing changed,
  `Correct` to the final list otherwise) and records the per-item reasons
  with it; `reject_bundle` gives `Reject` with optional item reasons. A
  plain `decide` or `review` does not compile on a bundle point, so
  decisions 11 and 12 cannot be skipped; `review_bundle` and
  `reject_reviewed_bundle` are the review counterparts.
- Measurement: `bundle.diff(recommended, final)` says per item kept,
  corrected, removed, added or moved; `learning.bundle_tally` counts, per
  recommender, proposals approved as proposed, approved as modified and
  rejected outright, and, in approved proposals, items proposed, kept,
  corrected, removed, added and moved, with precision and recall over them.

## Worked example

The model proposes `deploy-9` = [migrate, build, deploy]. One operator
corrects `build` to `build --release` ("needs the release flag"), removes
`deploy` ("deploys tomorrow"), adds `smoke` after `build` ("missed the smoke
test") and approves. The record holds the recommendation, one `decided` entry
correcting the output to [migrate, build --release, smoke] with three item
reasons, and one `released` entry; the gated tool receives that list once.
The diff reads migrate kept, build corrected, deploy removed, smoke added.

## Decisions

| #   | Decision                                                             | State                                                                                                                                          |
| --- | -------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | Is the bundle's follow-on the plan's own release?                    | Settled 2026-11-29: yes; the bundle's release is the hand-off                                                                                  |
| 2   | Do an item's effects run when it is released, or only with the plan? | Superseded by 9: nothing runs before the verdict                                                                                               |
| 3   | Is the bundle a declared, opaque value with its rules as data?       | Superseded by 9: it is a point whose output is a `Bundle(o)`                                                                                   |
| 4   | Edits: add at a place, move, remove; one act per meaning             | Kept, as per-item judgments in one verdict                                                                                                     |
| 5   | What does rejecting the whole do to items?                           | Superseded by 10: a rejection is the one verdict; nothing ran                                                                                  |
| 6   | Does the size leave members' heads?                                  | Superseded by 9: there are no members                                                                                                          |
| 7   | What does the bundle tally count, and where does it live?            | Kept: `learning.bundle_tally`, from the item diff                                                                                              |
| 8   | Do bundles admitted by 0.3 keep a completion rule?                   | Kept: no legacy path; the 0.3 member-bundle API is removed                                                                                     |
| 9   | Are commands data, judged before anything executes?                  | Settled 2026-11-29: yes; one union type, items of one point                                                                                    |
| 10  | Who judges?                                                          | Settled 2026-11-29: one operator, items and the whole in one atomic act                                                                        |
| 11  | Is the policy asked again when the list changes?                     | Settled 2026-11-29: yes; on the facts of the final list, recorded as `policy_applied`; the list waits unless the new answer proceeds or is met |
| 12  | Must every change carry a reason?                                    | Settled 2026-11-29: yes; every corrected, removed or added item; a move needs none; a rejection may carry item reasons                         |
| 13  | May a bundle be empty?                                               | Settled 2026-11-29: no; abstaining is a command, a wrong approach is a rejection                                                               |

## What done looks like

- The worked example, a rejection outright, a proposal approved as proposed,
  a move, a policy that reads a fact of the list, and the tally are tests;
  the usage example shows them.
- The member-bundle machinery of 0.2 and 0.3, and everything this branch
  added for plans and compositions, is gone; nothing in the port or the stores
  exists only for bundles. The schema keeps the head's two 0.3 bundle columns
  (and their index) for compatibility, written NULL and never read, with no
  migration.
- A fresh independent review finds no defect the design admits.
- ADR 0077 records the decisions; the design layer, the README and the
  migration guide show the final interface.
