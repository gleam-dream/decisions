# A model run keeps what it received

Status: in-progress
Category: enhancement

AI-assisted contribution.

Build ADR 0079 in the core: `Failure.WithReads`, `model.with_reads` and `model.reads_of`; `run`, `over_reporting` and `cascade` keep the reads of a failure; `AttemptFailed` and `Attempt` gain `reads` (decoded empty from older records); reads keep repeats and order, the card shows a read once and drift flags it once; `Cascaded` and `Abstention` in the explanation; the export reads abstaining stages; `learning.read_tally`. Tests in `test/what_a_run_received_test.gleam` and a compiled example in `examples/usage`. Done when the full gate passes and the owner has reviewed the pull request.
