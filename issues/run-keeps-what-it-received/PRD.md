# A model run keeps what it received

Status: in-progress

AI-assisted contribution.

## The need

The record of each decision is the data a system learns from. A study of
the record found three places where it loses what a model run received.

- **A failed run keeps no reads.** `model.run` returned the failure and
  dropped the reads observed before it, and `record_failure` stored only
  the failure and its evidence. Nobody could tell from the record what a
  failed attempt had read.
- **Reads lose repeats.** The reads on a recommendation were deduplicated,
  so the record could not say that a read was made twice.
- **A cascade stage that abstains leaves no trace.** When an early stage
  abstained and a later one answered, the record did not show that the
  early stage ran or what it read.

An application also needs to know which reads a point makes, to decide
which reads to fetch before its model runs.

## The model

ADR 0079 records the decisions and the alternatives. In short: a failure
is one record of its cause, its evidence and the reads the model received
before it, and the failed attempt stores it whole; reads are kept as
received; a cascade runs models and puts its abstaining stages in the
explanation (`Cascaded`, `Abstention`); and `learning.read_tally` counts
reads per name by how each occurrence was judged.

## Out of scope

Per-turn cost, latency and tokens (the agent runtime's), shadow
recommendations, blind verdicts, per-item signals, item-level replay
scores, and the verdict path of bundles.
