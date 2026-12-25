# Decisions

[![CI](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Decisions keeps the record of a **decision point** in Gleam: a place in your
system where a model recommends an output, a policy either proceeds or asks a
person, the person approves, rejects or corrects it, and the final output
reaches a gated tool at most once. Everything that happened is kept as an
append-only record, and that record is the data your system learns from. Gleam
1.18 or later is required.

## When to use Decisions

Use it where an output of a model, a rule or a person must not reach the world
unchecked: refunding a fee, registering a patient from a conversation,
publishing a reply, paying a partner, promoting a build. It fits when you need
to let some cases through automatically and send the rest to a person, to
prove afterwards who decided what on which information, and to raise or lower
the model's autonomy by data instead of a deploy.

Your application owns its transactions, its database pool, its gated tools,
where policy versions are stored, who holds which decision set, and how a
trigger becomes a recommendation. Decisions does not call a model provider,
run an agent, or deliver jobs; it records, decides and releases inside the
transaction you give it.

Do not use it for a workflow of dependent steps (use
[Saga](https://github.com/gleam-dream/saga)), for background jobs (use
[Grind](https://github.com/gleam-dream/grind)), or for an agent loop (use
[Fabric](https://github.com/gleam-dream/fabric)). Those compose with it as
application code.

## Capabilities

- Declare a decision point once: its output type and codec, the verdicts it
  allows, the facts a policy may read, a hold, a validity and the events that
  supersede it.
- Keep every occurrence as append-only entries; its status is a fold of them.
  Read any occurrence as it was known at an earlier time.
- Admit a recommendation at most once per key, even when a trigger is
  delivered twice at the same moment.
- Write policy as versioned data: proceed, ask a decision set, ask several
  different people, escalate as time passes, or consult another decision
  point. A policy that reads an undeclared fact is refused before it is used.
- Show a person a card with the context the model had and the reads it
  received, with every input that changed since flagged; serve it as a typed
  JSON document with its own schema; carry a card across requests with a
  ticket; bind each verdict to the showing it was given on.
- Accept on alternatives such as "two from finance, or one senior", each
  judged on the approvals given so far.
- Release the final output to a gated tool inside the verdict's transaction,
  in a savepoint, at most once, after a guard and an optional release check
  that compares the output with the world; record the evidence both relied on
  and what happened outside the database. A tool that could not tell says so,
  and nothing is recorded as refused.
- Hold what the policy let through by itself (the hold, an undo window carried
  by the policy's `Proceed`), and let a named decision set withdraw it
  meanwhile.
- Expect a trigger in the transaction that receives it, so that a newer event
  supersedes it before the model's late recommendation arrives.
- Tell anyone what really happened with `occurrence.account`, and who decided
  with `occurrence.decided_by`.
- Judge several commands proposed together as one list in one atomic verdict, release
  the final list once, and measure what changed item by item.
- Keep failed model attempts and refused releases on the record.
- Call a record's rules as one pure function (`decisions.turn`) from a runtime
  that owns its storage, its clock and its effects; the desk is one host of the
  same rules.
- Tally agreement, rejections and accuracy per recommender version, page
  through a point's occurrences for export, and replay a candidate model, or
  ask what a candidate policy would have said, with no network.
- Run on PostgreSQL with Grind delivering wake-ups and settlement notices and
  a sweep that gives every pending wake-up and undelivered notice a job, or on a process-safe in-memory
  store under an OTP supervisor whose commits readers see whole.

## Install

`decisions` is published on Hex. The integrations are not: take them from
this repository by Git tag, one tag per package and version
(`decisions_otp-v0.8.0`, `decisions_postgres-v0.9.1`,
`decisions_fabric-v0.7.0`). They may be published on
Hex later. `decisions_fabric` 0.6.0 was never tagged, so
`decisions_fabric-v0.7.0` is the first tag after `decisions_fabric-v0.5.0`.

```toml
[dependencies]
decisions = ">= 0.8.0 and < 0.9.0"

# Processes: the in-memory store, the supervised runtime, isolated model calls.
decisions_otp = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_otp-v0.8.0", path = "integrations/decisions_otp" }

# PostgreSQL: the storage port, migrations, Grind workers and queue queries.
# pog and pgo must match Grind's ranges exactly.
decisions_postgres = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_postgres-v0.9.1", path = "integrations/decisions_postgres" }
grind = ">= 0.3.0 and < 0.5.0"
pog = ">= 4.1.0 and < 4.2.0"
pgo = ">= 0.20.0 and < 0.21.0"

# Fabric: a Fabric agent run as the recommender.
decisions_fabric = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_fabric-v0.7.0", path = "integrations/decisions_fabric" }
fabric = ">= 0.11.0 and < 0.12.0"
```

Commit `manifest.toml` to keep the resolved commit of each tag. Below 1.0 a
minor version (0.1 to 0.2) may change the API, so the core's range stops before
the next one; a new integration tag says which core range it takes.

| Package              | Install it when                                                                                                                                                | Depends on                                                   |
| -------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------ |
| `decisions`          | Always. The pure core: declaration, policy, record, desk, card, learning, the storage port and an in-memory store for tests. Builds for Erlang and JavaScript. | `gleam_stdlib`, `gleam_json`, `gleam_time`, `json_blueprint` |
| `decisions_otp`      | You want the supervised runtime, model calls with a deadline, parallel replay, live hints, or a process-safe store for tests that start processes.             | `decisions`, `gleam_otp`, `gleam_erlang`, `sinal`            |
| `decisions_postgres` | The record must live in PostgreSQL. You own the pool and the Grind runtime.                                                                                    | `decisions`, `pog`, `pgo`, `grind`, `sinal`                  |
| `decisions_fabric`   | Your recommender is a Fabric agent: its run's reads become the recommendation's reads, kept as evidence.                                                       | `decisions`, `fabric`, `json_blueprint`                      |

## How a decision point works

A **point** is the declaration. A **desk** binds a point to its gated tool, a
function that reads the current policy, and a storage port; it holds no state
and its verbs run in your transaction. Each **occurrence** is one
recommendation about one subject and its record of entries, kept under a
**key**: a `decisions.Key`, made from text with `decisions.key` (never empty,
at most 255 bytes, no U+0000) or taken fresh with `decisions.new_key`. Every
record begins with its **expectation**, which names the trigger and the
subject; `recommend_once` writes it with the recommendation on a key that
holds nothing.

```mermaid
stateDiagram-v2
  [*] --> recommended: recommend_once, or settle with Recommend
  recommended --> awaiting: policy asks
  recommended --> recommended: policy consults another point
  recommended --> accepted: policy proceeds
  awaiting --> awaiting: approval short of the count
  awaiting --> accepted: enough approvals, or a later step proceeds
  awaiting --> rejected: reject
  recommended --> expired: deadline or superseding event
  awaiting --> expired: deadline or superseding event
  accepted --> held: the point has a hold
  accepted --> released: guard and tool allow
  accepted --> refused: refusal with nobody waiting
  held --> released: hold ends, guard and tool allow
  held --> refused: hold ends, refusal
  held --> withdrawn: the decider withdraws in time
  released --> [*]
  rejected --> [*]
  expired --> [*]
  withdrawn --> [*]
  refused --> [*]
```

A bundle point has one more status, `waiting_for_returns`, while items it handed
to another point are out.

`accepted` lasts only inside a verb. The guard, the release check and the tool
each answer `vocabulary.Stop` when they do not allow a release: `Refuse` for
good, or `Unsure` when they could not tell, such as a lost connection. When a
verdict completes the acceptance and one of them refuses, what the tool wrote is
undone, the occurrence still waits, and `decide` answers
`Ok(VerdictRefused(refusal, occurrence))` where a verdict that stands is
`Ok(VerdictStands(occurrence))`. The refused verdict is on the record, with who
gave it and why, once your transaction commits. Two rules follow for your
transaction. Rows you wrote before the verdict commit beside the refusal, so
write what depends on the verdict after `VerdictStands`. If you turn
`VerdictRefused` into an error of the transaction, the refusal is rolled back
with it. `Unsure` records nothing as refused: the verb fails with `ToolUnsure`,
and you try again. `Contended` says a lock the tool took waited too long, or a
verb it ran was contended: nothing was written, and the verb fails with
`StoreFailed(Contended)`, safe to send again at once. A tool that runs a verb of
another desk answers its `Error` with `decisions.stop_for`. A verdict it gives
there can also be refused, which is `Ok`: a tool that ignores that answer
releases its own output although the inner verdict was refused. Write the branch
`Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) ->
Error(Refuse(reason))`. The outer tool's savepoint then takes the inner refusal
back, and the outer record keeps its own.

Send a refused verdict again from the card's `Ticket`. A retry that opens the
card again makes a new showing, so the same refusal is recorded a second time.

Every verb loads and locks the occurrence, reads the store clock, checks, and
appends. A verb that returns an error has written nothing you may keep: roll
back, and nothing is recorded. `decisions.disposition(refusal)` says what to do
next by one of four meanings: deliver again soon for contention (`Redeliver`);
deliver again after a backoff, counted, for what may never pass (`Backoff`); set
aside for what needs an operator (`SetAside`); or stop, because the occurrence
moved on (`Drop`).

## Declare a point

The examples share one point: a fee refund at a clinic. The declaration names
the output, its codec and the one fact a policy may read. No threshold lives
here. The gated tool's executor accepts nothing but a released refund.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/clinic.gleam#refund-point -->
```gleam
import decisions.{type Gated, type Ordinary, type Point, Gated}
import decisions/fact
import decisions/memory.{type Memory, type Tx}
import decisions/policy.{type Policy}
import decisions/vocabulary.{ApproveRejectOrCorrect, Refuse, Subject, Validator}
import decisions/wire
import gleam/int
import json/blueprint/codec

/// The output of the point: which fee to refund, and how much.
pub type Refund {
  Refund(fee: String, cents: Int)
}

/// The one fact a refund policy may read.
pub fn amount() -> fact.Key(Float) {
  fact.number("amount")
}

/// The declaration: a name, the output's codec (which also carries its
/// JSON Schema), and the facts a policy may read. No threshold lives here.
pub fn refund_point() -> Point(Refund, Ordinary) {
  decisions.point(
    "billing.fee_refund",
    wire.codec({
      use <- codec.record
      use fee <- codec.field("fee", codec.string(), get: fn(r: Refund) { r.fee })
      use cents <- codec.field("cents", codec.int(), get: fn(r: Refund) {
        r.cents
      })
      codec.build(fn(row) { Refund(fee: fee(row), cents: cents(row)) })
    }),
  )
  |> decisions.allowing(ApproveRejectOrCorrect)
  |> decisions.fact(amount(), fn(refund: Refund) {
    int.to_float(refund.cents) /. 100.0
  })
}

/// The gated tool. Its executor accepts nothing but a released refund, so
/// no other code path can refund a fee.
pub fn refund_fee() -> Gated(Refund, Tx) {
  Gated(
    name: "refund_fee",
    guard: fn(_tx, _subject) { Ok([]) },
    execute: fn(tx, released) {
      let refund: Refund = decisions.output(released)
      case memory.get(tx, "refunded:" <> refund.fee) {
        Ok(_) -> Error(Refuse("this fee was refunded already"))
        Error(Nil) -> {
          memory.put(tx, "refunded:" <> refund.fee, int.to_string(refund.cents))
          Ok(Nil)
        }
      }
    },
  )
}

```

<!-- prettier-ignore-end -->

## A first point, from recommendation to release

The billing agent recommends refunding Ana's late fee. The policy asks
`finance`; Bia opens the card and approves, and the refund is released once to
the gated tool in her verdict's transaction. The message id is the key, so a
message delivered twice is one occurrence.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/first_point.gleam#first-point -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Agent, Approve, Manifest, Recommendation, Ref, RunAnswer, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/result
import gleam/time/duration

/// Version 1 of the policy: always ask a holder of `finance`.
pub fn always_ask() -> policy.Policy {
  clinic.well_formed(policy.new(
    version: 1,
    rules: [],
    otherwise: AnyoneHolding("finance"),
  ))
}

/// The desk binds the point to its gated tool, its policy and a store. It
/// is a plain value; build it wherever it is needed.
pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point(),
    drives: fn(_refund) { clinic.refund_fee() },
    under: fn(_tx) { Ok(always_ask()) },
    over: memory.port(),
  )
}

/// The billing agent recommends refunding Ana's late fee. The trigger's id
/// is the key, so a message delivered twice is one occurrence. The key's
/// expectation names what the record is about; it is written with the
/// recommendation.
pub fn recommend(
  store: Memory,
) -> Result(Occurrence(Refund), decisions.Refusal) {
  let expectation =
    decisions.expectation(
      trigger: Trigger(kind: "message", id: "m-ana-1"),
      about: clinic.ana,
      recommend_by: decisions.Within(duration.hours(1)),
      tries: clinic.tries(3),
    )
  let proposal =
    decisions.proposal(
      context: Manifest(
        refs: [Ref("message", "m-ana-1", "1")],
        renderer: "refund-1",
      ),
      recommending: Recommendation(
        output: Refund(fee: "late-fee-2026-10", cents: 8000),
        by: Agent(kind: "billing", version: "3"),
        explanation: RunAnswer(run: "run-41"),
        signals: [],
        reads: vocabulary.no_reads,
      ),
    )
  memory.transaction(store, decisions.recommend_once(
    desk(),
    _,
    key: clinic.key("m-ana-1"),
    expectation:,
    proposal:,
  ))
  |> result.try(decisions.once_occurrence)
}

/// Bia opens the card and approves, in one transaction. The refund runs
/// here. If the tool refused, the answer would be `Ok(VerdictRefused(..))`, and
/// the same transaction would keep her refused verdict on the record.
pub fn approve(
  store: Memory,
  id: decisions.Key,
) -> Result(decisions.VerdictAnswer(Refund), decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    use card <- result.try(
      decisions.open(
        desk(),
        tx,
        occurrence: id,
        by: clinic.bia,
        latest: fn(ref) { ref.revision },
      ),
    )
    decisions.decide(desk(), tx, card, Approve)
  })
}

```

<!-- prettier-ignore-end -->

`decisions/memory` is a single-process store for tests and examples. Its
port takes a `memory.Tx`, which only `memory.transaction` makes, so a verb
runs in a transaction there too; `queue`, `entries` and the other reads a
test makes outside a verb take the store. In an
application the same desk runs over `decisions_postgres.port(store)` or
`decisions_otp/store.port()`.

## Policy as data, and the autonomy ladder

A policy is a versioned value: rules over the recommender and declared facts,
and who is asked by default. `policy.new` refuses a policy that cannot be used
at any point, such as one that asks for no approval. Publishing a version is a
write wherever you keep it; the desk reads it in your transaction and refuses
one that fails `decisions.publishable`. One point climbs from "a person's own act proceeds,
anything else asks" to "small refunds the classifier is sure of proceed, one
in ten sampled for review" without a code change; demoting it is publishing a
stricter version.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/autonomy_ladder.gleam#autonomy-ladder -->
```gleam
import decisions
import decisions/fact
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{
  type Policy, AnyoneHolding, Never, OwnAct, PerCent, Proceed, When,
}
import decisions/vocabulary.{
  type Fact, Classifier, Manifest, Receipt, Recommendation, Ref, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration

/// The classifier's confidence, reported beside its output.
pub fn confidence() -> fact.Key(Float) {
  fact.number("confidence")
}

/// The classifier's confidence as a signal.
pub fn confidence_signal(value: Float) -> #(String, Fact) {
  fact.set(confidence(), value)
}

/// The point declares the signal, so a policy may read it.
pub fn point() -> decisions.Point(Refund, decisions.Ordinary) {
  clinic.refund_point() |> decisions.signal(confidence())
}

/// Rung 1: a person's own act proceeds; anything else asks finance.
pub fn assisted() -> Policy {
  clinic.well_formed(policy.new(
    version: 1,
    rules: [When(OwnAct, Proceed(Never, None))],
    otherwise: AnyoneHolding("finance"),
  ))
}

/// Rung 2: small refunds the classifier is sure of proceed, and one in ten
/// of those is sampled for a review after the fact.
pub fn confident() -> Policy {
  clinic.well_formed(policy.new(
    version: 2,
    rules: [
      When(OwnAct, Proceed(Never, None)),
      When(
        policy.All([
          policy.at_least(confidence(), 0.95),
          policy.below(clinic.amount(), 100.0),
        ]),
        Proceed(PerCent(10), None),
      ),
    ],
    otherwise: AnyoneHolding("finance"),
  ))
}

/// Rung 3: the same refunds proceed with a thirty-minute undo window
/// instead of a sample: each is held, and released when the window ends
/// unless finance withdraws it first.
pub fn undoable() -> Policy {
  clinic.well_formed(policy.new(
    version: 3,
    rules: [
      When(OwnAct, Proceed(Never, None)),
      When(
        policy.All([
          policy.at_least(confidence(), 0.95),
          policy.below(clinic.amount(), 100.0),
        ]),
        Proceed(Never, Some(duration.minutes(30))),
      ),
    ],
    otherwise: AnyoneHolding("finance"),
  ))
}

/// Publishing a version is a write, refused when the policy reads a fact
/// the point never declares.
pub fn publish(
  store: Memory,
  version: Policy,
) -> Result(Nil, List(policy.Fault)) {
  use Nil <- result.try(decisions.publishable(point(), version))
  memory.transaction(store, fn(tx) {
    Ok(memory.put(
      tx,
      "policy:billing.fee_refund",
      json.to_string(policy.to_json(version)),
    ))
  })
}

/// The desk reads whichever version is published, in the caller's
/// transaction.
pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    point(),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(tx) {
      use text <- result.try(
        memory.get(tx, "policy:billing.fee_refund")
        |> result.replace_error("no policy is published"),
      )
      json.parse(text, policy.decoder())
      |> result.replace_error("the stored policy does not decode")
    },
    over: memory.port(),
  )
}

/// The one code path that files a refund. It knows nothing of the policy.
pub fn arrive(
  store: Memory,
  fee: String,
  cents: Int,
  sure: Float,
) -> Result(Occurrence(Refund), decisions.Refusal) {
  memory.transaction(store, decisions.recommend_once(
    desk(),
    _,
    key: clinic.key(fee),
    expectation: decisions.expectation(
      trigger: Trigger(kind: "statement_line", id: fee),
      about: clinic.clinica_x,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: clinic.tries(3),
    ),
    proposal: decisions.proposal(
      context: Manifest(
        refs: [Ref("statement_line", fee, "1")],
        renderer: "refund-1",
      ),
      recommending: Recommendation(
        output: Refund(fee:, cents:),
        by: Classifier(name: "refund-classifier", version: "v5"),
        explanation: Receipt(Ref("classifier", fee, "1")),
        signals: [fact.set(confidence(), sure)],
        reads: vocabulary.no_reads,
      ),
    ),
  ))
  |> result.try(decisions.once_occurrence)
}

```

<!-- prettier-ignore-end -->

A policy proceeds only through a rule whose condition holds. A condition over
an absent or mistyped fact is unknown, and an unknown condition stops the
reading: the policy asks its default, whatever the rules after it say. So what
is unknown never proceeds. Every `policy_applied` entry records the version that gave it.

## Cards across requests

A page or another system keeps a card's `Ticket` (the occurrence and the
showing) and nothing else, and gets the same card back with `resume`. A ticket
shown to someone else is refused with `NeverShown`; one shown before another
validator corrected the output is refused with `OutputChanged`.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/ticket.gleam#ticket -->
```gleam
import decisions.{
  type Ticket, type VerdictAnswer, PolicyDenies, ToolRefused, VerdictRefused,
  VerdictStands,
}
import decisions/memory.{type Memory}
import decisions/occurrence
import decisions/vocabulary.{type Validator, Approve}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point
import gleam/option.{None, Some}
import gleam/result

/// First request: show the card, and give the page its ticket.
pub fn show(
  store: Memory,
  id: decisions.Key,
  to validator: Validator,
) -> Result(Ticket, decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    decisions.open(
      first_point.desk(),
      tx,
      occurrence: id,
      by: validator,
      latest: fn(ref) { ref.revision },
    )
    |> result.map(decisions.ticket)
  })
}

/// A later request: the page sends the ticket back with the verdict.
/// Resuming records nothing; a ticket that names no showing to this
/// validator is refused.
pub fn approve(
  store: Memory,
  ticket: Ticket,
  by validator: Validator,
) -> Result(VerdictAnswer(Refund), decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    use card <- result.try(decisions.resume(
      first_point.desk(),
      tx,
      ticket,
      by: validator,
    ))
    decisions.decide(first_point.desk(), tx, card, Approve)
  })
}

/// What the page tells the validator. A refused verdict is on the record, and
/// the refund still waits for one.
pub fn says(
  answer: Result(VerdictAnswer(Refund), decisions.Refusal),
) -> String {
  case answer {
    Ok(VerdictStands(refund)) ->
      "the refund is " <> occurrence.status_name(refund.status)
    Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) ->
      "not refunded: " <> reason
    Ok(VerdictRefused(refusal: PolicyDenies(reason:), ..)) ->
      "not allowed: "
      <> reason.category
      <> case reason.note {
        Some(note) -> " (" <> note <> ")"
        None -> ""
      }
    Error(refusal) -> decisions.describe(refusal)
  }
}

```

<!-- prettier-ignore-end -->

## Where a verdict came from

An application that takes verdicts from more than one place, such as its desk
screens and an operator's AI agent over MCP, says so on the card with
`through`. The `decided`, `reviewed`, `handed_over` and `verdict_refused`
entries keep that surface, `occurrence.verdicts` gives it beside who gave the
verdict, and the learning export writes it. The library never reads it. An
empty text names no surface, and a name longer than 255 bytes is cut, so
`through` never fails.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/surface.gleam#surface -->
```gleam
import decisions.{type Ticket}
import decisions/memory.{type Memory}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{type Validator, Approve}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point
import gleam/list
import gleam/option.{type Option}
import gleam/result

/// The validator's agent approves over MCP. Only the application knows
/// which client carried the verdict, so it says so on the card; the
/// library keeps the name and never reads it.
pub fn approve_through_agent(
  store: Memory,
  ticket: Ticket,
  by validator: Validator,
  client client: String,
) -> Result(decisions.VerdictAnswer(Refund), decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    use card <- result.try(decisions.resume(
      first_point.desk(),
      tx,
      ticket,
      by: validator,
    ))
    card
    |> decisions.through("mcp:" <> client)
    |> decisions.decide(first_point.desk(), tx, _, Approve)
  })
}

/// Who gave each verdict, and through what: `None` for a verdict given on
/// a card that named no surface.
pub fn came_through(known: Occurrence(o)) -> List(#(String, Option(String))) {
  list.map(occurrence.verdicts(known), fn(given) {
    #(given.by, option.map(given.surface, vocabulary.surface_name))
  })
}

```

<!-- prettier-ignore-end -->

## Four eyes and escalation

A large refund needs two different approvers, neither of them the person who
asked. Unanswered for four hours, managers may give the second approval too;
after a day the occurrence expires. All of it is policy data, applied by the
desk's wake-ups. A queue leaves a card out for whoever the head says may not
decide it.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/four_eyes.gleam#four-eyes -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{
  AnyoneHolding, Ask, Either, Several, SomeoneElseHolding, When,
}
import decisions/vocabulary.{
  type Validator, Agent, Approve, Manifest, Recommendation, RunAnswer, Trigger,
  Validator,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// Rui manages the clinic's billing; he holds no finance set.
pub const rui = Validator(subject: "rui", holds: ["managers"])

pub fn policy() -> policy.Policy {
  let large = policy.at_least(clinic.amount(), 10_000.0)
  clinic.well_formed(policy.new(
    version: 1,
    rules: [
      When(
        policy.All([large, policy.waited(240)]),
        Ask(Several(
          2,
          Either([SomeoneElseHolding("finance"), AnyoneHolding("managers")]),
        )),
      ),
      When(large, Ask(Several(2, SomeoneElseHolding("finance")))),
    ],
    otherwise: SomeoneElseHolding("finance"),
  ))
}

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point() |> decisions.valid_for(duration.hours(24)),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(_) { Ok(policy()) },
    over: memory.port(),
  )
}

/// Felipe asks for a large refund for Clínica X.
pub fn ask(store: Memory) -> Result(Occurrence(Refund), decisions.Refusal) {
  memory.transaction(store, decisions.recommend_once(
    desk(),
    _,
    key: clinic.key("refund-cx-1"),
    expectation: decisions.expectation(
      trigger: Trigger(kind: "request", id: "refund-cx-1"),
      about: clinic.clinica_x,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: clinic.tries(3),
    ),
    proposal: decisions.proposal(
      context: Manifest(refs: [], renderer: "refund-1"),
      recommending: Recommendation(
        output: Refund(fee: "annual-fee-2026", cents: 1_200_000),
        by: Agent(kind: "billing", version: "3"),
        explanation: RunAnswer(run: "run-77"),
        signals: [],
        reads: vocabulary.no_reads,
      ),
    )
      |> decisions.asked_by("felipe"),
  ))
  |> result.try(decisions.once_occurrence)
}

pub fn approve(
  store: Memory,
  id: decisions.Key,
  by validator: Validator,
) -> Result(decisions.VerdictAnswer(Refund), decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    use card <- result.try(
      decisions.open(desk(), tx, occurrence: id, by: validator, latest: fn(ref) {
        ref.revision
      }),
    )
    decisions.decide(desk(), tx, card, Approve)
  })
}

/// The job queue's handler: deliver every wake-up that is due. One that
/// arrived early names the time to come back, and is snoozed until then.
pub fn deliver_due(store: Memory) -> List(Option(Timestamp)) {
  let #(_point, wake) = decisions.waker(desk())
  memory.take_due(store)
  |> list.filter_map(fn(due) {
    // The row holds the id as text, and only a key was scheduled.
    let assert Ok(id) = decisions.key(due.occurrence)
    let delivered = memory.transaction(store, wake(_, id))
    case delivered {
      Ok(Some(until)) -> memory.snooze(store, due, until)
      _ -> Nil
    }
    delivered
  })
}

```

<!-- prettier-ignore-end -->

## Two from finance, or one senior

An eligibility with alternatives is judged per alternative on the approvals
given so far. A large refund is accepted on two approvals from finance, or on
one from the head of finance, never on one finance approval. Each verdict
records the decision sets its validator held.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/two_or_one_senior.gleam#either-several -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Either, Several}
import decisions/vocabulary.{
  type Validator, Agent, Approve, Manifest, Recommendation, RunAnswer, Trigger,
  Validator,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/result
import gleam/time/duration

pub const head_of_finance = Validator(subject: "lia", holds: ["head_of_finance"])

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point(),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(_) {
      Ok(
        clinic.well_formed(policy.new(
          version: 1,
          rules: [],
          otherwise: Either([
            Several(2, AnyoneHolding("finance")),
            AnyoneHolding("head_of_finance"),
          ]),
        )),
      )
    },
    over: memory.port(),
  )
}

pub fn approve(
  store: Memory,
  id: decisions.Key,
  by validator: Validator,
) -> String {
  let answer = {
    use tx <- memory.transaction(store)
    use card <- result.try(
      decisions.open(desk(), tx, occurrence: id, by: validator, latest: fn(ref) {
        ref.revision
      }),
    )
    decisions.decide(desk(), tx, card, Approve)
  }
  case answer {
    Ok(decisions.VerdictStands(known)) -> occurrence.status_name(known.status)
    Ok(decisions.VerdictRefused(..)) | Error(_) -> "refused"
  }
}

```

<!-- prettier-ignore-end -->

## An undo window on what the policy lets through

The window is part of the policy's outcome: `Proceed(sample:, hold:)` holds
only what the policy accepted by itself, and what a person approved is released
at once. A new policy version changes the window for new acceptances, not for
an occurrence already held. Holders of the set named with `withdrawn_by` may
take a held output back until the hold ends by the store clock, and a newer
event declared with `superseded_by` ends a held occurrence with nothing
released.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/undo_window.gleam#undo-window -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Never, Proceed, When}
import decisions/vocabulary.{
  Classifier, Manifest, Receipt, Recommendation, Ref, Trigger,
}
import decisions_usage/autonomy_ladder
import decisions_usage/clinic.{type Refund, Refund}
import gleam/option.{Some}
import gleam/result
import gleam/time/duration

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    autonomy_ladder.point() |> decisions.withdrawn_by("finance"),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(_) {
      Ok(
        clinic.well_formed(policy.new(
          version: 1,
          rules: [
            When(
              policy.at_least(autonomy_ladder.confidence(), 0.95),
              // Proceed, with a thirty-minute undo window.
              Proceed(Never, Some(duration.minutes(30))),
            ),
          ],
          otherwise: AnyoneHolding("finance"),
        )),
      )
    },
    over: memory.port(),
  )
}

/// Bia takes back a refund the policy let proceed, within its window.
pub fn take_back(
  store: Memory,
  id: decisions.Key,
) -> Result(occurrence.Occurrence(Refund), decisions.Refusal) {
  memory.transaction(store, decisions.withdraw_as(
    desk(),
    _,
    occurrence: id,
    by: clinic.bia,
  ))
}

```

<!-- prettier-ignore-end -->

## Several commands from one recommendation

A model often proposes several commands together: the steps of a
deployment, a reply and an invoice to issue, the lines of a report. Make each
command data, a value of your own union type with its parameters, and declare
a point whose output is the ordered list: `decisions.bundle_point(name, of:
codec)` gives a point whose output is a `bundle.Bundle(o)`, where every
command is named by a `vocabulary.Item`, no name appears twice and the list
is never empty (abstaining is a command of its own, such as
`NoReply(reason)`). Nothing runs while the list is judged. It is one
occurrence, so everything an occurrence has applies unchanged: one card, the
point's policy over facts of the whole list (`decisions.fact` reads the
bundle), deadlines, holds, one release, assessments and replay.

One operator judges the whole list in one atomic verdict with
`decisions.decide_bundle(desk, tx, card, judgment)`. The judgment starts from
the card with `decisions.judging(card)` and names what the operator did with
each item (`bundle.keep`, `change`, `remove`, `add` at a place, `move`), or,
for an interface that edits the whole list, `bundle.whole(judging(card),
final:, reasons:)` with the list after their changes and a reason for each
item they changed; every corrected, removed or added item needs one
(`ReasonMissing`), a move alone does not. A list equal to the one shown is an `Approve`; any other is a
`Correct` to `final`, with the category `decisions.revised`, and the item reasons
are kept on the `decided` entry (`occurrence.item_reasons`, with who gave
each). A correction asks the policy again on the facts of the final list:
an operator who adds a large invoice to a reply releases nothing until the
holder the policy now asks for approves. The policy then reads only the
facts computed from the list; the recommender's signals and a consulted
point's answer describe the list that was replaced, so a rule that needs
one asks the policy's default. Reject the list outright with
`decisions.reject_bundle(desk, tx, card, reason:, reasons:)`, and review a
sampled release with `decisions.review_bundle` or
`decisions.reject_reviewed_bundle`.

A point has a kind in its type, and so has its desk: `Ordinary` when it is
declared with `decisions.point`, `Bundled` with `decisions.bundle_point`.
`decide` and `review` take an ordinary desk and the four bundle verbs a
bundled one, so a plain `decide` on a bundle point does not compile: no
correction of a list is recorded without its item reasons or without the
policy asked again. Every other verb takes a desk of either kind.

The record keeps the recommended list beside the released one.
`bundle.diff(recommended, final)` says, item by item, kept, corrected,
removed or added, and which kept or corrected items moved; items match by
name, so a rename reads as removed and added. `learning.bundle_tally`
counts, per recommender, proposals approved as proposed, approved as
modified and rejected outright (a review's correction or rejection
included), and the items a person judged kept, corrected, removed, added
and moved; an item no person judged is counted `unverified`, and an
accepted list no person judged at all `unchecked`.
`bundle_precision` is the share of person-judged proposed items kept
unchanged; `bundle_recall` the share of final person-judged items whose slot
the recommender proposed.

| The operator                          | The verdict                                         | The tool receives                                   |
| ------------------------------------- | --------------------------------------------------- | --------------------------------------------------- |
| Approves the list as shown            | `Approve`                                           | The recommended list, once                          |
| Changes, removes, adds or moves items | `Correct(final, "revised")`, the policy asked again | The final list, once, when the new answer allows it |
| Rejects the approach                  | `Reject(reason)`, with `reject_bundle`              | Nothing                                             |

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/bundle.gleam#bundle -->
```gleam
import decisions
import decisions/bundle.{type Bundle}
import decisions/fact
import decisions/learning
import decisions/memory.{type Tx}
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Ask, When}
import decisions/vocabulary.{
  Manifest, Reason, Recommendation, RuleFired, Rules, Subject, Trigger,
  Validator,
}
import decisions/wire
import decisions_usage/clinic
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec

/// What the deployer can be told to do. A command is data: nothing runs
/// while the list is judged.
pub type Command {
  Run(script: String)
  Migrate(steps: Int)
}

fn command() -> wire.Codec(Command) {
  wire.codec(
    codec.union({
      use run <- codec.variant("run", of: codec.string(), construct: Run)
      use migrate <- codec.variant(
        "migrate",
        of: codec.int(),
        construct: Migrate,
      )
      codec.match(fn(command) {
        case command {
          Run(script) -> run(script)
          Migrate(steps) -> migrate(steps)
        }
      })
    }),
  )
}

/// How many migration steps the whole list would run: a fact of the list,
/// which the policy reads.
fn migration_steps() -> fact.Key(Float) {
  fact.number("migration_steps")
}

/// A point whose output is a bundle of commands.
pub fn plans() -> decisions.Desk(Bundle(Command), decisions.Bundled, Tx) {
  decisions.desk(
    decisions.bundle_point("deploy.plan", of: command())
      |> decisions.fact(migration_steps(), fn(plan) {
        list.fold(bundle.items(plan), 0.0, fn(steps, item) {
          case item.1 {
            Migrate(steps: more) -> steps +. int.to_float(more)
            Run(_) -> steps
          }
        })
      }),
    drives: fn(_) {
      decisions.Gated(
        name: "deployer",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          // The deployer receives the final list, once.
          let names =
            list.map(bundle.items(decisions.output(released)), fn(item) {
              vocabulary.item_name(item.0)
            })
          memory.put(tx, "deployed", string.join(names, ","))
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      // A list that migrates five steps or more asks the DBAs.
      Ok(
        clinic.well_formed(policy.new(
          1,
          [
            When(
              policy.at_least(migration_steps(), 5.0),
              Ask(AnyoneHolding("dba")),
            ),
          ],
          AnyoneHolding("operators"),
        )),
      )
    },
    over: memory.port(),
  )
}

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn plan(items: List(#(String, Command))) -> Bundle(Command) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

/// The model proposes migrate, build, deploy; the operator corrects the
/// build, removes the deploy, adds a smoke test after the build, and
/// approves. It returns the diff, what was deployed, and the tally.
pub fn run() -> #(List(bundle.ItemDiff(Command)), String, learning.BundleTally) {
  let store = memory.new()
  let judged = deploy_9(store)
  let assert occurrence.Released(final: released, ..) = judged.status
  let assert Ok(deployed) =
    memory.transaction(store, fn(tx) { Ok(memory.get(tx, "deployed")) })
  let assert [#(_, tally)] = learning.bundle_tally([judged])
  #(
    bundle.diff(judged.recommendation.output, released),
    result.unwrap(deployed, ""),
    tally,
  )
}

fn deploy_9(store: memory.Memory) -> occurrence.Occurrence(Bundle(Command)) {
  let rita = Validator(subject: "rita", holds: ["operators"])
  let proposed =
    plan([
      #("migrate", Migrate(2)),
      #("build", Run("build")),
      #("deploy", Run("deploy")),
    ])
  let final =
    plan([
      #("migrate", Migrate(2)),
      #("build", Run("build --release")),
      #("smoke", Run("smoke")),
    ])
  let assert Ok(_) =
    memory.transaction(store, decisions.recommend_once(
      plans(),
      _,
      key: clinic.key("deploy-9"),
      expectation: decisions.expectation(
        trigger: Trigger(kind: "build", id: "9"),
        about: Subject(kind: "service", id: "api"),
        recommend_by: decisions.Within(duration.hours(24)),
        tries: clinic.tries(3),
      ),
      proposal: decisions.proposal(
        context: Manifest(refs: [], renderer: "deploy-1"),
        recommending: Recommendation(
          output: proposed,
          by: Rules("deploy-planner", "1"),
          explanation: RuleFired("plan"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  let assert Ok(decisions.VerdictStands(judged)) =
    memory.transaction(store, fn(tx) {
      use card <- result.try(
        decisions.open(
          plans(),
          tx,
          occurrence: clinic.key("deploy-9"),
          by: rita,
          latest: fn(ref) { ref.revision },
        ),
      )
      // One atomic verdict: the final list and a reason per changed item.
      decisions.decide_bundle(
        plans(),
        tx,
        card,
        bundle.whole(decisions.judging(card), final:, reasons: [
          #(named("build"), Reason("needs the release flag", None)),
          #(named("deploy"), Reason("deploys tomorrow", None)),
          #(named("smoke"), Reason("missed the smoke test", None)),
        ]),
      )
    })
  judged
}

```

<!-- prettier-ignore-end -->

A candidate is scored item by item the same way. `learning.bundle_replay(examples,
candidate)` runs the candidate on each recorded example and counts its lists
by the rules of `bundle_tally`: the same final list, the same diff and the
same items a person judged, so an item nobody judged counts `unverified` for
the candidate too, whether it proposed the item or left it out (ADR-0080). A candidate that gets most commands right then
scores above one that gets none, where the whole-list `replay` scores both
as disagreeing.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/bundle.gleam#bundle-replay -->
```gleam
/// A second planner, scored item by item on the same recorded deployment
/// before it replaces the first. It returns the recorded tally and the
/// candidate's, counted by the same rules.
pub fn replay() -> #(learning.BundleTally, learning.BundleReplay) {
  let store = memory.new()
  let judged = deploy_9(store)
  let assert Ok(example) =
    learning.example(
      judged,
      as_of: memory.now(store),
      from: learning.Archive(
        render: fn(_) { Ok("deploy-1") },
        reads: fn(_) { [] },
        content: fn(_) { Ok("") },
      ),
    )
  // The candidate adds the release flag, but still deploys and still
  // misses the smoke test.
  let candidate =
    model.new(fn(_, _) {
      Ok(Recommendation(
        output: plan([
          #("migrate", Migrate(2)),
          #("build", Run("build --release")),
          #("deploy", Run("deploy")),
        ]),
        by: Rules("deploy-planner", "2"),
        explanation: RuleFired("plan"),
        signals: [],
        reads: vocabulary.no_reads,
      ))
    })
  let assert [#(_, recorded)] = learning.bundle_tally([judged])
  #(recorded, learning.bundle_replay([example], candidate))
}
```

<!-- prettier-ignore-end -->

## Policies per item, and handing one item over

On a bundle point, an item policy can pre-judge every command before anyone
looks (ADR-0078). Declare facts of one command with `decisions.item_fact`,
build a `decisions/item_policy.ItemPolicy` whose rules answer `PreApprove`,
`PreDeny(reason)`, `NeedsOperator` or `HandTo(point)`, and give the desk its
reader with `decisions.item_policy(desk, under:)`. The pre-judgments are kept
on the first `policy_applied` entry, and the card marks each item.

The point's ordinary policy, the bundle policy, answers over the whole list
as it would be released (pre-denied items left out) and reads seven counts
the library declares on every bundle point: `fact.pending()`,
`pre_approved`, `approved_by_person`, `pre_denied`, `denied_by_person`,
`handed_over` and `overridden`. A bundle with an item still needing a person
never proceeds, so "approving the last item that needs a person releases the
bundle" is a rule over `pending`. A policy may answer `Deny(reason)` on any
point, and nobody passes it: at admission it rejects, and an act that would
leave a denied list is refused with `PolicyDenies` and kept on the record.

The operator judges every item that needs them, explicitly
(`ItemUnjudged` otherwise), and every override of a pre-judgment needs a
reason. `decisions.preview(desk, tx, card, judgment)` says what submitting
would do without writing anything. An item can be handed to a delegate
point the bundle point declares (`decisions.hands_to`), with
`bundle.hand_over` or by the item policy's `HandTo`: the desk's
`handing_over` handler passes the hand-over to `decisions.take` on that
point's desk, which recommends an ordinary occurrence there whose output is
the one command and whose context is the order's. The operators judge the
other items meanwhile. When the delegate occurrence settles, its release
runs no tool: its desk's `returning` handler calls `decisions.returned` on
the bundle in the same transaction, which only records the result. The
bundle is then due at once, and its next wake-up asks the policy again and
releases the list, so the command runs once, with the bundle; a bundle that
settles first recalls its delegates. `learning.policy_tally`,
`learning.deny_tally` and `learning.escalations` measure the policies and the
delegates, apart from the model.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/bundle_policies.gleam#bundle-policies -->
```gleam
import decisions
import decisions/bundle.{type Bundle}
import decisions/fact
import decisions/item_policy.{NeedsOperator, PreApprove}
import decisions/learning
import decisions/memory.{type Tx}
import decisions/policy.{AnyoneHolding, Never, Proceed, When}
import decisions/vocabulary.{
  Correct, Manifest, Reason, Recommendation, RuleFired, Rules, Subject, Trigger,
  Validator,
}
import decisions/wire
import decisions_usage/clinic
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec

/// What the order desk can be told to do.
pub type Command {
  Reply(text: String)
  IssueInvoice(amount: Int)
  ScheduleFollowup(days: Int)
}

fn command() -> wire.Codec(Command) {
  wire.codec(
    codec.union({
      use reply <- codec.variant("reply", of: codec.string(), construct: Reply)
      use invoice <- codec.variant(
        "invoice",
        of: codec.int(),
        construct: IssueInvoice,
      )
      use followup <- codec.variant(
        "followup",
        of: codec.int(),
        construct: ScheduleFollowup,
      )
      codec.match(fn(command) {
        case command {
          Reply(text) -> reply(text)
          IssueInvoice(amount) -> invoice(amount)
          ScheduleFollowup(days) -> followup(days)
        }
      })
    }),
  )
}

/// A fact of one command, which the item policy reads.
fn kind() -> fact.Key(String) {
  fact.text("kind")
}

/// The order point: replies are pre-approved, everything else is the
/// operators'; the list proceeds once nothing needs a person, and an
/// operator may hand an item to `invoice-review`.
pub fn orders() -> decisions.Desk(Bundle(Command), decisions.Bundled, Tx) {
  decisions.desk(
    decisions.bundle_point("order.reply", of: command())
      |> decisions.hands_to("invoice-review")
      |> decisions.item_fact(kind(), fn(command) {
        case command {
          Reply(_) -> "reply"
          IssueInvoice(_) -> "invoice"
          ScheduleFollowup(_) -> "followup"
        }
      }),
    drives: fn(_) {
      decisions.Gated(
        name: "sender",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          let sent =
            list.map(bundle.items(decisions.output(released)), fn(item) {
              vocabulary.item_name(item.0)
            })
          memory.put(tx, "sent", string.join(sent, ","))
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      Ok(
        clinic.well_formed(policy.new(
          1,
          [When(policy.below(fact.pending(), 1.0), Proceed(Never, None))],
          AnyoneHolding("operators"),
        )),
      )
    },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) {
    item_policy.new(
      version: 1,
      rules: [item_policy.When(policy.is(kind(), "reply"), PreApprove)],
      otherwise: NeedsOperator,
    )
    |> result.replace_error("malformed item policy")
  })
  |> decisions.handing_over(
    hand: fn(tx, hand_over) {
      decisions.take(invoice_review(), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, recall) {
      decisions.recall(invoice_review(), tx, recall)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

/// The delegate point: finance judges one command, and its result returns
/// to the order in the same transaction.
pub fn invoice_review() -> decisions.Desk(Command, decisions.Ordinary, Tx) {
  decisions.desk(
    decisions.point("invoice-review", command())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    // The tool of an invoice recommended at this point directly. The
    // release of a handed-over item is its return to the order, and runs
    // no tool here: the order's tool runs the command, once.
    drives: fn(_) {
      decisions.Gated(
        name: "invoicer",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          memory.put(
            tx,
            "invoiced",
            decisions.key_to_string(decisions.occurrence_of(released)),
          )
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("finance"))))
    },
    over: memory.port(),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(orders(), tx, sent)
    |> result.replace(Nil)
    |> result.map_error(decisions.DeskRefused)
  })
}

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

/// The model proposes a reply, an invoice of 1200 and a follow-up; the
/// operator keeps the follow-up and hands the invoice to finance, who
/// corrects it to 1150. It returns what was sent, the bundle tally and
/// what finance did.
pub fn run() -> #(String, learning.BundleTally, learning.Escalations) {
  let store = memory.new()
  let assert Ok(proposed) =
    bundle.new([
      #(named("reply"), Reply("Thanks, invoice attached")),
      #(named("invoice"), IssueInvoice(1200)),
      #(named("followup"), ScheduleFollowup(7)),
    ])
  let assert Ok(_) =
    memory.transaction(store, decisions.recommend_once(
      orders(),
      _,
      key: clinic.key("order-77"),
      expectation: decisions.expectation(
        trigger: Trigger("message", "m-77"),
        about: Subject("customer", "c-4411"),
        recommend_by: decisions.Within(duration.hours(24)),
        tries: clinic.tries(3),
      ),
      proposal: decisions.proposal(
        context: Manifest(
          refs: [vocabulary.Ref("message", "m-77", "1")],
          renderer: "order-1",
        ),
        recommending: Recommendation(
          output: proposed,
          by: Rules("order-model", "1"),
          explanation: RuleFired("order"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  let latest = fn(ref: vocabulary.Ref) { ref.revision }
  // The operator judges every item that needs them in one act: the reply
  // was pre-approved, the follow-up is kept, the invoice goes to finance.
  let assert Ok(decisions.VerdictStands(_)) =
    memory.transaction(store, fn(tx) {
      use card <- result.try(decisions.open(
        orders(),
        tx,
        occurrence: clinic.key("order-77"),
        by: Validator("ana", ["operators"]),
        latest:,
      ))
      decisions.decide_bundle(
        orders(),
        tx,
        card,
        decisions.judging(card)
          |> bundle.keep(named("followup"), reason: None)
          |> bundle.hand_over(named("invoice"), to: "invoice-review"),
      )
    })
  // Finance judges the invoice alone; the order is released in the same
  // transaction.
  let assert Ok(decisions.VerdictStands(_)) =
    memory.transaction(store, fn(tx) {
      use card <- result.try(decisions.open(
        invoice_review(),
        tx,
        occurrence: clinic.key("order-77/invoice/1"),
        by: Validator("bo", ["finance"]),
        latest:,
      ))
      decisions.decide(
        invoice_review(),
        tx,
        card,
        Correct(IssueInvoice(1150), Reason("contract discount", None)),
      )
    })
  // The return only recorded finance's answer. The order is due at once:
  // its next wake-up asks the policy again and releases it, outside
  // finance's transaction.
  let assert Ok(_) =
    memory.transaction(store, decisions.wake(
      orders(),
      _,
      occurrence: clinic.key("order-77"),
    ))
  let assert Ok(order) =
    memory.transaction(store, decisions.read(
      orders(),
      _,
      clinic.key("order-77"),
    ))
  let assert Ok(sent) =
    memory.transaction(store, fn(tx) { Ok(memory.get(tx, "sent")) })
  let assert [#(_, tally)] = learning.bundle_tally([order])
  let assert [#(_, finance)] = learning.escalations([order])
  #(result.unwrap(sent, ""), tally, finance)
}
```

<!-- prettier-ignore-end -->

## Admit a trigger before the model runs

A model can take a while, and a newer event about the same subject can arrive
meanwhile. In the transaction that receives a trigger, call
`decisions.expect` with the trigger's key and an expectation: the trigger, the
subject, the instant a recommendation must exist by, and how many tries may
fail (`decisions.expectation(trigger:, about:, recommend_by: Within(duration), tries:)`,
or `At(instant)`; `decisions.tries(count)` refuses a count below one). From then on a later `happened` supersedes the expected record
before it begins. When the trigger is itself an event the point declares with
`superseded_by`, the same transaction also calls `decisions.happened` for it,
and calls it before `expect`. `happened` first takes a lock per point and
subject (the subject lock), so two such triggers about one subject admitted at
the same moment are handled one after the other and the second supersedes the
first's expectation. In the other order two admissions can deadlock; the store
refuses one with `Contended`, and it is delivered again. A transaction that
calls `expect` without `happened` takes no subject lock.

`expect` answers where the key stands: `Open(attempt)`, `Recommended(first)`
or `Ended(cause)`. A worker tries with `decisions.attempt(key:)`, which gives
the next numbered try, runs the model outside any transaction, and settles the
try with `decisions.settle(attempt:, with:)`: `Recommend(proposal)`,
`Failed(failure)` to try again later, `GaveUp(failure)` to stop early, or
`Abandon(reason)` when the work is moot. The
failure of the last of the expectation's tries ends it as `GaveUp` does.
`decisions.work(desk, in:, key:, try:)` is those three steps, the one
delivery every runtime makes: `attempt` in one transaction of `in`, your
try outside any transaction, `settle` with what it answered in another.
It answers what this delivery did: `Made(attempt:, occurrence:)` when its
settlement wrote the key's live recommendation, which at most one delivery
of a key answers; `Tried(attempt:, outcome:, standing:)` for any other try
it ran and settled, which the record may not keep (a failure, a give-up,
an abandon, a recommendation that began expired, or a try that found the
key already settled); and `Untried(standing:)` when the key was already
recommended or ended and the try did not run. `worked_standing` reads
where the key stands from any of them. An event for a recommendation
belongs to `Made`. The record
keeps at most one failed attempt per try number, so two deliveries of a job
that hold the same number record their failure once, and at most one
recommendation per key: the first stands whatever its number, even beside
another holder's failure of the same number. A delivery that takes its try
after a failure committed holds the next number, and its failure is
recorded as the next attempt. An expectation ends
exactly one way, and never implicitly:

| How it ended | By                                                                         | Then                                                                                                                    |
| ------------ | -------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| Recommended  | `settle` with `Recommend`                                                  | The occurrence begins as usual                                                                                          |
| Lapsed       | its `recommend_by` passing by the store clock                              | `Ended(DeadlinePassed)`; a try taken before it that recommends is kept, starts expired and runs nothing                 |
| Superseded   | `happened` with a declared event about the subject                         | `Ended(Superseded(event))`: a try taken after it never runs, and one taken before it that recommends is not recorded    |
| Abandoned    | `settle` with `Abandon(reason)`, from a fresh or a stale try               | `Ended(Abandoned(reason))`; a try taken before it that recommends is kept, starts expired and runs nothing              |
| Given up     | `settle` with `GaveUp(failure)`, or with `Failed(failure)` on the last try | `Ended(GaveUp(failure))`, with the failure; a try taken before it that recommends is kept, starts expired, runs nothing |

A key has one door. `recommend_once` with the key's expectation and a
proposal writes both in one append on a key that holds nothing, and such a
recommendation is never late, even when its `recommend_by` has passed. On a
key already expected, `recommend_once` is the expectation's redelivery: it
settles the open try with the proposal, answers `OnceRecommended(first)`
or `OnceEnded(cause)` when the key has settled
(`decisions.once_occurrence` turns either into the occurrence or
`EndedBefore(cause)`), and is refused
`ExpectedOtherwise`
for another subject, so it cannot take the key from the expectation's own
redelivery. The proposal names no trigger or subject: the occurrence's are
its expectation's.

A failed try ends nothing while tries are left: `Failed` answers `Open` with
the next try, and when to try again is the delivery layer's choice. The
failure of the last try answers `Ended(GaveUp(failure))`, so no caller counts
attempts. Expected again, a key keeps the tries it was first given.
`model.repeat_may_differ(cause)` says whether repeating the same call could
answer differently; it says nothing about the expectation.

In the example below a statement line is expected when it arrives, and a
corrected statement for the same company later supersedes it. A statement line
is not an event the point declares, so its transaction calls `expect` alone. The
classifier's job runs through `work`, and a line with nothing left to refund
answers `Abandon`, which ends the key and writes no failure. A record that
has been expected and not yet recommended has the head status `pending`; `decisions_postgres/queue.pending` lists them, oldest first.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/expect_then_recommend.gleam#expect-then-recommend -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/model
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Classifier, Manifest, Receipt, Recommendation, Ref, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/result
import gleam/time/duration

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point() |> decisions.superseded_by("statement_corrected"),
    drives: fn(_) { clinic.refund_fee() },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("finance"))))
    },
    over: memory.port(),
  )
}

/// The transaction that receives a statement line: it expects the
/// recommendation, due within a day, before the classifier's job is
/// queued.
pub fn receive(store: Memory, fee: String) -> Result(Nil, decisions.Refusal) {
  memory.transaction(store, decisions.expect(
    desk(),
    _,
    key: clinic.key("refund:" <> fee),
    expectation: decisions.expectation(
      trigger: Trigger(kind: "statement_line", id: fee),
      about: clinic.clinica_x,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: clinic.tries(3),
    ),
  ))
  |> result.replace(Nil)
}

/// The transaction that receives a corrected statement.
pub fn correct(
  store: Memory,
) -> Result(List(decisions.Key), decisions.Refusal) {
  memory.transaction(store, decisions.happened(
    desk(),
    _,
    "statement_corrected",
    about: clinic.clinica_x,
  ))
  |> result.map(fn(superseded) { superseded.not_begun })
}

/// What the classifier says about a statement line.
pub type Classified {
  /// It recommends refunding this much.
  Refunds(cents: Int)
  /// It could not classify the line.
  Down(model.Failure)
  /// The fee was paid back another way meanwhile: nothing is owed.
  AlreadyRefunded
}

/// The classifier's job: `work` takes the key's try in one transaction,
/// runs the classifier outside any transaction, and settles the try with
/// what it answered in another. It answers `Made(attempt:, occurrence:)`
/// when this delivery's refund recommendation was written,
/// `Tried(attempt:, outcome:, standing:)` for any other classification it
/// ran, and `Untried(standing:)` when the key was no longer open: a key
/// whose expectation ended answers `Untried(Ended(cause))`, and the
/// classifier never runs. A failure with
/// tries left leaves the key `Open` for the next delivery; the failure of
/// the last ends it `GaveUp(failure)`. A line with nothing left to refund
/// is abandoned: the key ends `Abandoned(reason)` and no failure is
/// written.
pub fn classify(
  store: Memory,
  fee: String,
  classifier: fn(String) -> Classified,
) -> Result(decisions.Worked(Refund), decisions.Refusal) {
  decisions.work(
    desk(),
    in: memory.transaction(store, _),
    key: clinic.key("refund:" <> fee),
    try: fn(_) {
      case classifier(fee) {
        Refunds(cents:) ->
          decisions.Recommend(decisions.proposal(
            context: Manifest(refs: [], renderer: "refund-1"),
            recommending: Recommendation(
              output: Refund(fee:, cents:),
              by: Classifier(name: "refund-classifier", version: "v5"),
              explanation: Receipt(Ref("classifier", fee, "1")),
              signals: [],
              reads: vocabulary.no_reads,
            ),
          ))
        Down(failure) -> decisions.Failed(failure)
        AlreadyRefunded -> decisions.Abandon("the fee was already refunded")
      }
    },
  )
}

```

<!-- prettier-ignore-end -->

## A deadline of the occurrence's own

An expectation has two deadlines. Its `recommend_by` ends the expectation: by
then a recommendation must exist. Its decision deadline, set with
`decisions.decided_by(expectation, at:)`, bounds the decision of the
occurrence that follows; without it the expectation does not bound the
decision. A point's `valid_for` counts from the recommendation, and
`decisions.valid_until(proposal, at:)` gives a proposal a deadline of its own.
When an occurrence must end at an instant the application knows when it
admits the trigger, such as the close of a customer's 24-hour service window,
give it as both: `recommend_by: At(closes)` and `decided_by(at: closes)`. The
recommendation carries the earliest of the point's validity, the decision
deadline and the proposal's; a deadline never moves later. One wake-up
expires the record at its deadline, with cause `DeadlinePassed`, decided by
the store clock whether or not the wake-up was delivered on time.

| At or after the deadline                                                              | Result                                                                                                                                      |
| ------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| Once recommended: a verdict, a showing, a note                                        | Refused with `NotAwaiting`, as for a point's validity                                                                                       |
| The wake-up, nothing recommended yet                                                  | The record expires with `DeadlinePassed`; one settlement notice; `wake` answers `LapsedBefore(pending)`                                     |
| `happened` with a declared event, nothing recommended yet                             | The record expires with `DeadlinePassed` rather than superseded, and is reported in `not_begun`; a later recommendation is recorded expired |
| `read`, `open` and the other verbs that need an occurrence, before any recommendation | Refused with `EndedBefore(DeadlinePassed)`; nothing written                                                                                 |
| `expect`, `attempt` or `settle` before any recommendation                             | `Ok(Ended(DeadlinePassed))`; the expiry is written with its notice if no wake-up wrote it yet. The admitting transaction commits            |
| `settle` with `Recommend`, from a try taken before                                    | Recorded and expired at once; no policy runs, nothing is shown                                                                              |

A deadline ends the wait for a decision, not a hold: an output accepted
before the deadline and held is still released when its hold ends, as with a
point's validity. If nothing may happen after the deadline, check it in the
gated tool's guard or the release check.

A record admits one settlement notice, from whichever write ended it, and
both runtimes hand it to the point's follower. What the follower reads
depends on when the notice is delivered: before a late recommendation
commits, `decisions.read_record` answers `NotBegun` with the ending as
its cause (`decisions.read` refuses with `EndedBefore(cause)`); after, it
answers `Begun` with the expired occurrence. A later recommendation admits
no second notice. Read late outputs from the records, not from the notices.

The record not begun is due at its `recommend_by`:
`decisions_postgres/queue.pending` reports it in `due`. See
[ADR 0093](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0093-an-expectation-has-two-deadlines.md#adr-0093)
for why an expectation has two deadlines.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/deadline_per_occurrence.gleam#deadline-per-occurrence -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Agent, Manifest, Recommendation, RuleFired, Subject, Trigger,
}
import decisions/wire
import decisions_usage/clinic
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

pub fn desk() -> decisions.Desk(String, decisions.Ordinary, Tx) {
  decisions.desk(
    // No validity of its own: each draft carries its window.
    decisions.point("reply.draft", wire.text()),
    drives: fn(_) {
      decisions.Gated(
        name: "send",
        guard: fn(_, _) { Ok([]) },
        execute: fn(_, _) { Ok(Nil) },
      )
    },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("support"))))
    },
    over: memory.port(),
  )
}

/// The transaction that stores the customer's message expects the draft,
/// due when the service window closes.
pub fn receive(
  store: Memory,
  message: String,
  written_at: Timestamp,
) -> Result(Nil, decisions.Refusal) {
  let closes = timestamp.add(written_at, duration.hours(24))
  memory.transaction(store, decisions.expect(
    desk(),
    _,
    key: clinic.key("reply:" <> message),
    expectation: decisions.expectation(
      trigger: Trigger(kind: "message", id: message),
      about: Subject("party", "ana"),
      recommend_by: decisions.At(closes),
      tries: clinic.tries(3),
    )
      |> decisions.decided_by(at: closes),
  ))
  |> result.replace(Nil)
}

/// The model's draft, settled as the key's try, keeps the deadline the
/// expectation carries. The try is taken first; the model runs between the
/// two transactions.
pub fn draft(
  store: Memory,
  message: String,
  text: String,
) -> Result(decisions.Standing(String), decisions.Refusal) {
  let key = "reply:" <> message
  use standing <- result.try(
    memory.transaction(store, decisions.attempt(desk(), _, key: clinic.key(key))),
  )
  case standing {
    decisions.Open(try) ->
      memory.transaction(store, decisions.settle(
        desk(),
        _,
        attempt: try,
        with: decisions.Recommend(decisions.proposal(
          context: Manifest(refs: [], renderer: "reply-1"),
          recommending: Recommendation(
            output: text,
            by: Agent(kind: "reply", version: "1"),
            explanation: RuleFired("draft"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        )),
      ))
    decisions.Recommended(_) | decisions.Ended(_) -> Ok(standing)
  }
}

```

<!-- prettier-ignore-end -->

## An effect outside the database

The gated tool never calls the provider. It writes an instruction beside the
release, in the release's transaction; a worker performs it under the
release key; `report` records whether it was performed, not performed, or is
uncertain. An uncertain effect is settled by looking it up by that key, never
by retrying blindly.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/provider_effect.gleam#provider-effect -->
```gleam
import decisions.{type Gated, Gated}
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/vocabulary.{
  type Effect, Agent, Approve, Manifest, NotPerformed, Performed, Recommendation,
  Ref, RunAnswer, Trigger, Uncertain,
}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point
import gleam/int
import gleam/option
import gleam/result
import gleam/time/duration

/// The tool writes the instruction; the release's key is the idempotency
/// key the provider will be sent.
pub fn instruct() -> Gated(Refund, Tx) {
  Gated(
    name: "refund_at_provider",
    guard: fn(_, _) { Ok([]) },
    execute: fn(tx, released) {
      let refund: Refund = decisions.output(released)
      memory.put(
        tx,
        "instruction:" <> decisions.release_key(released),
        decisions.key_to_string(decisions.occurrence_of(released))
          <> "|"
          <> int.to_string(refund.cents),
      )
      Ok(Nil)
    },
  )
}

pub fn desk() -> decisions.Desk(Refund, decisions.Ordinary, Tx) {
  decisions.desk(
    clinic.refund_point(),
    drives: fn(_) { instruct() },
    under: fn(_) { Ok(first_point.always_ask()) },
    over: memory.port(),
  )
}

/// What the provider said, as the worker saw it.
pub type Answer {
  Paid(receipt: String)
  Declined(reason: String)
  NoAnswer
}

/// The worker, after calling the provider under the release's key: it
/// reports what became of the release. An unknown outcome is recorded as
/// uncertain; a later lookup by the same key settles it with another
/// report.
pub fn record(
  store: Memory,
  id: decisions.Key,
  key: String,
  answer: Answer,
) -> Result(Effect, decisions.Refusal) {
  let effect = case answer {
    Paid(receipt:) -> Performed(Ref("provider.receipt", key, receipt))
    Declined(reason:) -> NotPerformed(reason)
    NoAnswer -> Uncertain("the provider did not answer within 10 s")
  }
  memory.transaction(store, decisions.report(desk(), _, occurrence: id, effect:))
  |> result.replace(effect)
}

```

<!-- prettier-ignore-end -->

## Show a person the same context the model had

One reader function builds the model's typed context and the card's. The
model's reads are captured as evidence before it sees them, so after the world
changes the card still shows what the model had and flags what changed.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/same_context.gleam#same-context -->
```gleam
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/model.{type Reader, type Sources, Sources}
import decisions/occurrence
import decisions/view.{type View}
import decisions/vocabulary.{
  type Manifest, type Ref, Manifest, ModelCall, Receipt, Recommendation, Ref,
  Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import decisions_usage/first_point
import gleam/result
import gleam/time/duration

/// What the billing model needs to decide a refund.
pub type Dossier {
  Dossier(message: String, balance: String)
}

/// The one function that reads the context: the model and the card both
/// get their `Dossier` from it.
pub fn read_dossier() -> Reader(Dossier) {
  fn(context: Manifest, sources: Sources) {
    use message <- result.try(case context.refs {
      [ref, ..] -> sources.resolve(ref)
      [] -> Error(model.failure(model.Declined("the context names no message")))
    })
    use balance <- result.try(sources.read("balance", "ana"))
    Ok(Dossier(message:, balance:))
  }
}

pub fn billing_model() -> model.Model(Refund) {
  model.over(read_dossier(), fn(dossier: Dossier) {
    let cents = case dossier.balance {
      "overdue 80.00" -> 8000
      _ -> 0
    }
    Ok(Recommendation(
      output: Refund(fee: "late-fee-2026-10", cents:),
      by: ModelCall(configuration: "billing-llm", version: "2026-11"),
      explanation: Receipt(Ref("llm_call", "call-7", "1")),
      signals: [],
      reads: vocabulary.no_reads,
    ))
  })
}

/// Sources in production: a context reference resolves from the store, and
/// a read is captured as evidence before the model sees it.
pub fn live(store: Memory, balance: fn() -> Result(String, String)) -> Sources {
  Sources(
    resolve: fn(ref: Ref) {
      memory.transaction(store, memory.get(_, "message:" <> ref.id))
      |> result.replace_error(
        model.failure(model.ReadFailed(ref.kind, ref.id, "no such message")),
      )
    },
    read: fn(name, argument) {
      memory.transaction(store, model.capture(
        memory.evidence(),
        _,
        name:,
        argument:,
        fetch: balance,
      ))
      |> result.map_error(model.ReadFailed(name, argument, _))
      |> result.map_error(model.failure)
    },
  )
}

/// What the record holds, by reference: the content as it was read, in
/// the caller's transaction.
pub fn recorded(tx: Tx) -> fn(Ref) -> Result(String, model.Failure) {
  fn(ref: Ref) {
    case ref.kind {
      "message" ->
        memory.get(tx, "message:" <> ref.id) |> result.replace_error(Nil)
      _ -> memory.evidence().get(tx, ref) |> result.replace_error(Nil)
    }
    |> result.replace_error(model.failure(model.NotRecorded(ref.kind, ref.id)))
  }
}

/// Felipe's card: the same `Dossier` the model had, and the document a
/// page renders, with each input as read and what changed since.
pub fn card(
  store: Memory,
  id: decisions.Key,
  latest: fn(Ref) -> String,
) -> Result(#(Dossier, View(Refund)), decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    use card <- result.try(decisions.open(
      first_point.desk(),
      tx,
      occurrence: id,
      by: clinic.felipe,
      latest:,
    ))
    use dossier <- result.try(
      view.context(
        decisions.shown(card),
        with: read_dossier(),
        content: recorded(tx),
      )
      |> result.map_error(fn(failure) {
        decisions.Unreadable(model.describe(failure.cause))
      }),
    )
    Ok(#(dossier, view.of(card, content: recorded(tx))))
  })
}

```

<!-- prettier-ignore-end -->

## The card as a typed document

The card crosses a process boundary as a `decision-card.v1` JSON document:
exactly the encoding of `view.codec`, which carries the document's JSON Schema
and the output's. A client with none of the point's code can show it and send a
verdict back; a client with the same codec decodes it typed.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/card_document.gleam#card-document -->
```gleam
import decisions
import decisions/memory
import decisions/view.{type View}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point
import gleam/result
import json/blueprint/codec

/// The schema a server publishes for its cards, as JSON text.
pub fn card_schema() -> Result(String, codec.SchemaError) {
  codec.schema_json(view.codec(clinic.refund_point() |> decisions.codec))
}

/// The server's side: the card as JSON text.
pub fn serve(card: decisions.Card(Refund)) -> Result(String, String) {
  view.of(card, content: fn(ref) { Ok("message " <> ref.id) })
  |> codec.encode_json(view.codec(decisions.codec(clinic.refund_point())), _)
  |> result.map_error(codec.describe_encode_error)
}

/// A client's side: the same document, decoded typed.
pub fn read(text: String) -> Result(View(Refund), String) {
  codec.decode_json(view.codec(decisions.codec(clinic.refund_point())), text)
  |> result.map_error(codec.describe_decode_error)
}

```

<!-- prettier-ignore-end -->

## A point's codec, and what copying it costs

A point holds its output codec, and a point is copied wherever its desk goes.
A copy between processes does not keep sharing, so whatever a codec captures is
copied once per closure that holds it. These are the places where decisions
copies your values:

- `decisions_postgres`: the wake and settlement workers hold your wakers and
  followers, and so your desks and points, in the closure of every Grind job.
  Grind copies that closure several times per job.
- `decisions_otp`: the runtime's processes hold the same values in their state,
  which is copied each time one of them starts or restarts.
- `decisions_otp`: `isolated.model` runs your `Model` in a new process for each
  call, held to a deadline and a heap limit you give it, and `replay.replay` runs it in a new process for each share. Either way
  the model, and every heap term its function captures, is copied each time.
  Keep the model small: build heavy heap terms, such as the codec of a
  structured model answer, inside the model's function rather than capturing
  them. A binary larger than 64 bytes, such as a long prompt, is
  reference-counted and shared, so capturing it is cheap.
- `view.codec(output)` holds about twelve copies of the point's codec when it is
  copied. Build it where a card is encoded or decoded, and do not keep it in
  state that travels.

From core 0.1.1, a codec built with `wire.codec` holds only the json_blueprint
codec it was given, and one built with `wire.plain` holds only its encoder and
decoder. In 0.1.0, `wire.codec` also holds a rendered schema and two closures
over the codec. The core requires `json_blueprint >= 4.0.0 and < 5.0.0`, whose
combinator codecs copy at about their own size; the integrations take the
range through the core.

To guard what a point costs, assert in a test the bytes a send copies,
`erts_debug:flat_size(Term)` times the word size, for the term that travels, such as
`decisions.waker(desk)`. For how to write a codec that stays small (generated
or combinator, and where to build child codecs), follow json_blueprint's
[codec practice](https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md).
[ADR-0057](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0057-a-codec-holds-what-it-was-built-from.md#adr-0057)
records decisions' part and the measurements.

## Learn and replay

Agreement and accuracy are folds over records, per recommender version. An
occurrence is judged when people let an output through; an approval lets
through the output that stands, a correction its own output, and a rejection
nothing. Each recorded occurrence exports as a self-contained example, and a
candidate model runs on the examples alone, with no network and no gated
tool.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/replay.gleam#replay -->
```gleam
import decisions
import decisions/learning.{type Replay, Archive}
import decisions/memory.{type Tx}
import decisions/model.{type Model}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{
  type Manifest, type Ref, Approve, Correct, Manifest, Reason, Recommendation,
  Ref, RuleFired, Rules, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import decisions_usage/first_point
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp

/// A rule that refunds the whole fee whose statement line it reads.
pub fn whole_fee(version: String) -> Model(Refund) {
  model.new(fn(context: Manifest, sources: model.Sources) {
    use line <- result.try(
      list.first(context.refs)
      |> result.replace_error(
        model.failure(model.Declined("no statement line")),
      ),
    )
    use text <- result.try(sources.resolve(line))
    let cents = int.parse(text) |> result.unwrap(0)
    let cents = case version {
      // Version 2 refunds half of anything above R$100.
      "2" if cents > 10_000 -> cents / 2
      _ -> cents
    }
    Ok(Recommendation(
      output: Refund(fee: line.id, cents:),
      by: Rules(name: "whole-fee", version:),
      explanation: RuleFired("refund-the-line"),
      signals: [],
      reads: vocabulary.no_reads,
    ))
  })
}

/// Export what was decided, then score a candidate on it.
pub fn score(
  recorded: List(Occurrence(Refund)),
  candidate: Model(Refund),
  lines: model.Resolver,
) -> Result(Replay, learning.ExportError) {
  let archive =
    Archive(
      render: fn(_) { Ok("refund-1") },
      reads: fn(_) { [] },
      content: lines,
    )
  let now = timestamp.from_unix_seconds(4_000_000_000)
  use examples <- result.map(
    list.try_map(recorded, learning.example(_, as_of: now, from: archive)),
  )
  learning.replay(examples, candidate, same: fn(a, b) { a == b })
}

```

<!-- prettier-ignore-end -->

`decisions_otp/replay` spreads a replay over every core with the same tally.
`learning.answer(example, candidate)` returns what the candidate answered on
one example, in that same world, for a metric of your own.

`learning.example_to_json` writes `decision-example.v2`. Every document has
the same members; the last six hold a bundle's per-item supervision: the
item policy's version (`null` when none pre-judged the list) and its
pre-judgments, where each item stands, every reason a person gave for an
item, the hand-overs people made and the delegates' returns (ADR-0080). A
member with nothing to say is an empty array, each fact is written once,
and who judged at a delegate point is tagged as a person or as the point.

## Run it on the BEAM

`decisions_otp/runtime` is a supervisor you add to your tree. It delivers what
the record says is owed and keeps nothing a kill could lose:

| Process     | Owns                                                | Killed: what is lost                                                                          |
| ----------- | --------------------------------------------------- | --------------------------------------------------------------------------------------------- |
| Sweeper     | Delivering due wake-ups                             | Nothing: a wake-up leaves the backlog in the transaction that acts on it                      |
| Dispatcher  | Delivering each settlement to its point's follower  | Nothing: a notice is marked delivered in the follower's transaction                           |
| Workers     | Turning one trigger at a time into a recommendation | Nothing: the claim dies with the worker and `recommend_once` makes a second delivery harmless |
| Store owner | Every row of the in-memory store                    | Everything: a restarted store is empty, so the runtime restarts with it                       |

The store goes first under a `RestForOne` supervisor and the runtime after it,
configured at every start from the store's current handle:

<!-- prettier-ignore-start -->

<!-- snips: integrations/decisions_otp/test/wiring_example.gleam#otp-runtime -->
```gleam
/// The refund point, its gated tool, and what follows a settlement.
pub fn refund_desk() -> decisions.Desk(String, decisions.Ordinary, store.Tx) {
  decisions.desk(
    decisions.point("billing.fee_refund", wire.text()),
    drives: fn(_) {
      decisions.Gated(
        name: "refund",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          // The gated tool's write commits with the verdict that released it.
          store.add(tx, "refunds", decisions.output(released))
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      policy.new(version: 1, rules: [], otherwise: AnyoneHolding("finance"))
      |> result.replace_error("the policy is malformed")
    },
    over: store.port(),
  )
}

/// What follows a settled refund: here, a row in the same transaction. A
/// record that ended before it began (superseded, or lapsed at its own
/// deadline) is handed over too, and asks nothing of this follower.
pub fn tell_the_customer(
  tx: store.Tx,
  record: decisions.Record(String),
) -> Result(Nil, decisions.HandlerFailure) {
  case record {
    decisions.Begun(refund) -> {
      store.add(
        tx,
        "outbox",
        "your refund " <> decisions.key_to_string(refund.id) <> " is settled",
      )
      Ok(Nil)
    }
    decisions.NotBegun(_) -> Ok(Nil)
  }
}

/// The application's tree: the store first, then the runtime that
/// delivers its wake-ups, settlements and triggers. `RestForOne`: if the
/// store's owner exits (losing everything), the runtime restarts with it
/// and takes a fresh handle.
pub fn start(
  name: store.Name,
  control: runtime.Control,
) -> Result(actor.Started(supervisor.Supervisor), actor.StartError) {
  supervisor.new(supervisor.RestForOne)
  |> supervisor.add(store.supervised(store.defaults(), named: name))
  |> supervisor.add(
    // Configured at each start, from the store's current handle.
    runtime.supervised_from(fn() {
      use s <- result.map(
        store.named(name) |> result.replace_error("the store is not running"),
      )
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(refund_desk(), settled: tell_the_customer)],
          work: fn(_trigger) { Ok(runtime.Done) },
        ),
        name: "refunds",
        control: Some(control),
      )
    }),
  )
  |> supervisor.start
}
```

<!-- prettier-ignore-end -->

A follower returns `decisions.HandlerFailure`, and `decisions.handling` turns it
into one of four answers both runtimes act on: `Redeliver` contention without
counting it; `Backoff` after your own failure, a raise, a conflict, an
unreadable policy, a failed consult or a tool that was unsure, and count it;
`SetAside` what needs an operator; `Drop` a job whose occurrence moved on.
After 20 counted failures the job is set aside. A `work` try that fails is
not counted: it is delivered again, and the expectation's tries end the key.
A crashed runtime transaction
is delivered again uncounted; a handler that raises is counted. The store's
commits are seen whole by every reader, and `restart` keeps every
acknowledged commit. A `Control`
pauses and resumes delivery. `runtime.submit` admits a trigger: it expects the
key and queues its job once, and a job set aside abandons its key.
`decisions_otp/isolated.try` is the try of a model run in a process of its own
with a deadline it cannot ignore, for `decisions.work`. The
in-memory store loses everything when its owner stops; use it for tests and
for deployments that accept that. See the
[package README](https://github.com/gleam-dream/decisions/blob/main/integrations/decisions_otp/README.md).

## Run it on PostgreSQL

You own the pool, Grind and the migration. In this order: run `migrate`; build
the store over a Grind handle by name and the desks over the store's port; put
the workers built from the desks on Grind's configuration; start Grind in your
supervision tree; then run `sweep`, which gives every pending wake-up and
undelivered notice a job.

<!-- prettier-ignore-start -->

<!-- snips: integrations/decisions_postgres/test/wiring/postgres_wiring.gleam#postgres-wiring -->
```gleam
import decisions_postgres

/// The running pieces an application keeps.
pub type Wired {
  Wired(
    db: decisions_postgres.Pool,
    refunds: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
    store: decisions_postgres.Store,
  )
}

/// At deploy time, with a role that may own DDL: bring the tables up to
/// date before any worker polls. Here on a pool of its own, closed after.
pub fn migrate_at_deploy(pool: pog.Config) -> Result(Nil, String) {
  let pool = pog.Config(..pool, pool_name: process.new_name("migrate"))
  use started <- result.try(
    pog.start(pool) |> result.replace_error("no database to migrate"),
  )
  let migrated =
    decisions_postgres.migrate(decisions_postgres.pool(pool.pool_name))
    |> result.map_error(decisions_postgres.describe_migrate_error)
  process.unlink(started.pid)
  process.kill(started.pid)
  migrated
}

/// Start-up, after the migration: (1) a Grind handle by name, valid before
/// Grind runs; (2) the store over it and the desks over the store's port;
/// (3) Grind's configuration with the wake and settlement workers, which
/// must be registered before Grind starts; (4) Grind in the application's
/// supervision tree; (5) `sweep`, so every pending wake-up and notice has
/// a job.
pub fn start(pool: pog.Config) -> Result(Wired, String) {
  let name = process.new_name("app_grind")
  let jobs = grind.named(name)
  let store =
    decisions_postgres.new(jobs)
    |> decisions_postgres.with_name("billing")
    |> decisions_postgres.following("billing.fee_refund")
  let refunds =
    decisions.desk(
      decisions.point("billing.fee_refund", wire.text()),
      drives: refund_tool,
      under: fn(_) {
        policy.new(version: 1, rules: [], otherwise: AnyoneHolding("finance"))
        |> result.replace_error("the policy is malformed")
      },
      over: decisions_postgres.port(store),
    )
  let config =
    grind.new(pool)
    |> grind.with_worker(
      decisions_postgres.wake_worker(store, [decisions.waker(refunds)]),
    )
    |> grind.with_worker(
      decisions_postgres.settlement_worker(store, [
        #("billing.fee_refund", notify_customer),
      ]),
    )
    |> grind.with_startup_migration
  use _ <- result.try(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(grind.supervised(config, name))
    |> supervisor.start
    |> result.replace_error("the supervision tree did not start"),
  )
  // Grind owns the pool; the package reaches it by its name.
  let db = decisions_postgres.pool(pool.pool_name)
  use _ <- result.try(
    decisions_postgres.sweep(store, db)
    |> result.replace_error("the sweep could not read the store"),
  )
  Ok(Wired(db:, refunds:, store:))
}

```

<!-- prettier-ignore-end -->

Run each verb through `decisions_postgres.transaction`, `transaction_with` (a
body that also fails with your own error). They take
the pool (`decisions_postgres.pool(name)`) and hand the body a `Tx`, the only
value the port accepts, so a verb can never run outside a transaction, where
its lock, the gated tool's writes and the release would commit apart; and no
helper can be handed a transaction, so none commits one early. Your own statements in the same
transaction run on `decisions_postgres.connection(tx)`. The transaction runs at
`READ COMMITTED`; the port refuses another isolation level with `Conflict`,
because the subject lock relies on each statement seeing what the lock's
previous holder committed. The adapter's guarantees rest on the
database: an advisory lock on an id that does not exist yet, a savepoint around
the gated tool, a unique index that refuses a second release, a foreign key
that refuses a gap, and a trigger that refuses any change to an entry. A follower's failure is handled by the same four answers, with the same 20
attempts; a raising follower is counted, and a job that keeps being snoozed is
set aside after `with_snooze_limit`, never dropped. `deliver_due` and
`deliver_notices` deliver what is due now through the workers' own code paths,
for tests and operators. Run the application as a role that does not own the
tables, with the grants the package README lists: the append-only rule holds
against every such role. An occurrence id and a point name are at most 255
bytes. A wait for a contended occurrence's lock ends after 4 seconds as
contention (`with_lock_timeout`, with a `store.LockTimeout` of at least one
millisecond), before `pog`'s connection checkout limit
would report it as an unknown outcome. `decisions_postgres/queue` reads queue pages, counts, summaries and
pages of a point's occurrences from heads alone, each on one index.
`decisions_postgres/live` forwards `NOTIFY` hints; `subscribe` is acknowledged
and returns the listener's process to monitor, and the listener reconnects when
its connection drops. A client that must not miss a change also polls
`queue.positions`. `decisions_postgres/trigger` admits a trigger with
`submit`, which expects the key and admits its Grind job once, and works it
with a Grind worker that runs `decisions.work` and hands the application
each delivery's answer to observe; a job given up abandons its key. See the [package README](https://github.com/gleam-dream/decisions/blob/main/integrations/decisions_postgres/README.md)
for the schema.

## A Fabric agent as the recommender

When the recommender is a [Fabric](https://hexdocs.pm/fabric/) agent, its
tools run in Fabric's processes, not under `model.run`. The finished run's
record holds every call with its arguments and the result its model
received, and `decisions_fabric` reads it as `decisions` reads a model: each
call of a tool you list whose result reached the model (`Succeeded`, or
`Reconciled`, once a model attempt was started with it) is a read named `model.reference(tool, arguments, result)`,
once, in the order first received, with the arguments compared as Fabric
compares a `tool.read` call. A failed call is not a read, nor is a
delegation: a sub-agent's run reads for itself. Fabric 0.8 answers a
`tool.read` tool's repeated question from its first result, so a run holds one
content per read; a record that still gives one read two contents (a
`tool.bind` tool, a run a Fabric 0.7 node touched, a reconciliation followed
by a fresh result) is `model.Contradicted`.

The job that admits a finished run asks `decisions_fabric.outcome` what to
settle the key's try with, and computes its signals from the same reads, each with its
content, finding one by its tool and `decisions_fabric.argument`. In the same step, and in the transaction that settles the
try, it keeps every read's content as evidence, so the card
and the export resolve the record after Fabric drops the run; the
recommendation names the run in its explanation (`RunAnswer`, or `RunAction`
for a handed-over call):

<!-- prettier-ignore-start -->

<!-- snips: integrations/decisions_fabric/test/admit_example.gleam#fabric-admit -->
```gleam
import decisions_fabric

/// What became of a finished run.
pub type Admitted {
  Recommended(Occurrence(String))
  FailedAttempt(List(FailedAttempt))
}

/// Admit a run that finished: what its model received, kept as evidence,
/// and its answer recommended; or, for a run that did not answer, the
/// failed attempt with the reads it received, kept the same way. The run
/// is the key's one try, so its expectation allows one: a failed run ends
/// it, and a delivery again finds it ended and writes nothing. Safe to
/// deliver again.
pub fn admit(
  store: Memory,
  evidence: Evidence(Tx),
  snapshot: run.Snapshot(String),
) -> Result(Admitted, String) {
  let reads = [decisions_fabric.read(balance())]
  use received <- result.try(
    decisions_fabric.received(snapshot, reads:)
    |> result.replace_error("the run has not finished"),
  )
  use key <- result.try(
    decisions.key(key(snapshot))
    |> result.replace_error("the run's key is no key"),
  )
  use one <- result.try(
    decisions.tries(1) |> result.replace_error("one try is a try"),
  )
  let trigger = Trigger("run", run.id_to_string(snapshot.run))
  let about = Subject("account", "acme")
  memory.transaction(store, fn(tx) {
    let expectation =
      decisions.expectation(
        trigger:,
        about:,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: one,
      )
    use standing <- result.try(
      decisions.expect(desk(), tx, key:, expectation:)
      |> result.map_error(decisions.describe),
    )
    use standing <- result.try(case standing {
      decisions.Open(attempt) -> {
        use outcome <- result.try(
          decisions_fabric.outcome(
            received,
            output: answer,
            by: teller,
            signals:,
            proposing: fn(recommendation) {
              decisions.proposal(context:, recommending: recommendation)
            },
            keeping: evidence,
            in: tx,
          )
          |> result.map_error(fn(failed: decisions_fabric.EvidenceFailed) {
            failed.reason
          }),
        )
        // A run that did not answer, or read one question twice with two
        // contents, is a failed try; with one try, the expectation ends.
        decisions.settle(desk(), tx, attempt:, with: outcome)
        |> result.map_error(decisions.describe)
      }
      decisions.Recommended(_) | decisions.Ended(_) -> Ok(standing)
    })
    case standing {
      decisions.Recommended(known) -> Ok(Recommended(known))
      decisions.Open(_) | decisions.Ended(_) ->
        case decisions.read_record(desk(), tx, key:) {
          Ok(decisions.NotBegun(pending)) -> Ok(FailedAttempt(pending.attempts))
          _ -> Error("the run's key holds no failed attempt")
        }
    }
  })
}

/// The signals, from the reads the recommendation carries: the balance
/// the agent read for acme, named by the argument the record gives that
/// read, and decoded with the tool's output codec. An agent that did not
/// read it reports no signal.
fn signals(received: List(#(Ref, String))) -> Facts {
  {
    use acme <- result.try(decisions_fabric.argument(balance(), "acme"))
    use #(_, content) <- result.try(
      list.find(received, fn(read) {
        { read.0 }.kind == "balance" && { read.0 }.id == acme
      }),
    )
    codec.decode_json(tool.output_codec(balance()), content)
    |> result.replace_error(Nil)
  }
  |> result.map(fn(balance) { [fact.set(acme_balance(), balance)] })
  |> result.unwrap([])
}

/// The run's answer as the point's output, or the cause it has none.
fn answer(ended: run.Outcome(String)) -> Result(String, model.Cause) {
  case ended {
    run.Completed(answer:) -> Ok(answer)
    _ -> Error(model.ProviderFailed("teller", run.describe_outcome(ended)))
  }
}

```

<!-- prettier-ignore-end -->

A candidate agent replays an exported example through the same rule: bind its
read tools with `decisions_fabric.answered` over the example's sources, and
turn its finished run into the model's answer with `decisions_fabric.replayed`,
which asks the record again for every read the agent asked and fails with
`NotRecorded` where it holds none. `learning.replay` then lists that example
as unanswered instead of scoring an answer the model gave without its reads:

<!-- prettier-ignore-start -->

<!-- snips: integrations/decisions_fabric/test/admit_example.gleam#fabric-replay -->
```gleam
import decisions/learning
import fabric
import fabric/agent.{type Agent}
import fabric/store.{type Store}
import gleam/option.{None}

/// A candidate Fabric agent as a `decisions` model, for `learning.replay`:
/// its read tools answer from the example it is given (`answered`), and a
/// read the record does not hold fails it with `NotRecorded`, so the
/// replay lists the example as unanswered instead of scoring a guess.
pub fn candidate(
  runs: Store,
  agent: fn(model.Sources) -> Agent(Nil, String),
) -> model.Model(String) {
  model.new(fn(_context, sources) {
    let within = duration.seconds(10)
    let assert Ok(handle) =
      fabric.start(
        runs,
        agent(sources),
        id: run.new_id(),
        context: Nil,
        prompt: "What is the balance?",
        correlation: None,
      )
    let _ = fabric.await(handle, within:)
    let assert Ok(snapshot) = fabric.snapshot(handle)
    use received <- result.try(
      decisions_fabric.received(snapshot, reads: [
        decisions_fabric.read(balance()),
      ])
      |> result.replace_error(model.failure(model.Deadline(within))),
    )
    use output <- result.map(decisions_fabric.replayed(
      received,
      by: sources,
      output: answer,
    ))
    vocabulary.Recommendation(
      output:,
      by: Agent(kind: "teller", version: "2"),
      explanation: vocabulary.RunAnswer(run.id_to_string(snapshot.run)),
      signals: [],
      reads: vocabulary.no_reads,
    )
  })
}

/// How a candidate scores against the recorded examples.
pub fn score(
  examples: List(learning.Example(String)),
  candidate: model.Model(String),
) -> learning.Replay {
  learning.replay(examples, candidate, same: fn(a, b) { a == b })
}
```

<!-- prettier-ignore-end -->

See the
[package README](https://github.com/gleam-dream/decisions/blob/main/integrations/decisions_fabric/README.md)
and [ADR-0091](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0091-a-fabric-runs-reads-are-derived-from-its-record.md#adr-0091).

## Run a record's rules in your own runtime

A runtime whose own rules are pure functions of its state, the time and an
input cannot call a desk, which reads its clock and writes through a port in a
transaction. `decisions.turn` gives it the same rules for one record of an
ordinary point: it takes the point, the policy current now, the key, the
record's entries, the time and one `Input`, and answers the entries to add and
what is owed outside, an `Owed`: `Release` (perform it at most once per release
key, then give back `ToolRan` with what the tool said), `Schedule` (the
record's wake-ups), `NoticeSettled`, or `Consult`. It invents no id and stores
nothing. The desk is a layer over the same function: it loads the record, runs
the turn and performs what it owes in your transaction, running the tool before
it appends, so for a verdict the tool refuses it appends the refusal in place of
the verdict. Superseding across a subject, bundles and that refused verdict stay
with the desk. See
[ADR 0103](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0103-a-records-rules-are-a-pure-turn-and-the-desk-is-one-host.md#adr-0103).

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/decisions_usage/host_owned.gleam#host-owned -->
```gleam
/// The host's own rule: one input to one record, at the time the host
/// gives, and every effect it owes applied to its own state.
pub fn step(
  host: Host,
  now: Timestamp,
  key: decisions.Key,
  input: Input(Refund),
) -> Result(Host, decisions.Refusal) {
  let name = decisions.key_to_string(key)
  let record = dict.get(host.records, name) |> result.unwrap([])
  use turned <- result.try(decisions.turn(
    clinic.refund_point(),
    under: always_ask(),
    key:,
    record:,
    at: now,
    doing: input,
  ))
  let host =
    Host(
      ..host,
      records: dict.insert(
        host.records,
        name,
        list.append(record, turned.entries),
      ),
    )
  list.try_fold(turned.effects, host, fn(host, owed) {
    perform(host, now, key, owed)
  })
}

/// One owed effect. The refund is performed at most once per release key,
/// and what the tool said goes back to the record as `ToolRan`.
fn perform(
  host: Host,
  now: Timestamp,
  key: decisions.Key,
  owed: Owed(Refund),
) -> Result(Host, decisions.Refusal) {
  let name = decisions.key_to_string(key)
  case owed {
    Release(release:, ..) -> {
      let refund: Refund = release.output
      let host = case dict.has_key(host.refunded, release.release_key) {
        True -> host
        False ->
          Host(
            ..host,
            refunded: dict.insert(
              host.refunded,
              release.release_key,
              refund.cents,
            ),
          )
      }
      step(host, now, key, ToolRan(tool: "refund_fee", answer: Ok([])))
    }
    Schedule(wake_ups:) ->
      Ok(Host(..host, wake_ups: dict.insert(host.wake_ups, name, wake_ups)))
    NoticeSettled -> Ok(Host(..host, settled: [name, ..host.settled]))
    // This point's policy consults nobody.
    _ -> Ok(host)
  }
}

```

<!-- prettier-ignore-end -->

## What is guaranteed, and by what

| Guarantee                                                            | Held by                                                                                                                 |
| -------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| A final output reaches its gated tool at most once                   | An opaque released value only the desk builds; the store refuses a second `released` entry                              |
| A release follows an acceptance                                      | The fold; the desk releases only an accepted or held output, under the occurrence's lock                                |
| A tool that writes and then refuses leaves nothing                   | The port's savepoint                                                                                                    |
| The release names what it relied on                                  | The `released` entry records the evidence of the guard and of the release check                                         |
| Two deliveries of one trigger admit one occurrence                   | `load` locks an id that does not exist yet                                                                              |
| Nothing changes an outcome after it settles                          | The fold ignores an illegal entry; the verbs check the status; PostgreSQL refuses any change to an entry                |
| A verdict is given on a recorded showing of the standing output      | `decide` takes a card only `open` and `resume` make, and checks the showing and later corrections                       |
| A deadline or a hold ends by the store clock, not by a job           | Every verb compares the clock, read after the lock, with the times on the record                                        |
| A policy reads only declared facts                                   | `publishable`, checked on every read; typed fact keys for policies written in Gleam                                     |
| Every wake-up the record needs is pending, one notice per settlement | The desk schedules on every change; PostgreSQL's `decisions_settled_once`                                               |
| A pending wake-up or notice always has a job                         | PostgreSQL: `sweep` admits a job for every pending row that has none; a snooze limit sets an item aside, never drops it |
| A commit is visible all at once                                      | PostgreSQL transactions; the OTP store makes every reader see a commit whole or not at all                              |
| A paged export reads each settlement once                            | `settled_since` pages in commit order in both stores, never passing a settlement still to commit                        |
| A tool that could not tell is not recorded as refusing               | `Unsure` rolls the savepoint back and fails the verb with `ToolUnsure`; the job is tried again, counted                 |
| Only the executor receives a released output                         | The release check receives a `ToRelease` value no executor accepts; the compiler refuses the other way round            |
| An approval counts only for the alternative that admits it           | Each verdict records the sets its validator held; eligibility is judged per alternative                                 |
| Through `turn`, a release is performed at most once                  | The host: the turn owes one release per record under its release key, and the host performs it once per key             |

`decisions/testing.check` checks the nine invariants behind this table over
any store, and `decisions/conformance` runs twenty-three checks of the storage port
against any adapter.

## What Decisions does not do

- It does not call a model provider, run an agent loop, or perform an effect
  outside your database. Recipes for Fabric, llm_wire and Relay are
  application code.
- It does not deliver jobs itself: Grind or the OTP runtime does.
- It does not stop a model from performing its own I/O; it hands out only the
  recorded path.
- It does not close the superseding window for a key you did not `expect`
  first: a recommendation from an older trigger can then commit after
  `happened`.
- It does not yet offer blind verdicts, shadow recommendations, links between
  occurrences, a type-erased card for generic clients, or an eligibility that
  needs approvals from two sets at once; the last waits for the first point that
  needs it.

## Examples and references

- The [usage examples](https://github.com/gleam-dream/decisions/blob/main/examples/usage/README.md) are a separate Gleam package
  that compiles and asserts the usage snippets above; the OTP and PostgreSQL wiring are compiled tests of their packages.
- The [design PDF](https://github.com/gleam-dream/decisions/blob/main/docs/design/design-layer.pdf) describes the record, storage
  and runtime contexts; the [decision records](https://github.com/gleam-dream/decisions/tree/main/docs/adr/) explain why; the
  [coverage map](https://github.com/gleam-dream/decisions/blob/main/docs/COVERAGE.md) links every part of the repository to its
  design.
- Three Oversight applications use the packages end to end:
  `clinic_registration` (patient registration from a conversation on
  PostgreSQL), `payout_desk` (a Fabric agent's payout call decided by finance,
  released through Saga) and `moderation_desk` (moderation at volume on the
  OTP runtime with no database). They are in
  [gleam-dream/oversight](https://github.com/gleam-dream/oversight/tree/main/apps)
  under `apps/`, recorded in Oversight's design layer with its ADRs 0033 to 0039. Each pins this repository to one commit as Git+path dependencies.
- [BENCHMARKS.md](https://github.com/gleam-dream/decisions/blob/main/docs/BENCHMARKS.md) holds the scale runs against both stores: method,
  machine, numbers and limits.
- See [AGENTS.md](https://github.com/gleam-dream/decisions/blob/main/AGENTS.md) for development and validation commands.
