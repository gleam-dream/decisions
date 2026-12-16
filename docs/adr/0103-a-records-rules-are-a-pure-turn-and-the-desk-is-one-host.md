# A record's rules are a pure turn, and the desk is one host

<a id="adr-0103"></a>

Builds on [ADR-0002](0002-an-occurrence-is-a-record-not-a-process.md#adr-0002) and [ADR-0003](0003-three-packages-with-a-pure-core.md#adr-0003). Narrows how [ADR-0007](0007-release-exactly-once-rests-on-the-store.md#adr-0007) holds when the store is not the desk's.

## Decision

- **`decisions.turn(point, under: policy, key:, record: entries, at: now, doing: input)`** applies one verb to one record of an ordinary point as a pure function. It answers `Result(Turned(o), Refusal)`, where `Turned(entries:, record:, effects:)` holds the entries to add after the ones given, the `Record` they leave, and the effects owed outside the record, in order. It reads the time as the desk reads its store clock: whole milliseconds, never earlier than the last entry. It invents no id.
- **`Input(o)`** names the covered verbs: `Expecting`, `Recommending` (`recommend_once`), `Settling` (`settle` of the key's fresh try), `Opening`, `Expanding`, `Noting`, `Deciding` and `Reviewing` (on the showing a `Ticket` names, with the surface's name), `Withdrawing`, `WithdrawingAs`, `Informing`, `Waking`, `Reporting`, `Assessing`, and `ToolRan(tool, answer)`, which records what the gated tool said about an owed release.
- **`Owed(o)`** names the effects: `Release(release: ToRelease(o), by: Decider, parent: Option(Parent))`, `Schedule(wake_ups)`, which replaces the record's wake-ups, `NoticeSettled`, and `Consult(Consultation(o))`, whose answer returns as `Informing`. They come in the order the desk performs them.
- **The desk runs the same rules.** Each covered desk verb loads and locks the record, reads the clock, runs the rule functions the turn runs, and performs what they owe in the caller's transaction, in the order it always did: the release inside the port's savepoint before the append, the append, `schedule` and `settled`, then the consultation and the hand-overs. The rules exist once; the desk's answers, entries, port calls and refusals are unchanged.
- **Release through a turn.** A turn stops at `accepted`, or at `held` once its hold ended, and owes `Release` under the record's release key, `release:` and the key. The host performs it at most once per release key and gives the answer back as `ToolRan`: `Ok(relied)` appends `released`; `Refuse` ends the record `refused`; `Unsure` and `Contended` write nothing and are refused `ToolUnsure` and `StoreFailed(Contended)`. An answer recorded again writes nothing; `ToolRan` with no release owed is refused `NotAwaiting`. Until the answer comes, `Waking` owes the release again and a withdrawal is refused `NotHeld`.
- **Desk-only for now.** `happened` (superseding across a subject's records), bundles (`take`, `returned`, `recall`, hand-overs, the bundle verdicts), `record_refusal` and the desk's handlers. `turn` takes an ordinary point, so no bundle reaches it, and refuses an occurrence a bundle handed over with `ReservedParent`.

## Why

- A host runtime that owns storage, the clock and ids, and whose rules are pure functions of state, time and input, could not call the decision point from its rules: every verb took a transaction over a `Port`, read the clock through it, ran the gated tool inside `port.atomically`, and only recorded wake-ups and notices for a deliverer outside. Such a host had to run a second store, a second clock and a driver beside its own, and copy the desk's loop of waking and notifying.
- The record was already a fold of entries (ADR-0002) and the core already performed no I/O but the port's (ADR-0003). What stood between the two was that the rules of one record were interleaved with the transaction. Separating them leaves the rules as data in, data out, and the desk as the one host that keeps every guarantee it kept.
- Returning entries rather than a new state keeps the host's choice: it may store the entries, or fold them with `occurrence.fold` and `occurrence.apply` and store the state.
- The release key is already deterministic per record, so a host dedupes on it as a provider does today.

## Consequences

- ADR-0007 rejected running the executor after the verdict committed, because a kill between them left a verdict with no release and no way to give another. A turn keeps a way: the record stays `accepted` (or held past its end) and every `Waking` owes the release again under the same key until `ToolRan` records an answer, so a host that loses an effect redoes it, and dedupes on the key.
- At most once rests on the host for a turn's releases. The desk's guarantee is unchanged: its tool still runs in the transaction that appends the unique `released` entry (ADR-0007).
- A tool that refuses after a verdict differs by host. The desk runs the tool in the verdict's transaction, so the verdict rolls back (`ToolRefused`) and the occurrence still awaits. A turn has already returned the verdict's entries, so the refusal ends the record `refused`. A host that wants the desk's behaviour performs the release before it stores the verdict's entries, and drops them on a refusal.
- `accepted` can now be a stored status, between a turn and its `ToolRan`. The desk never stores it. Its `wake` owes the release on such a record, which only a turn's host could have stored.
- `Settling` always settles the fresh try. A host gives each key's turns one at a time, so it has no stale try to settle; `Attempt` and `work` stay the desk's for deliveries that race.

## Verification

- **Each covered input, with its refusals and its effects:** a recommendation's entries and its validity's `Schedule`; the same recommendation again writes nothing; an expectation, a failed try and a recommendation, with the expectation's wake-up cancelled; `NotExpected`, `UnknownOccurrence` and `KeyTaken`; a proceeding policy owes `Release` with the release key and the decider, `ToolRan` releases with `NoticeSettled` and again writes nothing, a refusal ends `refused`, `Unsure` is `ToolUnsure`, and with nothing owed `NotAwaiting`; a wake-up owes an accepted record's release again; a showing, the same showing, `NotEligible`, `NeverShown`, `ReasonRequired`, a verdict that owes the release; a hold's `Schedule`, `NotTheDecider`, an early wake-up, a withdrawal, the hold's end owing the release, `NotHeld`, and the release with `Schedule([])` and the notice; an expiry at the validity; a consultation owed, `NotConsulting`, and the answer; `NotReleased`, `NotSettled`, an effect report and an assessment; a time earlier than the record: `test/turn_test.gleam`.
- **The desk and a turn keep the same record** for the same inputs at the same times, compared entry by entry against the memory store: a recommendation, a showing, a corrected verdict, the hold's wake-up and an effect report; and an expectation, a failed try through `work`, and a recommendation the policy releases: `test/turn_test.gleam`.
- **Nothing the desk does changed:** every existing core test and the conformance suite pass unchanged on the desk rebuilt on the rule functions.
- **A host with its own storage, clock and effects** drives one point to release through `turn` alone and performs the refund once: `examples/usage/src/decisions_usage/host_owned.gleam`.

## Alternatives

- **A port over a pure store, and a desk per turn.** Rejected: the host would still hand the clock and the gated tool to the desk, and the tool would still run inside the verb, which a host whose effects are data cannot allow.
- **One pure function per verb.** Rejected for now: one `Input` keeps the smallest use one call, gives a host one place to route its commands, and lets the set grow in a minor release.
- **Return the new occurrence and no entries.** Rejected: the record is the authority (ADR-0001), and a host that stores entries could not rebuild them from a state.
- **Run superseding and bundles through the turn too.** Deferred: superseding reads every waiting record of a subject under a subject lock, and a bundle's hand-over and return write two records in one transaction; both need a turn over more than one record, which nothing asks for yet.

## What changes for consumers

- `decisions`: `turn`, `Input`, `Owed`, `Turned`, added. No existing function, type or answer changes; `occurrence.Accepted`'s documentation says a turn may stop there.
- `decisions_otp`, `decisions_postgres`, `decisions_fabric` and the conformance suite: nothing.
