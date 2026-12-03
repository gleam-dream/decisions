# Policies for bundles, and handing an item over

Status: in-progress

AI-assisted contribution.

## The need

A bundle point's output is an ordered list of named commands, judged and
released as one (ADR 0077). Two things are missing.

- **Policies at two levels.** Each command should be pre-judged from its own
  facts: pre-approved, pre-denied, left to a person, or handed to someone
  else. A policy over the whole list should read the items and their
  judgments ("must contain a reply", "cannot contain X", "these two together
  need finance", "everything pre-approved and the total under 500") and
  answer proceed, deny or ask whom. The operator sees each item marked,
  adjusts what they disagree with and judges the rest; the bundle policy
  then applies on top of their judgments, so approving the last item that
  needs a person can release the bundle.
- **Handing one item over.** The operator is responsible for the bundle but
  may hand one item to someone else, who judges only that item, alone, with
  the context the model had. The bundle then goes on.

The learning data must tell apart where the model was wrong, where the
policies were wrong, how much was automated, and what was escalated and how
the delegate judged it.

## The model

- **Item policy** (`ItemPolicy`, its own type sharing `policy.Condition`):
  rules over facts of one command, declared with `item_fact`, answering
  `PreApprove`, `PreDeny(reason)`, `NeedsOperator` or `HandTo(point)`. It has
  its own version, codec and check, and is read by one more reader on the
  bundle desk. The pre-judgments and the item policy's version are recorded
  on the bundle's `policy_applied` entry.
- **Bundle policy**: the point's ordinary `policy.Policy`. It reads the
  application's list facts, computed over the list as it would be released,
  and judgment-count facts the library declares on every bundle point:
  `pending`, `pre_approved`, `approved_by_person`, `pre_denied`,
  `denied_by_person`, `handed_over`, `overridden`.
- **Deny** joins `policy.Outcome` for every point and is absolute. As a first
  answer it rejects the occurrence with no card. After a person's act the
  verb asks the policy on the list it would record, and a deny refuses the
  verdict with `PolicyDenies(reason)`, recorded as `verdict_refused`.
- **The operator's act** is one atomic entry. It must judge every needs-you
  item (keep, change, remove or hand over), or it is refused with
  `ItemUnjudged(item)`. Pre-judged items left untouched stand. Every override
  of a pre-judgment needs a reason, keeping a pre-denied item included. A
  pure `preview(card, judgments)` tells the screen what submitting would do;
  nothing is recorded before the submit.
- **Hand-over** follows the consult and inform pattern. The operator's act
  records "item handed to point P", and an ordinary occurrence is
  recommended at P. Its output is the one command, its manifest the bundle
  recommendation's refs whole (the context is the decision's, not the
  item's), plus `Ref("occurrence", <bundle>, <seq>)` so the card shows the
  other commands as recommended, read-only, without the operator's
  judgments. The delegate judges with the ordinary verbs. The result returns
  as one entry: approve keeps the item, correct replaces it, reject removes
  it, each with the delegate's reason. A second return is refused. The bundle
  policy is then asked again, at the bundle's next wake-up, which the
  return makes due (the return itself only records): proceed releases, ask
  queues that set, deny sends the bundle back to the operator set. A
  delegate occurrence that
  settles without a verdict returns "unjudged (cause)": the item needs the
  operator again. A bundle that settles first withdraws its open delegate
  occurrence.
- **While an item is out** the operators judge the other items in
  parallel; an item that is out is judged only by its delegate. The bundle
  is released only after every return. A bundle with an unjudged item never proceeds, and a list
  every item of which was denied is rejected by the policy. No approval
  given before a return counts after it.
- **Record shape.** The hand-over is a `handed_over` entry and the return a
  `returned` entry, each carrying the list as it then stands.
- **Measurement.** Items only a policy approved count apart as unverified,
  the automation share. Model precision and recall are taken over items a
  person judged, and sampled reviews turn unverified items into judged ones.
  Policy errors: pre-approved items later changed or removed (too
  permissive), pre-denied items kept (too strict), refused attempts against a
  deny. Escalations: handed-over items with the delegate's outcome, and
  lapsed hand-overs.

## Worked example

`order-77` = [`reply`, `invoice` 1200, `followup`]. The item policy
pre-approves `reply`, sends invoices of 1000 or more to `invoice-review`, and
leaves `followup` to the operator. The bundle policy proceeds when `pending`
is 0 and the total is under 2000, and otherwise asks `ops`. Ana keeps
`followup`, and the invoice is handed over. Bo, at `invoice-review`, sees the
invoice, the context and the other recommended commands, and corrects it to
1150 ("contract discount"). The return is recorded, the policy proceeds, and
[`reply`, `invoice` 1150, `followup`] is released once. The tally reads
`reply` unverified, `followup` kept by a person, `invoice` escalated and
corrected.

ADR 0078 records the model in full.

## Decisions

| #   | Decision                                              | State                                                                                                                                            |
| --- | ----------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| 1   | Where is a handed-over item judged?                   | Settled 2026-11-29: a delegate occurrence at a delegate point, after the consult pattern; not inside the bundle's record                         |
| 2   | What is an item policy?                               | Settled 2026-11-29: its own `ItemPolicy` sharing `Condition`; `PreApprove`, `PreDeny`, `NeedsOperator`, `HandTo`                                 |
| 3   | What can the bundle policy read?                      | Settled 2026-11-29: application list facts plus fixed judgment-count facts the library declares                                                  |
| 4   | What does `Deny` do?                                  | Settled 2026-11-29: absolute; a first answer rejects, after a person's act the verdict is refused `PolicyDenies`                                 |
| 5   | Must every needs-you item be judged?                  | Settled 2026-11-29: yes, or `ItemUnjudged`; the preview is a pure function, nothing recorded before submit                                       |
| 6   | Does overriding a pre-judgment need a reason?         | Settled 2026-11-29: yes, keeping a pre-denied item included                                                                                      |
| 7   | What happens when the delegate's result returns?      | Settled 2026-11-29: straight to the bundle policy; deny goes back to the operator set                                                            |
| 8   | Where does an item's context live?                    | Settled 2026-11-29: nowhere per item; the context is the decision's, and the delegate gets the whole manifest                                    |
| 9   | Does the delegate see the rest of the bundle?         | Settled 2026-11-29: the other commands as recommended, read-only; not the operator's judgments                                                   |
| 10  | How does a policy-only item count in the model tally? | Settled 2026-11-29: apart, as unverified; precision over person-judged items                                                                     |
| 11  | What if the delegate never judges?                    | Settled 2026-11-29: the item returns unjudged to the operator; a bundle that settles first withdraws its delegate                                |
| 12  | How does it ship?                                     | Settled 2026-12-03: one PR stacked on #42's branch and shipped with it as one release; core 0.4.0, decisions_otp 0.4.0, decisions_postgres 0.5.0 |
| 13  | New entry kinds with a migration, or reuse existing?  | Settled 2026-11-30: `handed_over` and `returned`, with PostgreSQL migration 4 widening the kind constraint                                       |
| 14  | May the operator judge the rest while an item is out? | Settled 2026-12-01: yes, in parallel; an out item is refused `ItemHandedOver`; after the last return the policy is asked again                   |
| 15  | What does a deny after a return record?               | Settled 2026-12-01 (review round 1): the deny itself, with the default set it sends the bundle to; not an `Ask`                                  |
| 16  | Where is a list a return lets through released?       | Settled 2026-12-03: a return only records; the policy is asked again and the list released at the bundle's next wake-up, due at once             |
| 17  | Who creates and releases the delegate occurrence?     | Settled 2026-12-03: the library (`take`), with no tool at its release; delegate points are declared on the bundle point (`hands_to`)             |
| 18  | What is a bundle that waits for its items?            | Settled 2026-12-03: its own status, `WaitingForReturns`; a store's head keeps it as `recommended`                                                |
| 19  | What does a judgment hold?                            | Settled 2026-12-03: the operator's acts and the showing; the list, the items set aside and the items out come from the record                    |

## What done looks like

- The worked example, an all-automated bundle, a first-answer deny, a refused
  verdict against a deny, an unjudged needs-you item, an override with and
  without a reason, a delegate rejection, a lapsed hand-over, a bundle that
  expires with a delegate open, and the tally are tests, against
  `decisions/memory`, `decisions_otp` and `decisions_postgres`; the usage
  example shows them.
- PostgreSQL migration 4 widens the entry-kind constraint and rewrites no row.
- A fresh independent review of the design and the code finds no defect the
  design admits.
- An ADR records the decisions; the design layer, the README (through snips)
  and the 0.4 migration guide show the final interface; the full gate
  passes with `--require-all`.
