# Learning reads a bundle item by item

Status: in-progress

AI-assisted contribution.

## The need

The record is meant to be a training set, a test set and an evaluation set.
For a point whose output is a bundle, two things were missing in
`decisions/learning`.

- **Replay scored only the whole list.** `replay` compared the candidate's
  whole list with the one people let through, and `bundle_tally`,
  `bundle_precision` and `bundle_recall` read recorded recommendations
  only. A candidate that got four of five commands right scored as one that
  got none, and an application could not get a candidate's item precision
  and recall without restating the tally's private rules.
- **The export lost the per-item supervision.** `example_to_json` wrote
  verdicts, notes and assessments, but not the item reasons, the item
  policy's pre-judgments, or the hand-overs and the delegates' returns.

## The model

ADR 0080 records the decisions and the alternatives. In short:
`learning.bundle_replay` scores a candidate's lists by the rules
`bundle_tally` uses, in the same function; `learning.answer` returns a
candidate's answer on one example, for a metric of the application's own;
and the export, now `decision-example.v2`, holds the item supervision in
six members every document has, each fact written once.

## Out of scope

Shadow recommendations, blind verdicts, per-item signals from the
recommender, a parallel half of `bundle_replay` in `decisions_otp`, and any
change to the verdict path or the stores.
