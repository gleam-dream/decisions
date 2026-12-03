# Learning reads a bundle item by item: a candidate's item score, and the item supervision in the export

<a id="adr-0080"></a>

Recorded on 2026-12-03. Builds on [ADR-0077](0077-a-bundle-is-one-occurrence-whose-output-is-an-ordered-list-of-named-commands.md#adr-0077) and [ADR-0078](0078-a-bundle-is-pre-judged-per-item-and-may-hand-an-item-to-a-delegate-point.md#adr-0078), whose bundle tally and item judgments it reads, and keeps [ADR-0024](0024-the-tally-and-the-replay-judge-by-one-rule.md#adr-0024)'s rule that replay and the tally judge the same occurrences.

## Decision

- **`learning.bundle_replay(examples, candidate)`** runs a candidate on the examples of a bundle point, as `replay` does, and returns `BundleReplay(tally: BundleTally, unanswered:)`. Each list the candidate answers is counted by the rules of `BundleTally`, in the one private function `bundle_tally` now uses for the recorded recommendation: the same final list (the standing output changed by each review), the same `bundle.diff`, and the same set of items a person judged. An item of the candidate's list that no person judged counts as unverified, as does one that nobody saw on a bundle an item policy pre-judged. An item the final list holds and the candidate missed counts as added when a person added it or judged it; when the recommendation held it and no person judged it, it counts as unverified, so a candidate is neither credited nor marked down for what nobody checked. For the recorded recommendation every added item is one a person added, so its tally is unchanged. A proposal rejected or denied counts as the record says, whatever the candidate answered, and an unanswered example counts nowhere, not even in `proposed`. So `bundle_precision` and `bundle_recall` of the candidate compare with the recorded ones over the same examples, and a candidate that repeats every recorded recommendation scores exactly the sum of the recorded tallies over all recommenders.
- **`learning.answer(example, candidate)`** returns the candidate's recommendation on one example, run through `model.run` with the example's recorded context and reads as its whole world, or the failure. `replay`, `replay_one`, `bundle_replay` and `candidate_under` run the candidate through it, so an application that scores a candidate by its own metric uses the same world without restating it.
- **The export carries the item supervision.** `learning.example_to_json` adds, after the existing members, `item_policy_version` and `pre_judgments` (the item policy's answer per item at admission), `items` (where each item stands, from `occurrence.item_states`, written only on a bundle an item policy pre-judged, since without one a verdict judges the whole list and the states would hold only the items it named), `item_reasons` (every reason given for one item, with who gave it, from `occurrence.item_reasons`), `hand_overs` (each item handed to a delegate point, with the person who handed it, `null` when the item policy did) and `returns` (each delegate's result for an item, in record order). Each member is written only when the record holds some of it. No earlier member changes, so the document stays `decision-example.v1`.

## Why

- The record is meant to be a training set, a test set and an evaluation set. On a bundle point the whole-list replay scores a candidate that gets four of five commands right as it scores one that gets none, and an application could not get item precision and recall for a candidate except by restating the tally's private rules.
- The recorded figure and the candidate figure are comparable only when they are counted by one function. Scoring the candidate's list in the place where the recorded tally scores the recommendation makes that true by construction, not by a second copy of the rules.
- A pipeline that reads only the export lost the per-item supervision the record holds: why a person removed or corrected an item, what the item policy said before anyone looked, and what a delegate decided.
- Writing a member only when there is something in it leaves the document of every point that is not a bundle's, and of a bundle with no item policy whose verdicts named no item, with the same members as before.

## Alternatives

- **A `same`-style scorer parameter on `replay`** (`replay_with(examples, candidate, score: fn(Example(o), o) -> s)`), returning one score per example. It serves any metric, but it adds a type parameter and a merge function per score type, and the common bundle case would still need a public bundle scorer. Rejected: `answer` covers the custom metric with no new type, and `bundle_replay` covers the bundle case in one call.
- **`Replay` gains the candidate's outputs.** Rejected: `Replay` is not generic, so it would gain a type parameter, which breaks every annotation and construction of it, and a replay over many examples would carry every output whether or not the caller wanted them.
- **A public `bundle_score(occurrence, proposed)`.** It scores one list against one occurrence, the function `bundle_tally` now folds. Rejected for now: `bundle_replay([example], candidate)` gives the same figure for one example, and a public scorer would need a public sum as well. It can be exposed later without breaking anything.
- **Item scores inside `Replay`, chosen when the output is a bundle.** Rejected: `replay` is generic over the output and cannot tell a bundle point from another without a second entry point anyway.
- **`decision-example.v2`.** Rejected: nothing a `v1` reader reads changes or disappears, and a version bump would force every pipeline to change for members only bundle points write. A reader that refuses unknown members has to accept them; that is the only reader affected.
- **The new members always written, empty when there is nothing.** Rejected: it would change the document of every non-bundle point, which gains nothing from them.
- **Only the final item states, without pre-judgments, hand-overs and returns.** Rejected: an item handed over twice, or returned unjudged and then judged by the operator, shows only its last state, and the pre-judgment of an item a delegate later judged is lost; both are what a pipeline learning an item policy needs.

## Consequences

- `BundleReplay` scores the candidate's list against what people let through on the recorded list. An item the candidate proposed that nobody saw is unverified, not wrong: on a bundle the policy released or an item policy pre-judged, a candidate's novel item earns neither credit nor blame. Without an item policy, a person's verdict judged every item, so a novel item the final list lacks counts as removed.
- `bundle_replay` has no parallel half like `replay_one` and `merge`, and `decisions_otp/replay` does not spread it. An application that spreads examples over processes runs `bundle_replay` on each share and adds the `BundleTally` values field by field.
- The export's new members are not decoded by the core, as no member of the export is: the document is written for a lake, not read back.

## What changes for consumers

- `decisions` 0.4: `learning.answer`, `learning.bundle_replay`, `learning.BundleReplay`. The export of a bundle gains the members above. Nothing existing changes signature or behaviour; no migration.
