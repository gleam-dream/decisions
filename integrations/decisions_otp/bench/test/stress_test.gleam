//// The reusable stress suite against the process-safe store, one test per
//// scenario so that a failure names its scenario.

import decisions/conformance
import decisions/store
import decisions_otp_bench/stress
import gleam/list
import gleam/result
import gleam/string
import support/quick

fn run(prefix: String) -> Nil {
  run_at(prefix, stress.default_load())
}

fn run_at(prefix: String, load: stress.Load) -> Nil {
  quick.quiet()
  let assert [scenario] =
    list.filter(stress.scenarios(), fn(scenario) {
      string.starts_with(scenario.name, prefix)
    })
  let outcome =
    stress.run_scenario(
      scenario,
      fn() { stress.in_memory(quick.config()) },
      load,
    )
  assert outcome == Ok(Nil)
}

pub fn a1_test() {
  run("A1 ")
}

pub fn a2_test() {
  run("A2 ")
}

pub fn a3_test() {
  run("A3 ")
}

pub fn a4_test() {
  run("A4 ")
}

/// The walk is wide enough only when it reaches every ending it is meant
/// to cover. A store that refuses to write one of them does not pass, and
/// the scenario names the ending, whichever way the walk goes.
pub fn a4_names_an_ending_the_store_cannot_write_test() {
  quick.quiet()
  let assert [walk] =
    list.filter(stress.scenarios(), fn(scenario) {
      string.starts_with(scenario.name, "A4 ")
    })
  use ending <- list.each(["released", "rejected", "withdrawn", "expired"])
  let outcome =
    stress.run_scenario(
      walk,
      fn() {
        stress.in_memory(quick.config()) |> result.map(without(_, ending))
      },
      stress.light_load(),
    )
  let assert Error(stress.Failed(saw:, ..)) = outcome as ending
  assert string.contains(saw, ending)
}

/// The target over a store that refuses to write a record with this status.
fn without(target: stress.Target(tx), status: String) -> stress.Target(tx) {
  let port = target.adapter.port
  let append = fn(tx, id, head: store.Head, entries) {
    case store.status_name(head.status) == status {
      True -> Error(store.Unavailable("no " <> status))
      False -> port.append(tx, id, head, entries)
    }
  }
  stress.Target(
    ..target,
    adapter: conformance.Adapter(
      ..target.adapter,
      port: store.Port(..port, append:),
    ),
  )
}

pub fn held_superseded_test() {
  run("a held occurrence superseded")
}

pub fn expect_closes_the_window_test() {
  run("expect closes the superseding window")
}

pub fn admissions_about_one_subject_test() {
  run("concurrent admissions about one subject")
}

pub fn one_key_test() {
  run("recommend_once on one key")
}

pub fn absent_id_waits_test() {
  run("a load of an absent id")
}

pub fn present_id_waits_test() {
  run("a load of a present id")
}

pub fn uncommitted_writes_are_invisible_test() {
  run("uncommitted writes")
}

pub fn killed_in_a_transaction_test() {
  run("a process killed in a transaction")
}

pub fn killed_in_a_savepoint_test() {
  run("a process killed in a savepoint")
}

pub fn happened_and_decide_do_not_deadlock_test() {
  run("happened and decide")
}

pub fn wake_ups_and_notices_survive_a_restart_test() {
  run("wake-ups and notices survive")
}

pub fn now_is_the_wall_clock_test() {
  run("now is the wall clock")
}

pub fn schedule_leaves_a_delivered_wake_up_alone_test() {
  run("schedule leaves a delivered")
}

pub fn b1_test() {
  run("B1 ")
}

pub fn b2_test() {
  run("B2 ")
}

pub fn b4_test() {
  run("B4 ")
}

pub fn b5_test() {
  run("B5 ")
}

/// B5 holds its condition at a load small enough to settle before five
/// kills would happen by themselves.
pub fn b5_at_the_light_load_test() {
  run_at("B5 ", stress.light_load())
}

pub fn b6_test() {
  run("B6 ")
}

pub fn b7_test() {
  run("B7 ")
}

pub fn own_deadline_test() {
  run("an expected record expires at its own deadline")
}

pub fn every_settlement_notice_reaches_the_follower_test() {
  run("every settlement notice reaches the follower")
}

pub fn s21a_holders_of_one_number_race_test() {
  run("S21a ")
}

pub fn s21b_withdraw_races_settle_test() {
  run("S21b ")
}

pub fn s21c_wake_races_late_settle_test() {
  run("S21c ")
}

pub fn s21d_duplicated_deliveries_test() {
  run("S21d ")
}

pub fn s21e_the_shipped_helper_test() {
  run("S21e ")
}

pub fn queue_order_test() {
  run("a queue keeps its order")
}

pub fn a_job_moves_once_test() {
  run("a job moves once for each time it is received")
}

pub fn a_wake_up_scheduled_again_test() {
  run("a wake-up scheduled again is the same")
}

pub fn a_wake_up_scheduled_after_its_end_test() {
  run("a wake-up scheduled again after its end")
}

pub fn a_version_is_never_given_twice_test() {
  run("a version is never given twice")
}

pub fn a_move_and_a_write_meet_test() {
  run("a move and a write to its occurrence meet")
}

pub fn setting_aside_does_not_deadlock_test() {
  run("a job set aside with its occurrence")
}

pub fn an_occurrence_without_a_record_is_set_aside_test() {
  run("an occurrence without a record")
}

pub fn a_move_writes_the_stored_job_test() {
  run("a move writes the store's own job")
}

pub fn a_backoff_doubles_test() {
  run("a backoff doubles")
}

pub fn a_job_gone_is_left_alone_test() {
  run("a runtime leaves alone a job that is gone")
}

/// Every scenario has a test above.
pub fn every_scenario_is_run_test() {
  assert list.length(stress.names()) == 41
}
