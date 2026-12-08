//// Every S21 scenario against the process-safe store at
//// the default load, a hundred times each, one line per run (and the
//// scenarios' TALLY lines), failing at the end when any run failed:
//// `nix develop -c gleam run -m s21_repeat` from integrations/decisions_otp.

import decisions_otp/store
import decisions_otp/stress
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration

@external(erlang, "decisions_otp_ffi", "quiet")
fn quiet() -> Nil

const runs = 100

pub fn main() -> Nil {
  quiet()
  let s21 =
    list.filter(stress.scenarios(), fn(scenario) {
      string.starts_with(scenario.name, "S21")
    })
  let failed =
    list.fold(s21, 0, fn(failed, scenario) {
      let failures =
        list.count(
          int.range(from: 1, to: runs + 1, with: [], run: fn(acc, i) {
            [i, ..acc]
          }),
          fn(run) {
            let outcome =
              stress.run_scenario(
                scenario,
                fn() {
                  stress.in_memory(
                    store.Config(
                      ..store.defaults(),
                      retry_backoff: duration.milliseconds(10),
                    ),
                  )
                },
                stress.default_load(),
              )
            case outcome {
              Ok(Nil) -> False
              Error(failure) -> {
                io.println(
                  "FAILED run "
                  <> int.to_string(run)
                  <> ": "
                  <> string.inspect(failure),
                )
                True
              }
            }
          },
        )
      io.println(
        "SUMMARY "
        <> scenario.name
        <> ": runs="
        <> int.to_string(runs)
        <> " failures="
        <> int.to_string(failures),
      )
      failed + failures
    })
  // A summary line is not enough for a script that checks the status.
  case failed {
    0 -> Nil
    _ -> panic as { int.to_string(failed) <> " S21 run(s) failed" }
  }
}
