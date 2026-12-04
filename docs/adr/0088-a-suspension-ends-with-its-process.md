# A suspension ends with the process that made it, and carrying a run is internal

<a id="adr-0088"></a>

Recorded on 2026-12-03. Supersedes [ADR-0085](0085-a-killed-model-keeps-what-it-received.md#adr-0085)'s public `model.carried`, and keeps its rule that a model killed in its own process keeps what an observed model received.

## Decision

- **A reporting model's suspension of the runs around it is kept under the process that made it, and one whose process is dead is ignored.** On the BEAM each open run's cell holds, per suspending process, how many reporting models in that process are running; a read is not counted while a live process holds one. A process killed between suspending and resuming leaves nothing to release: once it is dead, the runs around it count again.
- **Carrying the runs under way to another process is internal**: `decisions/internal/carried`, used by `decisions_otp`'s isolated child. It depends on the open runs' state in the calling process, holds only while they last, and is built once per child, so it is not an application's tool.
- **A read made after a killed child is gone counts as any read made then.** A tool process the child started may outlive the kill and read through the run's sources before the run ends; the run around it is observing, the reporting model that suspended it is gone, and the read is counted, as a straggler tool's read is after a reporting model returns. A read after the run ended falls through unrecorded (ADR-0082).
- **On JavaScript there is one process and no kill**: a suspension is a count on the cell, and `run` always resumes it, since the model's raise is caught first.

## Why

- ADR-0085 kept one suspension count in the shared cell, raised by the child through the carried runs and lowered when the reporting model ended. A child killed while a reporting model ran in it never lowered it, so every later direct read by the observed model around it was silently dropped: an observed model that ran `isolated.model(agent)`, saw it killed at its deadline and then read the ledger recorded no read.
- Keying the suspension by its process removes the case with no release step that a kill could skip. Releasing it from the caller after a kill was rejected: it is a step to forget, in every runtime that kills.
- `model.carried` broke if called twice or after its run ended, and nothing but the isolated runtime needs it; a public function whose misuse corrupts a record does not belong in the API.

## Alternatives

- **The caller lowers the child's suspensions after a kill.** Rejected: a release step every killing runtime must remember.
- **Drop a read pushed after the suspending process died, from whichever process.** Rejected: it cannot tell the caller's own later read from a straggler's, which is the regression.
- **Keep `model.carried` public with documented rules.** Rejected: the rules are the open runs' private state.

## Consequences

- An observed model that runs an isolated reporting model killed at its deadline counts its own later reads.
- `decisions_otp` imports a core internal module, so it moves with the core's minor version, as it already does.

## What changes for consumers

- `decisions` 0.5: `model.carried` is removed from the public API (it was added in 0.5 and never released). `decisions_otp` 0.5: an observed model around a killed isolated reporting model keeps counting.
