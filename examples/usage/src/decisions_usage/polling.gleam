//// A model that polls. A run reads a snapshot: a read of one name and
//// argument answers with the same content for the whole run. A model that
//// waits for a value to change asks for each poll under its own argument,
//// so each poll is a read of its own, and the record says what each one
//// received.

import decisions/model.{type Model}
import decisions/vocabulary.{
  type Ref, Manifest, Recommendation, Ref, RuleFired, Rules,
}
import gleam/int
import gleam/list
import gleam/result

/// A rule that waits for the refund's ledger job to finish, at most five
/// polls, and then recommends refunding what the job settled.
pub fn settled(job: String) -> Model(Int) {
  model.new(fn(_, sources: model.Sources) { poll(sources, job, 1) })
}

fn poll(
  sources: model.Sources,
  job: String,
  attempt: Int,
) -> Result(vocabulary.Recommendation(Int), model.Failure) {
  // Each poll is its own read: the same argument would answer with the
  // first status for the whole run.
  use status <- result.try(sources.read(
    "job",
    job <> "#" <> int.to_string(attempt),
  ))
  case status.body, attempt < 5 {
    "running", True -> poll(sources, job, attempt + 1)
    "running", False ->
      Error(model.failure(model.Declined("the job is still running")))
    cents, _ ->
      Ok(
        Recommendation(
          output: int.parse(cents) |> result.unwrap(0),
          by: Rules(name: "settled", version: "1"),
          explanation: RuleFired("refund-what-settled"),
          signals: [],
          reads: [],
        ),
      )
  }
}

/// A ledger whose job runs for two polls and then settles 8000 cents.
fn ledger() -> model.Sources {
  model.Sources(
    resolve: fn(ref: Ref) {
      Error(model.failure(model.NotRecorded(ref.kind, ref.id)))
    },
    read: fn(name, argument) {
      let body = case argument {
        "job-7#1" | "job-7#2" -> "running"
        _ -> "8000"
      }
      Ok(model.Captured(ref: Ref(name, argument, body), body:))
    },
  )
}

/// The whole topic: the job settles on the third poll, and the
/// recommendation names the three polls it received.
pub fn run() -> #(Int, List(String)) {
  let assert Ok(recommendation) =
    model.run(settled("job-7"), Manifest([], "refund-1"), ledger())
  #(recommendation.output, list.map(recommendation.reads, fn(read) { read.id }))
}
