# A model run keeps what it received

Status: in-progress
Category: enhancement

AI-assisted contribution.

Build ADR 0079 in the core: `Failure.WithReads`, `model.with_reads` and `model.reads_of`; `run`, `over_reporting` and `cascade` keep the reads of a failure; `AttemptFailed` and `Attempt` gain `reads` (decoded empty from older records); reads keep repeats and order, the card shows a read once and drift flags it once; `Cascaded` and `Abstention` in the explanation; the export reads abstaining stages; `learning.read_tally`. Tests in `test/what_a_run_received_test.gleam` and a compiled example in `examples/usage`. Done when the full gate passes and the owner has reviewed the pull request.

## Comments

AI-assisted contribution. 2026-12-03, after the owner's review: the failure became one record, `model.Failure(cause, evidence, reads)` over `model.Cause`, in place of the `WithEvidence` and `WithReads` wrappers; `model.cascade` takes models, so a reporting stage that reports no reads has none and abstention is only a decline without evidence; `Cascaded(first, rest, answer)` always names an abstention; `learning.times` replaces `ReadTally.times`; an abstention's reason is cut to `model.max_reason_bytes`; the design states that reads are unbounded and where a cascade's replay is not exact; `decisions_otp` tests that reads survive `isolated.model`. The work ships in the one 0.4 release.
