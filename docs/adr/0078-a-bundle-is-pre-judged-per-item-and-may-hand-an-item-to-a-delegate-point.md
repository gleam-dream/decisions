# A bundle is pre-judged per item and may hand an item to a delegate point

<a id="adr-0078"></a>

Recorded on 2026-11-30. Builds on [ADR-0077](0077-a-bundle-is-one-occurrence-whose-output-is-an-ordered-list-of-named-commands.md#adr-0077), whose one-occurrence model, item reasons and re-ask it keeps.

## Decision

- **Policies at two levels.** On a bundle point, an **item policy** pre-judges each command from its own facts before anyone looks, and the point's ordinary policy, the **bundle policy**, answers over the whole list and its judgments. A person judges what the item policy left to them, may override any pre-judgment, and may hand an item to a **delegate point**, where someone else judges that one item alone. The bundle policy applies on top of every judgment, so approving the last item that needed a person can release the bundle.
- **The item policy** is its own value, `decisions/item_policy.ItemPolicy`: a version, rules over facts of one command (`When(condition, then)`, sharing `policy.Condition`), and an answer when no rule holds. Its answers are `PreApprove`, `PreDeny(reason)`, `NeedsOperator` and `HandTo(point)`, so nothing an item cannot mean (an eligibility, a sample, a hold, a later step) can be written. Item facts are declared on the point with `decisions.item_fact(point, key, from: fn(o) -> a)` over one command; the desk reads the current item policy through an `under`-style reader (`decisions.item_policy(desk, under:)`) and refuses one that reads an undeclared item fact. A condition unknown on an item gives `NeedsOperator`, so what is unknown is never pre-approved.
- **The pre-judgments are on the record.** At admission the bundle's `policy_applied` entry carries, beside the bundle policy's answer, each item's pre-judgment and the item policy's version. The fold reads them from there; nothing recomputes them later.
- **The bundle policy reads list facts and judgment counts.** Its list facts are the application's (`decisions.fact` over the bundle), computed over the list as it would be released: a pre-denied item that nobody kept is not in it. Beside them the library declares on every bundle point seven number facts counted from the record: `pending` (items still needing a person), `pre_approved`, `approved_by_person`, `pre_denied`, `denied_by_person`, `handed_over` and `overridden`. An application fact of the same name is refused by `publishable`.
- **A bundle with an unjudged item never proceeds.** While `pending` is above zero a proceeding answer asks the policy's default instead, as an unknown condition does, so an item that needed a person is never released without one. A list that would be empty because every item was denied is never released either: a proceeding answer on it rejects the occurrence by the policy, since a bundle is never empty.
- **`Deny` is absolute.** `policy.Outcome` gains `Deny(reason)` for every point. As a first answer, at admission or on a consulted point's answer, it rejects the occurrence by the policy: no card, nothing released. When a person's act would leave a list the policy denies, the verb refuses it with `PolicyDenies(reason)`, writes nothing in its transaction, and the refusal is kept as a `verdict_refused` entry through `record_refusal`; only a new policy version lifts it. When a delegate's return leaves a denied list, nobody's act can be refused, so the bundle waits for the policy's default set, whose every act on that list is refused until it changes or rejects it.
- **The operator judges every item that needs a person, explicitly.** The operator's act is one `bundle.Judgment(o)`, built from the card's list: `keep`, `change` (with a reason), `remove` (with a reason), `add` at a place (with a reason), `move`, and `hand_over(item, to: point)`, and approved or rejected as a whole. An item the item policy left to a person and the judgment does not name is refused `ItemUnjudged(item)`; an item the item policy pre-judged and the judgment does not name stands as pre-judged. Every override of a pre-judgment needs a reason, keeping a pre-denied item included (`ReasonMissing(item)`), on top of ADR 0077's reason for every corrected, removed or added item. `decisions.preview(card, judgment)` is pure: it says what submitting would do (release, wait for whom, refused by a deny, or which items are still unjudged), and nothing is recorded before the submit.
- **Hand-over follows the consult pattern.** A hand-over, by the operator's act or by the item policy's `HandTo` at admission, recommends an ordinary occurrence at the delegate point through the bundle desk's `handing_over` handler, in the same transaction. Its output is the one command; its parent is the bundle (`ParentOccurrence`); its context is the bundle recommendation's manifest whole, because the context is the decision's and which part of it led to which command cannot be told, plus `Ref("occurrence", <bundle>, <seq>)`, an immutable reference to the bundle's record at the hand-over, so the delegate's card shows the other commands as the model recommended them, read-only, and not the operator's judgments. The delegate judges with the ordinary verbs, under the delegate point's own policy, eligibility and deadline.
- **The operator judges in parallel with the delegate.** While an item is out, the bundle still waits for whoever the bundle policy asked: the operators open it, the card shows each item that is out as with its delegate point, and their act judges every other item; judging an item that is out is refused `ItemHandedOver(item)`. Their act is recorded, and the bundle then waits for the returns: `open` refuses it `NotAwaiting`, as it does an occurrence waiting for a consulted point. An operator may hand several items to different points in one act.
- **The return.** When the delegate occurrence settles, the delegate desk's `returning` handler runs in the same transaction, and the application calls `decisions.returned` on the bundle desk: a release returns the item approved or corrected, a rejection returns it rejected, and an expiry, a withdrawal or a refusal returns it unjudged with that cause. The bundle records one `returned` entry: an approval keeps the item, a correction replaces it, a rejection removes it, each with the delegate's reason, and an unjudged return leaves the item needing a person. A second return for the same item, or one from another point, is refused `NotHandedOver`. Once every handed-over item has returned, the bundle policy is asked again on the list as it now stands: a proceeding answer releases it, an asking answer waits for that set, and a deny waits for the default set. No approval given before a return counts after it, because nobody approved the list the delegate changed: a policy that asks the operators again sends the bundle back to them after the delegate.
- **A bundle that settles first recalls its delegates.** When a bundle with an open hand-over is rejected, expires or is superseded, the bundle desk's recall handler runs in the same transaction and the application calls `decisions.recall` on the delegate desk, which expires the delegate occurrence with the cause `Recalled`; a recalled delegate returns nothing, and a late return is refused.
- **Two new entry kinds.** `handed_over` is the operator's act when it hands something over: who, the showing and the sets they held, the list as it stands after their judgments (handed-over items as they were), each item's judgment and the reasons, and where each item went. `returned` is a delegate's result: the point, the item, the result and the list as it then stands. Each carries the standing list as the point's output, so an entry stays typed by the occurrence's output and the fold reads the standing list from it. A `handed_over` entry is not a verdict: the tally, the verdict readers and replay never read it as one. PostgreSQL migration 3 widens `decisions_entries_kind` to the twenty kinds, rewriting no row; statuses are unchanged, and a bundle waiting for returns has the head status `recommended`.
- **Measurement.** `learning.bundle_tally` counts an item that only a policy approved as **unverified**, not kept, and takes the recommender's precision and recall over the items a person judged; a sampled review after release turns an unverified item into a judged one. `learning.policy_tally` counts per item-policy version the pre-judgments a person upheld and overrode, as too permissive (pre-approved, later changed or removed) and too strict (pre-denied, kept), and per bundle-policy version the verdicts a deny refused. `learning.escalations` counts per delegate point the items handed over and how each returned: approved, corrected, rejected or unjudged by cause.

## The owner's decisions

Settled with the owner on 2026-11-29 and 2026-11-30; `issues/bundle-policies/PRD.md` keeps them with their rejected options.

1. A handed-over item is judged at a delegate occurrence, after the consult pattern, not inside the bundle's record.
2. The item policy is its own type sharing `Condition`, with `PreApprove`, `PreDeny`, `NeedsOperator`, `HandTo`.
3. The bundle policy reads the application's list facts and fixed judgment-count facts the library declares.
4. `Deny` is absolute: a first answer rejects, a person's act that a deny forbids is refused.
5. Every item that needs a person is judged explicitly; the preview is pure.
6. Every override of a pre-judgment needs a reason.
7. A return goes straight to the bundle policy; operator confirmation, when wanted, is written in the policy.
8. There is no per-item context; the delegate gets the decision's whole manifest.
9. The delegate sees the other commands as recommended, read-only, not the operator's judgments.
10. Items only a policy approved count apart as unverified.
11. A delegate that settles without a verdict returns the item unjudged; a bundle that settles first recalls its delegates.
12. It ships in one pull request with core 0.5.0, decisions_otp 0.5.0 and decisions_postgres 0.6.0.
13. The hand-over and the return are two new entry kinds, with PostgreSQL migration 3.
14. While an item is out, the operator judges the rest in parallel.

## Why

- Pre-judging per item and judging per bundle are different questions over different facts: a command's own facts decide whether it is routine, and the list decides whether the commands belong together. One policy over both would mix the two vocabularies.
- An item policy that cannot hold an eligibility, a sample or a hold cannot be published meaning something it cannot do.
- The delegate's judgment is an ordinary verdict on an ordinary occurrence, so it has every guarantee the library proves (a card, eligibility, a deadline, one settlement, replay) and the delegate's accuracy is the ordinary tally of the delegate point. The consult pattern already links two occurrences by a request and one answer in one transaction.
- The operator and the delegate judge disjoint items, each in one atomic act, so the operator's part never waits on the delegate (owner's ruling 14); the re-ask after the last return, with no earlier approval counting, keeps the release on a list somebody, person or policy, accepted as it stands.
- A deny that a person could pass would make "it cannot contain X" mean "unless someone insists"; a refused attempt is still on the record, so a rule that is too strict shows.
- Counting policy-only items as kept would let a policy that agrees with the model raise the model's score with no person checking.

## Alternatives

- **Nobody judges the bundle while an item is out.** Rejected by the owner: an item policy that hands an item over at admission would hold up the operator's part until the delegate returns.

- **Hand-over inside the bundle's record** (an item card, per-item eligibility and deadlines on one occurrence). Rejected: a new card kind, new states and per-item time rules to prove in every store, for what an ordinary occurrence already is.
- **Reusing `policy.Policy` for items.** Rejected: an `Ask`'s eligibility, a sample, a hold and later steps mean nothing for an item and could only be refused or ignored.
- **Application fact functions over each item's state.** Not now: the fixed counts express every rule asked for and stay visible in the policy data; such a function can be added later without breaking anything.
- **A deny a senior can pass.** Rejected: a hard rule would become a soft one.
- **Approving the bundle keeps unjudged items.** Rejected: the record could not tell a judged item from one waved through.
- **Per-item context.** Rejected by the owner: the context is the decision's.
- **Reusing `decided` and `informed` for the hand-over and the return.** Rejected: a `decided` entry that decides nothing and an `informed` entry that carries a command would need special cases in every reader.

## What changes for consumers

- `policy.Outcome` gains `Deny(reason)`; code that matches every outcome adds a branch, and the policy JSON has a new tag.
- `decide_bundle` takes a `bundle.Judgment(o)` in place of the final list and the reasons; `reject_bundle` and `review_bundle` are unchanged.
- `Refusal` gains `PolicyDenies`, `ItemUnjudged`, `ItemHandedOver` and `NotHandedOver`; `Event` gains `HandedOver` and `Returned`; `ExpiryCause` gains `Recalled`; the `policy_applied` entry gains the item pre-judgments and the item policy's version, decoded as none when absent.
- `learning.bundle_tally` counts policy-only items as unverified, so precision and recall over lists a policy released change.
- PostgreSQL needs migration 3 before the new core writes either new kind. decisions_otp 0.5.0 and decisions_postgres 0.6.0 accept core 0.5.
