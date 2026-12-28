//// The shared admissions scenario needs the core's subject lock.

import decisions
import decisions/conformance
import decisions/store as port_types
import decisions_otp/store
import decisions_otp_bench/stress
import gleam/list
import gleam/result
import gleam/string
import support/quick

/// The shared scenario fails against a store whose `load` does not lock
/// an id with no entries: the admissions then miss each other and more
/// than one key is left pending.
pub fn the_admissions_scenario_needs_the_subject_lock_test() {
  let assert [scenario] =
    list.filter(stress.scenarios(), fn(scenario) {
      string.starts_with(scenario.name, "concurrent admissions")
    })
  let broken = fn() {
    use s <- result.try(
      store.start(quick.config()) |> result.replace_error("no store"),
    )
    let target = stress.over_store(s, quick.config())
    let port = target.adapter.port
    // Lock ids are loaded in a transaction of their own, so the caller's
    // transaction holds no lock on them.
    let unlocked =
      port_types.Port(..port, load: fn(tx, id) {
        case
          string.starts_with(
            decisions.key_to_string(id),
            "decisions.subject-lock:",
          )
        {
          True -> store.transaction(s, port.load(_, id))
          False -> port.load(tx, id)
        }
      })
    Ok(
      stress.Target(
        ..target,
        adapter: conformance.Adapter(..target.adapter, port: unlocked),
      ),
    )
  }
  // A run whose admissions happen to follow one another passes even without
  // the lock, more often on a busy machine: one of twenty runs must fail.
  let assert Ok(stress.Failed(saw:, ..)) =
    first_failure(20, fn() {
      stress.run_scenario(scenario, broken, stress.default_load())
    })
  assert string.starts_with(saw, "pending after the admissions")
}

/// The error of the first of at most `runs` runs that fails.
fn first_failure(runs: Int, run: fn() -> Result(Nil, e)) -> Result(e, Nil) {
  case runs, run() {
    _, Error(error) -> Ok(error)
    1, Ok(Nil) -> Error(Nil)
    _, Ok(Nil) -> first_failure(runs - 1, run)
  }
}
