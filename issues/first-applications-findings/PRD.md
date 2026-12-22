# What the first applications still found

AI-assisted contribution.

Three Oversight applications use `decisions`, `decisions_otp` and
`decisions_postgres` end to end: `clinic_registration`, `payout_desk` and
`moderation_desk`, under `apps/` in `gleam-dream/oversight`. Their friction
drove the application round (ADR 0036). This feature collects what they still
work around after that round, what the two final independent reviews and the
last rounds left open (ADR 0047), and the decisions the owner still has to
make.
Each issue is a brief: the behaviour wanted, the evidence in the application,
and what done looks like. None prescribes an implementation.

The issues still open:

| Issue                                                                                                                                                             | State        |
| ----------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------ |
| [05. A failed attempt and its occurrence end up under different keys](issues/05-a-failed-attempt-and-its-occurrence-under-different-keys.md)                      | needs-triage |
| [06. `decided_by` has no answer for an expired occurrence](issues/06-decided-by-has-no-answer-for-an-expired-occurrence.md)                                       | needs-triage |
| [07. Two desks that consult each other need mutually recursive constructors](issues/07-two-desks-that-consult-each-other.md)                                      | needs-triage |
| [09. The OTP store's retry backoff never ends under a stopped test clock](issues/09-retry-backoff-on-a-stopped-test-clock.md)                                     | needs-triage |
| [10. A restarted in-memory store is empty and every application seeds it](issues/10-a-restarted-in-memory-store-is-empty.md)                                      | needs-triage |
| [11. The policy cannot say "two approvals, one of them by a senior", nor read who recommended](issues/11-two-approvals-one-of-them-senior-and-who-recommended.md) | needs-triage |
| [12. An application's own telemetry needs `source` passed by hand](issues/12-application-telemetry-needs-source-by-hand.md)                                       | needs-triage |
| [17. The in-memory backlog's reads are not consistent across a commit](issues/17-the-in-memory-backlog-reads-are-not-consistent-across-a-commit.md)               | needs-triage |
| [18. `occurrences_of` orders by commit in one store and by id in the other](issues/18-occurrences-of-orders-differently-in-the-two-stores.md)                     | needs-triage |
| [19. Live notifications have two shapes across the two packages](issues/19-live-notifications-have-two-shapes.md)                                                 | needs-triage |
| [20. A queue can show a card to someone barred under the only alternative they qualify for](issues/20-a-queue-can-show-a-card-to-someone-barred.md)               | needs-triage |
| [21. The bound on key length is enforced by the PostgreSQL adapter, not by the core](issues/21-the-key-length-bound-is-enforced-by-one-adapter.md)                | needs-triage |
| [22. The PostgreSQL stress target's restart is a new pool, not a server restart](issues/22-the-postgres-stress-restart-is-a-new-pool.md)                          | needs-triage |
| [24. There is no queue of held occurrences to withdraw from](issues/24-no-queue-of-held-occurrences.md)                                                           | needs-triage |
| [28. Do two expectations about one subject need an order when no `happened` runs?](issues/28-admission-order-for-points-that-only-expect.md)                      | needs-triage |
| [31. An isolated model is copied into every call, with everything it captures](issues/31-an-isolated-model-is-copied-into-every-call.md)                          | needs-triage |
