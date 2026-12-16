# A record's rules are a pure turn, and the desk is one host

<a id="adr-0103"></a>

Builds on [ADR-0002](0002-an-occurrence-is-a-record-not-a-process.md#adr-0002) and [ADR-0003](0003-three-packages-with-a-pure-core.md#adr-0003). Narrows how [ADR-0007](0007-release-exactly-once-rests-on-the-store.md#adr-0007) holds when the store is not the desk's.

## Decision

- **`decisions.turn(point, under: policy, key:, record: entries, at: now, doing: input)`** applies one verb to one record of an ordinary point as a pure function. It answers `Result(Turned(o), Refusal)`, where `Turned(entries:, record:, effects:)` holds the entries to add after the ones given, the `Record` they leave, and the effects owed outside the record, in order. It reads the time as the desk reads its store clock: whole milliseconds, never earlier than the last entry. It invents no id.
- **`Input(o)`** names the covered verbs: `Expecting`, `Recommending` (`recommend_once`), `Settling` (`settle` of the key's fresh try), `Opening`, `Expanding`, `Noting`, `Deciding` and `Reviewing` (on the showing a `Ticket` names, with the surface's name), `Withdrawing`, `WithdrawingAs`, `Informing`, `Waking`, `Reporting`, `Assessing`, and `ToolRan(tool, answer)`, which records what the gated tool said about an owed release.
- **`Owed(o)`** names the effects: `Release(release: ToRelease(o), by: Decider, parent: Option(Parent))`, `Schedule(wake_ups)`, which replaces the record's wake-ups, `NoticeSettled`, and `Consult(Consultation(o))`, whose answer returns as `Informing`. They come in the order the desk performs them.
- **The desk is a layer over the turn: one path.** Every desk verb on one record loads and locks the record through the port and reads the clock from it, runs the one internal step `turn` is a thin wrapper over (the same input, the same entries, record and `Owed` out), and performs the owed effects in the caller's transaction: `Release` inside the port's savepoint, the append of the turn's entries under the record's head, `Schedule` and `NoticeSettled` through `schedule` and `settled` (with a bundle's recalls and a delegate's return once a record settles), then `Consult`, then a bundle's hand-overs. Nothing the desk does beside the turn is a rule: it is a choice of how to perform an effect. The desk's answers, entries, port calls and refusals are unchanged.
- **How the desk performs a release.** It runs the tool before it appends anything, gives the step the answer as `ToolRan`, and appends the verdict and the release together, so it never stores `accepted`. When the tool refuses a verdict a validator gave, the desk fails the verb with `ToolRefused` before writing, so the caller's transaction rolls back and the verdict with it; a refusal with nobody waiting is stored as the turn gives it, `refused`. These are the desk's choices as a host, open to any host that performs the release before it stores a verdict's entries.
- **Release through a turn.** A turn stops at `accepted`, or at `held` once its hold ended, and owes `Release` under the record's release key, `release:` and the key. The host performs it at most once per release key and gives the answer back as `ToolRan`: `Ok(relied)` appends `released`; `Refuse` ends the record `refused`; `Unsure` and `Contended` write nothing and are refused `ToolUnsure` and `StoreFailed(Contended)`. An answer recorded again writes nothing; `ToolRan` with no release owed is refused `NotAwaiting`. Until the answer comes, `Waking` owes the release again and a withdrawal is refused `NotHeld`.
- **What `Input` does not name.** These desk acts run through the same internal step and the same performing, and a turn does not take them:
  - `settle` and `attempt` of any try (and so `work`, `abandon` and `admit`): they name the stale tries of deliveries that race, which a turn's host, giving each key's turns one at a time, never has; `Settling` always settles the fresh try.
  - `happened`: it reads the store's `waiting` under the subject lock, across a subject's records, and then supersedes each record it names as one step.
  - The bundle verdicts and reviews (`decide_bundle`, `reject_bundle`, `review_bundle`, `reject_reviewed_bundle`): their item reasons and hand-overs exist only on a bundle point, and a hand-over writes the delegate's record in the same transaction; `turn` takes an ordinary point.
  - `take`, `returned` and `recall`: a desk's handlers run each on one record from inside another record's transaction, the bundle's or the delegate's.
  - `record_refusal`: its token exists only because the desk rolled a verdict back, which a turn never does.

  `turn` refuses an occurrence a bundle handed over with `ReservedParent`; the desk of a delegate point acts on it.

## Why

- A host runtime that owns storage, the clock and ids, and whose rules are pure functions of state, time and input, could not call the decision point from its rules: every verb took a transaction over a `Port`, read the clock through it, ran the gated tool inside `port.atomically`, and only recorded wake-ups and notices for a deliverer outside. Such a host had to run a second store, a second clock and a driver beside its own, and copy the desk's loop of waking and notifying.
- The record was already a fold of entries (ADR-0002) and the core already performed no I/O but the port's (ADR-0003). What stood between the two was that the rules of one record were interleaved with the transaction. Separating them leaves the rules as data in, data out, and the desk as a layer over them that keeps every guarantee it kept by how it performs what they owe. One path, not two: a desk that ran the rule functions through its own driver would let the two drift.
- Returning entries rather than a new state keeps the host's choice: it may store the entries, or fold them with `occurrence.fold` and `occurrence.apply` and store the state.
- The release key is already deterministic per record, so a host dedupes on it as a provider does today.

## Consequences

- ADR-0007 rejected running the executor after the verdict committed, because a kill between them left a verdict with no release and no way to give another. A turn keeps a way: the record stays `accepted` (or held past its end) and every `Waking` owes the release again under the same key until `ToolRan` records an answer, so a host that loses an effect redoes it, and dedupes on the key.
- At most once rests on the host for a turn's releases. The desk's guarantee is unchanged: its tool still runs in the transaction that appends the unique `released` entry (ADR-0007).
- A tool that refuses after a verdict is one rule, `ToolRan` with `Refuse` ends the record `refused`, and what becomes of the verdict is the host's choice of how to perform the release. The desk performs it before storing and rolls the verdict back (`ToolRefused`), so the occurrence still awaits; a host that stores the verdict first keeps it.
- `accepted` is a status a host may store, between a turn and its `ToolRan`, when it stores before it performs. The desk never does, because it performs the release first; a `wake` on such a record owes the release again, under the desk as under any host.
- `Settling` always settles the fresh try. A host gives each key's turns one at a time, so it has no stale try to settle; `Attempt` and `work` stay the desk's for deliveries that race.

## Verification

- **Each covered input, with its refusals and its effects:** a recommendation's entries and its validity's `Schedule`; the same recommendation again writes nothing; an expectation, a failed try and a recommendation, with the expectation's wake-up cancelled; `NotExpected`, `UnknownOccurrence` and `KeyTaken`; a proceeding policy owes `Release` with the release key and the decider, `ToolRan` releases with `NoticeSettled` and again writes nothing, a refusal ends `refused`, `Unsure` is `ToolUnsure`, and with nothing owed `NotAwaiting`; a wake-up owes an accepted record's release again; a showing, the same showing, `NotEligible`, `NeverShown`, `ReasonRequired`, a verdict that owes the release; a hold's `Schedule`, `NotTheDecider`, an early wake-up, a withdrawal, the hold's end owing the release, `NotHeld`, and the release with `Schedule([])` and the notice; an expiry at the validity; a consultation owed, `NotConsulting`, and the answer; `NotReleased`, `NotSettled`, an effect report and an assessment; a time earlier than the record: `test/turn_test.gleam`.
- **The desk and a turn keep the same record** for the same inputs at the same times, compared entry by entry against the memory store: a recommendation, a showing, a corrected verdict, the hold's wake-up and an effect report; and an expectation, a failed try through `work`, and a recommendation the policy releases: `test/turn_test.gleam`.
- **Nothing the desk does changed:** every existing core test, the integrations' tests and the conformance suite pass unchanged on the desk rebuilt as a layer over the turn's step.
- **A host with its own storage, clock and effects** drives one point to release through `turn` alone and performs the refund once: `examples/usage/src/decisions_usage/host_owned.gleam`.

## Alternatives

- **A port over a pure store, and a desk per turn.** Rejected: the host would still hand the clock and the gated tool to the desk, and the tool would still run inside the verb, which a host whose effects are data cannot allow.
- **One pure function per verb.** Rejected for now: one `Input` keeps the smallest use one call, gives a host one place to route its commands, and lets the set grow in a minor release.
- **Return the new occurrence and no entries.** Rejected: the record is the authority (ADR-0001), and a host that stores entries could not rebuild them from a state.
- **Run superseding and bundles through the turn too.** Deferred: superseding reads every waiting record of a subject under a subject lock, and a bundle's hand-over and return write two records in one transaction; both need a turn over more than one record, which nothing asks for yet.

## What changes for consumers

- `decisions`: `turn`, `Input`, `Owed`, `Turned`, added. No existing function, type or answer changes; `occurrence.Accepted`'s documentation says a turn may stop there.
- `decisions_otp`, `decisions_postgres`, `decisions_fabric` and the conformance suite: nothing.
