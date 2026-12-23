//// Which reads a point makes. A model that fails keeps the reads it
//// received on its failure, and `settle` puts them on the failed
//// attempt; `learning.read_tally` then counts, per read name, how often the
//// point's examples made it and how each was judged. An application reads
//// the tally to decide which reads to fetch before its model runs.

import decisions
import decisions/learning.{type ReadTally, Archive}
import decisions/memory.{type Memory}
import decisions/model.{type Model}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{
  type Ref, Approve, Correct, Manifest, Reason, Recommendation, Ref, RuleFired,
  Rules, Trigger,
}
import decisions_usage/clinic.{type Refund, Refund}
import decisions_usage/first_point
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp

/// A rule that reads the customer's balance and refunds the fee from it.
/// While the provider is down it fails, after it read the balance.
pub fn from_balance(provider_up: Bool) -> Model(Refund) {
  model.new(fn(context: vocabulary.Manifest, sources: model.Sources) {
    use line <- result.try(
      list.first(context.refs)
      |> result.replace_error(
        model.failure(model.Declined("no statement line")),
      ),
    )
    use balance <- result.try(sources.read("balance", line.id))
    case provider_up {
      False -> Error(model.failure(model.ProviderFailed("ledger", "503")))
      True ->
        Ok(Recommendation(
          output: Refund(
            fee: line.id,
            cents: int.parse(balance) |> result.unwrap(0),
          ),
          by: Rules(name: "from-balance", version: "1"),
          explanation: RuleFired("refund-the-balance"),
          signals: [],
          reads: vocabulary.no_reads,
        ))
    }
  })
}

/// Run the model for one fee and record what came of it: the failed
/// attempt with what it read, or the recommendation. The expectation and
/// the try are taken in one transaction, the model runs outside any, and
/// its outcome is settled in a second.
pub fn attempt(
  store: Memory,
  fee: String,
  provider_up: Bool,
) -> Result(Nil, decisions.Refusal) {
  let context = Manifest(refs: [Ref("line", fee, "1")], renderer: "refund-1")
  let trigger = Trigger("line", fee)
  use standing <- result.try(
    memory.transaction(store, decisions.expect(
      first_point.desk(),
      _,
      key: clinic.key(fee),
      expectation: decisions.expectation(
        trigger:,
        about: clinic.clinica_x,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: clinic.tries(3),
      ),
    )),
  )
  case standing {
    decisions.Open(try) -> {
      let outcome = case
        model.run(from_balance(provider_up), context, balances())
      {
        // The failure carries the reads the model received before it failed.
        Error(failure) -> decisions.Failed(failure)
        Ok(recommendation) ->
          decisions.Recommend(decisions.proposal(
            context:,
            recommending: recommendation,
          ))
      }
      memory.transaction(store, decisions.settle(
        first_point.desk(),
        _,
        attempt: try,
        with: outcome,
      ))
      |> result.replace(Nil)
    }
    decisions.Recommended(_) | decisions.Ended(_) -> Ok(Nil)
  }
}

/// Export what was decided and count the reads it made.
pub fn reads_made(
  recorded: List(Occurrence(Refund)),
  content: model.Resolver,
) -> Result(List(#(String, ReadTally)), learning.ExportError) {
  let archive =
    Archive(render: fn(_) { Ok("refund-1") }, reads: fn(_) { [] }, content:)
  let now = timestamp.from_unix_seconds(4_000_000_000)
  use examples <- result.map(
    list.try_map(recorded, learning.example(_, as_of: now, from: archive)),
  )
  learning.read_tally(examples)
}

fn balances() -> model.Sources {
  model.Sources(
    resolve: fn(ref: Ref) {
      Error(model.failure(model.NotRecorded(ref.kind, ref.id)))
    },
    read: fn(_, _) { Ok("8000") },
  )
}

/// The whole topic: the first try for `fee-a` fails while the ledger is
/// down, the second recommends and Bia approves it; `fee-b` is recommended
/// and Bia halves it.
pub fn run() -> List(#(String, ReadTally)) {
  let store = memory.new()
  let assert Ok(Nil) = attempt(store, "fee-a", False)
  let assert Ok(Nil) = attempt(store, "fee-a", True)
  let assert Ok(Nil) = attempt(store, "fee-b", True)
  let decide = fn(fee: String, verdict) {
    let assert Ok(decided) =
      decisions.give(
        first_point.desk(),
        in: memory.transaction(store, _),
        lift: fn(refusal) { refusal },
        act: fn(tx) {
          use card <- result.map(
            decisions.open(
              first_point.desk(),
              tx,
              occurrence: clinic.key(fee),
              by: clinic.bia,
              latest: fn(r) { r.revision },
            ),
          )
          decisions.with_verdict(card, verdict)
        },
      )
    decided
  }
  let recorded = [
    decide("fee-a", Approve),
    decide(
      "fee-b",
      Correct(Refund(fee: "fee-b", cents: 4000), Reason("too_much", None)),
    ),
  ]
  let assert Ok(tally) = reads_made(recorded, fn(_) { Ok("8000") })
  tally
}
