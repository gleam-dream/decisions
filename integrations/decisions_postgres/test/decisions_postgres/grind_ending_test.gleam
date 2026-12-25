//// An application's worker whose job fails for good abandons its key in the
//// transaction in which Grind ends the job: the verb and the job's end
//// commit together, or neither does.
////
//// This is a contract with Grind, so Grind itself runs the ending: the
//// worker's handler discards its job and `testing.drain` runs it, with no
//// SQL into Grind's tables. `ending_test` covers the package's own workers.

import decisions
import decisions/ending
import decisions/occurrence
import decisions/vocabulary.{Trigger}
import decisions_postgres
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import grind
import grind/ended
import grind/job
import grind/testing
import grind/worker
import kit

const reason = "the model cannot propose this"

/// The key whose ending abandons it and is then refused.
const refused = "grind_ending-refused"

/// The key whose ending abandons it.
const accepted = "grind_ending-accepted"

fn propose_worker(
  write: fn(decisions_postgres.Tx, ended.Ended(String, String)) ->
    Result(Nil, String),
) -> worker.Worker(String, String, String) {
  let text = worker.codec(worker.infallible(json.string), decode.string)
  worker.responding("test.propose", input: text, output: text, handle: fn(_, _) {
    worker.Discarded(reason)
  })
  |> worker.with_error_codec(text)
  |> worker.with_queue(decisions_postgres.default_queue)
  |> decisions_postgres.with_ending(write)
}

pub fn an_ending_abandons_in_grinds_transaction_test() {
  let #(name, store) = kit.store()
  let desk = kit.desk(store, kit.spec("grind_ending"))
  let configure = fn(config) {
    grind.with_worker(
      config,
      propose_worker(fn(tx, job) {
        let key = ended.input(job)
        let assert ended.Discarded(reason) = ended.cause(job)
        use _ <- result.try(
          decisions.abandon(desk, tx, key: kit.key_of(key), reason:)
          |> result.map_error(decisions.describe),
        )
        case key == refused {
          True -> Error("the application's own write was refused")
          False -> Ok(Nil)
        }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.options(), configure)
  let submit = fn(key) {
    let assert Ok(Nil) =
      kit.tx(env, kit.expect(
        desk,
        _,
        key:,
        trigger: Trigger("test", key),
        about: kit.ana,
      ))
    let assert Ok(grind.Inserted(handle)) =
      grind.submit(env.jobs, job.new(propose_worker(fn(_, _) { Ok(Nil) }), key))
    handle
  }
  let ended_by = fn(key) {
    let assert Ok(decisions.NotBegun(occurrence.Pending(ended:, ..))) =
      kit.tx(env, decisions.read_record(desk, _, key: kit.key_of(key)))
    ended
  }
  let refused_job = submit(refused)
  let accepted_job = submit(accepted)
  let assert Ok(2) =
    testing.drain(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 10,
      within: duration.seconds(10),
    )
  // The ending that was refused kept nothing: the job has not ended, and its
  // key is open, though the ending abandoned it first.
  let assert Ok(grind.Pending(job.Executing)) =
    grind.outcome(env.jobs, refused_job)
  assert ended_by(refused) == None
  // The other committed with the job's end.
  let assert Ok(grind.Discarded(_)) = grind.outcome(env.jobs, accepted_job)
  assert ended_by(accepted) == Some(ending.Abandoned(reason))
}
