//// A host that owns its storage, its clock and its effects, and drives one
//// decision point through `decisions.turn` alone: no port, no desk, no
//// transaction. Its own rule is a pure `step(state, now, key, input)`; it
//// keeps the records' entries, performs each owed release once per
//// release key, and keeps the wake-ups and settlement notices it owes
//// itself.

import decisions.{
  type Input, type Owed, Deciding, NoticeSettled, Opening, Recommending, Release,
  Schedule, ToolRan,
}
import decisions/entry.{type Entry}
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Agent, Approve, Manifest, Recommendation, Ref, RunAnswer, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// Everything the host keeps, as one value: each record's entries by key,
/// the refunds performed outside by release key, the wake-ups it owes
/// itself, and the keys whose records settled.
pub type Host {
  Host(
    records: Dict(String, List(Entry(Refund))),
    refunded: Dict(String, Int),
    wake_ups: Dict(String, List(Timestamp)),
    settled: List(String),
  )
}

pub fn new() -> Host {
  Host(
    records: dict.new(),
    refunded: dict.new(),
    wake_ups: dict.new(),
    settled: [],
  )
}

// snips-start: host-owned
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

// snips-end: host-owned

/// The policy current now: the host passes it as a value.
pub fn always_ask() -> policy.Policy {
  clinic.well_formed(policy.new(
    version: 1,
    rules: [],
    otherwise: AnyoneHolding("finance"),
  ))
}

pub fn recommending() -> Input(Refund) {
  Recommending(
    expectation: decisions.expectation(
      trigger: Trigger(kind: "message", id: "m-ana-1"),
      about: clinic.ana,
      recommend_by: decisions.Within(duration.hours(1)),
      tries: clinic.tries(3),
    ),
    proposal: decisions.proposal(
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
    ),
  )
}

/// The whole topic: the refund waits for finance, Bia opens the card and
/// approves, and the host performs the refund once and records it. Returns
/// the status, the refunds performed, and the keys that settled.
pub fn run() -> #(String, List(Int), List(String)) {
  let key = clinic.key("refund:m-ana-1")
  let t0 = timestamp.from_unix_seconds(1_800_000_000)
  let latest = fn(ref: vocabulary.Ref) { ref.revision }
  let assert Ok(host) = step(new(), t0, key, recommending())
  let at = timestamp.add(t0, duration.minutes(5))
  let assert Ok(host) = step(host, at, key, Opening(by: clinic.bia, latest:))
  let assert Ok(found) =
    occurrence.fold(
      key,
      dict.get(host.records, "refund:m-ana-1") |> result.unwrap([]),
    )
  let assert option.Some(ticket) =
    decisions.showing(found, by: clinic.bia, latest:)
  let assert Ok(host) =
    step(
      host,
      at,
      key,
      Deciding(
        ticket:,
        by: clinic.bia,
        verdict: Approve,
        surface: vocabulary.surface("desk"),
      ),
    )
  let assert Ok(released) =
    occurrence.fold(
      key,
      dict.get(host.records, "refund:m-ana-1") |> result.unwrap([]),
    )
  #(
    occurrence.status_name(released.status),
    dict.values(host.refunded),
    host.settled,
  )
}
