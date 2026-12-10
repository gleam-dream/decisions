//// An application's worker whose abandoned job Grind settles reports to
//// the decision record in Grind's own settlement transaction: the report
//// and Grind's decision commit together, or neither does.
////
//// This is a contract with Grind, so Grind itself runs the settlement
//// (`admin.settle_due`) on a job it holds uncertain: a settlement function
//// called with `grind/testing.abandoned` and a transaction of the test's
//// own would not show whose transaction the report joins. The job is
//// abandoned through Grind's public path, with no SQL into its tables: the
//// worker's handler crashes under the default `HoldUncertain`, and
//// `testing.drain` runs it. `lease_expiry_test` covers abandonment by
//// lease expiry.

import decisions
import decisions/occurrence
import decisions/vocabulary.{Uncertain}
import decisions_postgres
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import grind
import grind/abandoned
import grind/admin
import grind/job
import grind/testing
import grind/worker
import kit

const reason = "the pay attempt was abandoned"

/// The occurrence whose provider cannot be asked yet: its settlement
/// reports and then fails.
const unreachable = "grind_settlement-unreachable"

/// The occurrence whose settlement reports and confirms the failure.
const reachable = "grind_settlement-reachable"

fn pay_worker(
  settle: fn(decisions_postgres.Tx, abandoned.Abandoned(String)) ->
    Result(worker.Settlement(String, String), String),
) -> worker.Worker(String, String, String) {
  let text = worker.codec(worker.infallible(json.string), decode.string)
  worker.responding("test.pay", input: text, output: text, handle: fn(_, _) {
    panic as "the pay attempt died mid-way"
  })
  |> worker.with_error_codec(text)
  |> worker.with_queue(decisions_postgres.default_queue)
  |> decisions_postgres.with_settlement(settle)
}

pub fn a_settlement_reports_in_grinds_transaction_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("grind_settlement"), policy: kit.proceed())
  let desk = kit.desk(store, spec)
  let configure = fn(config) {
    grind.with_worker(
      config,
      pay_worker(fn(tx, job) {
        let key = abandoned.input(job)
        use _ <- result.try(
          decisions.report(
            desk,
            tx,
            occurrence: kit.key_of(key),
            effect: Uncertain(reason),
          )
          |> result.map_error(decisions.describe),
        )
        case key == unreachable {
          True -> Error("the provider cannot be asked yet")
          False -> Ok(worker.ConfirmFailure(reason))
        }
      }),
    )
  }
  use env <- kit.run_configured(name, store, kit.options(), configure)
  let pay = fn(key) {
    let assert Ok(released) =
      kit.tx(env, kit.recommend_once(
        desk,
        _,
        key:,
        proposal: kit.proposal(spec.name, kit.ana),
      ))
    let assert Ok(grind.Inserted(handle)) =
      grind.submit(
        env.jobs,
        job.new(
          pay_worker(fn(_, _) { Error("unused") }),
          decisions.key_to_string(released.id),
        ),
      )
    #(released.id, handle)
  }
  let reported = fn(id) {
    let assert Ok(known) = kit.tx(env, decisions.read(desk, _, occurrence: id))
    occurrence.effect(known)
  }
  let #(unreachable_id, unreachable_job) = pay(unreachable)
  let #(reachable_id, reachable_job) = pay(reachable)
  // Both attempts crash, and Grind holds both jobs uncertain.
  let assert Ok(2) =
    testing.drain(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 10,
      within: duration.seconds(10),
    )
  let assert Ok(grind.Uncertain(_)) = grind.outcome(env.jobs, unreachable_job)
  let assert Ok(grind.Uncertain(_)) = grind.outcome(env.jobs, reachable_job)
  let assert Ok(_) =
    admin.settle_due(
      env.jobs,
      queue: decisions_postgres.default_queue,
      limit: 100,
    )
  // The settlement that failed kept no decision, so neither does the
  // record, though it reported first.
  let assert Ok(grind.Uncertain(_)) = grind.outcome(env.jobs, unreachable_job)
  assert reported(unreachable_id) == None
  // The one that confirmed the failure committed its report with it.
  let assert Ok(grind.Failed(failure: grind.Business(failure), ..)) =
    grind.outcome(env.jobs, reachable_job)
  assert failure == reason
  assert reported(reachable_id) == Some(Uncertain(reason))
}
