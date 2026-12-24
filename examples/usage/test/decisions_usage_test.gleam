import decisions
import decisions/bundle as decisions_bundle
import decisions/ending
import decisions/learning.{ReadTally, Replay, Tally}
import decisions/model
import decisions/view.{Item}
import decisions/vocabulary.{Ref}
import decisions_usage/autonomy_ladder
import decisions_usage/bundle
import decisions_usage/bundle_policies
import decisions_usage/card_document
import decisions_usage/clinic
import decisions_usage/deadline_per_occurrence
import decisions_usage/expect_then_recommend
import decisions_usage/first_point
import decisions_usage/four_eyes
import decisions_usage/host_owned
import decisions_usage/polling
import decisions_usage/provider_effect
import decisions_usage/replay
import decisions_usage/same_context.{Dossier}
import decisions_usage/surface
import decisions_usage/ticket
import decisions_usage/two_or_one_senior
import decisions_usage/undo_window
import decisions_usage/what_a_point_reads
import gleam/list
import gleam/option.{Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_first_point_is_released_once_test() {
  assert first_point.run() == #("awaiting", "released", Ok(8000))
}

pub fn a_host_owns_storage_clock_and_effects_test() {
  assert host_owned.run() == #("released", [8000], ["refund:m-ana-1"])
}

pub fn the_ladder_climbs_by_publishing_policies_test() {
  assert autonomy_ladder.run()
    == ["awaiting", "released", "awaiting", "awaiting", "held", "refused"]
}

pub fn a_ticket_carries_a_card_across_requests_test() {
  let #(felipe, seen, shown) = ticket.run()
  assert felipe == Error(decisions.NeverShown)
  assert seen == [#("bia", shown)]
}

pub fn a_page_tells_why_a_verdict_was_turned_down_test() {
  assert ticket.refunded_elsewhere()
    == #("not refunded: this fee was refunded already", [
      #("bia", "this fee was refunded already"),
    ])
}

pub fn a_verdict_says_what_it_came_through_test() {
  assert surface.run() == [#("bia", Some("mcp:claude-desktop"))]
}

pub fn four_eyes_escalates_to_managers_test() {
  assert four_eyes.run()
    == [
      "this validator may not decide this occurrence", "awaiting",
      "this validator may not decide this occurrence", "delivered 1", "released",
    ]
}

pub fn an_effect_outside_the_database_is_reported_test() {
  assert provider_effect.run() == ["released", "performed rcpt-881"]
}

pub fn a_person_sees_what_the_model_saw_test() {
  let #(dossier, pulled) = same_context.run()
  assert dossier
    == Dossier(
      message: "Fui cobrada em atraso, mas paguei em dia.",
      balance: "overdue 80.00",
    )
  let assert [
    Item(
      ref: Ref(kind: "balance", ..),
      content: Ok("overdue 80.00"),
      now: Some(_),
    ),
  ] = pulled
}

pub fn a_new_model_is_scored_on_recorded_decisions_test() {
  let #(first, second) = replay.run()
  assert first
    == Replay(
      tally: Tally(agreed: 2, judged: 3, rejected: 0, right: 0, assessed: 0),
      unanswered: [],
    )
  assert second
    == Replay(
      tally: Tally(agreed: 3, judged: 3, rejected: 0, right: 0, assessed: 0),
      unanswered: [],
    )
}

pub fn either_alternatives_are_judged_on_the_approvals_test() {
  assert two_or_one_senior.run() == ["awaiting", "released", "released"]
}

pub fn a_late_recommendation_for_a_superseded_line_is_dropped_test() {
  assert expect_then_recommend.run()
    == #(
      Ok([clinic.key("refund:fee-7")]),
      Ok(
        decisions.Untried(
          decisions.Ended(ending.Superseded("statement_corrected")),
        ),
      ),
    )
}

pub fn a_classifier_down_for_good_gives_the_key_up_test() {
  let down = model.failure(model.ProviderFailed("classifier", "down"))
  let assert [
    Ok(decisions.Tried(standing: decisions.Open(second), ..)),
    Ok(decisions.Tried(standing: decisions.Open(third), ..)),
    Ok(decisions.Tried(standing: decisions.Ended(ending.GaveUp(last)), ..)),
    Ok(decisions.Untried(decisions.Ended(ending.GaveUp(again)))),
  ] = expect_then_recommend.run_down()
  assert decisions.attempt_number(second) == 2
  assert decisions.attempt_number(third) == 3
  assert last == down
  assert again == down
}

pub fn a_line_with_nothing_to_refund_abandons_its_key_test() {
  let reason = "the fee was already refunded"
  let assert [
    Ok(decisions.Tried(attempt:, standing:, outcome:)),
    Ok(decisions.Untried(again)),
  ] = expect_then_recommend.run_refunded()
  assert decisions.attempt_number(attempt) == 1
  assert standing == decisions.Ended(ending.Abandoned(reason))
  assert outcome == decisions.Abandon(reason)
  assert again == decisions.Ended(ending.Abandoned(reason))
}

pub fn a_draft_expires_when_its_own_window_closes_test() {
  assert deadline_per_occurrence.run() == #(True, "expired")
}

pub fn finance_may_take_back_what_the_policy_let_proceed_test() {
  assert undo_window.run() == ["held", "withdrawn"]
}

pub fn a_card_is_served_and_read_back_typed_test() {
  assert card_document.run()
}

pub fn one_operator_judges_a_list_of_commands_test() {
  let #(diff, deployed, tally) = bundle.run()
  assert list.map(diff, fn(item) { item.change })
    == [
      decisions_bundle.Kept(bundle.Migrate(2), moved: False),
      decisions_bundle.Corrected(
        from: bundle.Run("build"),
        to: bundle.Run("build --release"),
        moved: False,
      ),
      decisions_bundle.Added(bundle.Run("smoke")),
      decisions_bundle.Removed(bundle.Run("deploy")),
    ]
  assert deployed == "migrate,build,smoke"
  assert tally.modified == 1
  assert tally.kept == 1
  assert tally.added == 1
}

pub fn a_second_planner_is_scored_item_by_item_test() {
  let #(recorded, candidate) = bundle.replay()
  assert candidate.unanswered == []
  // Recorded: migrate kept, build corrected, deploy removed, smoke added.
  assert learning.bundle_precision(recorded) == Ok(1.0 /. 3.0)
  // The candidate: migrate and build kept, deploy removed, smoke added.
  assert candidate.tally.kept == 2
  assert learning.bundle_precision(candidate.tally) == Ok(2.0 /. 3.0)
  assert learning.bundle_recall(candidate.tally)
    == learning.bundle_recall(recorded)
}

pub fn an_item_is_handed_to_finance_and_returns_test() {
  let #(sent, tally, finance) = bundle_policies.run()
  assert sent == "reply,invoice,followup"
  // The reply was pre-approved and nobody judged it: automated.
  assert tally.unverified == 1
  // The follow-up was kept by the operator, the invoice corrected by
  // finance.
  assert tally.kept == 1
  assert tally.corrected == 1
  assert finance.handed == 1
  assert finance.corrected == 1
}

pub fn the_reads_a_point_makes_are_counted_test() {
  // fee-a read the balance on its failed try and on the one that answered;
  // fee-b read it once and was corrected.
  assert what_a_point_reads.run()
    == [
      #(
        "balance",
        ReadTally(
          examples: 2,
          agreed: 1,
          corrected: 1,
          rejected: 0,
          unjudged: 0,
          failed: 1,
        ),
      ),
    ]
}

pub fn a_polling_model_asks_each_poll_by_its_own_argument_test() {
  // The job runs for two polls and settles on the third; each poll is a
  // read of its own on the record.
  assert polling.run() == #(8000, ["job-7#1", "job-7#2", "job-7#3"])
}
