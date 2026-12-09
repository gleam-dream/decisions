# A Fabric run is settled as the try's outcome

<a id="adr-0098"></a>

Recorded on 2026-12-09. Supersedes, for what `decisions_fabric` returns, the `Admission` of [ADR-0091](0091-a-fabric-runs-reads-are-derived-from-its-record.md#adr-0091); keeps its reads, its evidence and its failures. Builds on [ADR-0094](0094-a-try-is-an-attempt-settled-by-one-rule-table.md#adr-0094).

## Decision

- **`decisions_fabric.outcome` returns the try's `decisions.Outcome`.** `outcome(received, output:, by:, signals:, proposing:, attempt:, attempts:, keeping:, in:)` keeps every read's content as evidence, as `recommendation` did, and returns `Result(decisions.Outcome(output), EvidenceFailed)`, which the application passes to `decisions.settle` with the same `attempt`. `Admission`, `Recommend` and `RecordFailure` are removed, and `recommendation` is renamed `outcome`, with no alias.
- **A run that answered is `Recommend` of the proposal `proposing` builds** around the recommendation the package derives (output, reads, signals, the run as explanation). The function, not a trigger, subject and context, so the application can still mark a proposal `asked_by`, `hanging_from` or `valid_until`.
- **A failure follows the key's budget of runs.** The cause `output` gives, or `Contradicted`, is `Failed` while `decisions.attempt_number(attempt)` is below `attempts`, and `GaveUp` on the last. A run that ended gives the same failure every time it is read, so the key's next try is a fresh run.

## Why

- The 0.6 core settles every try through `attempt` and `settle` with one `Outcome`. An admission type of the package's own made each application translate it, and the translation is where the choice between `Failed` and `GaveUp` was made by hand, or forgotten, so the expectation lapsed instead of ending.
- The budget is the same rule the OTP worker's try applies: give up on the last attempt. Taking the attempt and the budget puts that rule in one place.

## Alternatives

- **Always `GaveUp`**, since a run that ended is not run again. Rejected: an application that starts a fresh run after a failure would unwrap `GaveUp` back into `Failed`.
- **Always `Failed`**, as `isolated.recommend` does. Rejected: the caller must remember to give up on the last attempt, and the expectation lapses when it does not.
- **`trigger:`, `about:` and `context:` in place of `proposing:`.** Rejected: the application could no longer set a proposal's requester, parent or validity.
- **Keep the name `recommendation`.** Rejected: it returns an outcome, which may be a failure.

## Consequences

- The application calls `outcome` in the transaction that settles the try and passes the result to `decisions.settle`; the admitting example passes `attempts: 1`, so a failed run gives up.
- `decisions_fabric` breaks its public interface: `Admission` and `recommendation` are gone.
