//// The entry point: `gleam test` runs every `*_test` module. Run through
//// `scripts/test-postgres.sh scale`, it runs the scale program instead;
//// with `stress`, the shared scenarios at their default load, or only the
//// one whose name follows; with `s21`, the expectation races ten times each.

import decisions_otp_bench/stress
import decisions_postgres/expectation_races_test
import gleam/int
import gleam/io
import gleam/list
import gleam/result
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
    _, True, _ -> stress_at_default_load(only: arguments)
    _, _, True -> s21_repeated()
    _, _, _ -> gleeunit.main()
  }
}

/// The shared S21 scenarios at the default load and the S22 races, ten
/// times each, one line per run, failing at the end when any run failed:
/// `bash scripts/test-postgres.sh s21`.
fn s21_repeated() -> Nil {
  let s21 =
    list.filter(stress.scenarios(), fn(scenario) {
      string.starts_with(scenario.name, "S21")
    })
  let runs =
    int.range(from: 10, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
  let failed =
    list.flat_map(runs, fn(run) {
      let failed =
        list.filter_map(s21, fn(scenario) {
          let outcome =
            stress.run_scenario(
              scenario,
              stress_target.fresh,
              stress.default_load(),
            )
          io.println(int.to_string(run) <> " " <> said(scenario, outcome))
          outcome |> result.replace(Nil) |> swap
        })
      expectation_races_test.s22_wake_worker_races_settles_at_recommend_by_test()
      expectation_races_test.s22_sweep_readmits_a_lost_expectation_wake_up_test()
      io.println(int.to_string(run) <> " passed: S22 wake race and sweep")
      failed
    })
  fail_on(failed)
}

/// Every shared scenario at the default load, or those `arguments` name, one
/// line each, failing at the end when any failed.
fn stress_at_default_load(only arguments: List(String)) -> Nil {
  let named =
    list.filter(stress.scenarios(), fn(scenario) {
      list.contains(arguments, scenario.name)
    })
  let scenarios = case named, arguments {
    [], [_] -> stress.scenarios()
    [], _ -> panic as "no scenario has that name"
    _, _ -> named
  }
  list.filter_map(scenarios, fn(scenario) {
    let outcome =
      stress.run_scenario(scenario, stress_target.fresh, stress.default_load())
    io.println(said(scenario, outcome))
    outcome |> swap
  })
  |> fail_on
}

fn said(
  scenario: stress.Scenario(tx),
  outcome: Result(Nil, stress.Failure),
) -> String {
  case outcome {
    Ok(Nil) -> "passed: " <> scenario.name
    Error(failure) -> "FAILED: " <> string.inspect(failure)
  }
}

/// A failure kept, a pass dropped, for `list.filter_map`.
fn swap(outcome: Result(Nil, stress.Failure)) -> Result(stress.Failure, Nil) {
  case outcome {
    Ok(Nil) -> Error(Nil)
    Error(failure) -> Ok(failure)
  }
}

/// The run fails, and with it the command, when any scenario failed: a
/// line that says so is not enough for a script that checks the status.
fn fail_on(failed: List(stress.Failure)) -> Nil {
  case failed {
    [] -> Nil
    _ ->
      panic as {
        int.to_string(list.length(failed))
        <> " scenario run(s) failed: "
        <> string.inspect(failed)
      }
  }
}
