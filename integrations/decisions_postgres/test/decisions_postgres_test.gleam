//// The entry point: `gleam test` runs every `*_test` module. Run through
//// `scripts/test-postgres.sh scale`, it runs the scale program instead;
//// with `stress`, the shared scenarios at their default load; with `s21`,
//// the expectation races ten times each.

import decisions_otp/stress
import decisions_postgres/expectation_races_test
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleeunit
import scale
import stress_target

@external(erlang, "kit_ffi", "plain_arguments")
fn arguments() -> List(String)

pub fn main() -> Nil {
  let arguments = arguments()
  case
    list.contains(arguments, "scale"),
    list.contains(arguments, "stress"),
    list.contains(arguments, "s21")
  {
    True, _, _ -> scale.main()
    _, True, _ -> stress_at_default_load()
    _, _, True -> s21_repeated()
    _, _, _ -> gleeunit.main()
  }
}

/// The shared S21 scenarios at the default load and the S22 races, ten
/// times each, one line per run: `bash scripts/test-postgres.sh s21`.
fn s21_repeated() -> Nil {
  let s21 =
    list.filter(stress.scenarios(), fn(scenario) {
      string.starts_with(scenario.name, "S21")
    })
  let runs =
    int.range(from: 10, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
  list.each(runs, fn(run) {
    list.each(s21, fn(scenario) {
      let line = case
        stress.run_scenario(
          scenario,
          stress_target.fresh,
          stress.default_load(),
        )
      {
        Ok(Nil) -> "passed: " <> scenario.name
        Error(failure) -> "FAILED: " <> string.inspect(failure)
      }
      io.println(int.to_string(run) <> " " <> line)
    })
    expectation_races_test.s22_wake_worker_races_settles_at_recommend_by_test()
    expectation_races_test.s22_sweep_readmits_a_lost_expectation_wake_up_test()
    io.println(int.to_string(run) <> " passed: S22 wake race and sweep")
  })
}

/// Every shared scenario at the load STRESS.md states, one line each.
fn stress_at_default_load() -> Nil {
  list.each(stress.scenarios(), fn(scenario) {
    let line = case
      stress.run_scenario(scenario, stress_target.fresh, stress.default_load())
    {
      Ok(Nil) -> "passed: " <> scenario.name
      Error(failure) -> "FAILED: " <> string.inspect(failure)
    }
    io.println(line)
  })
}
