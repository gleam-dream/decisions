// Control for build_a_proposal, build_a_card, build_a_desk and
// build_a_released_value and a_proposal_about_a_subject: the library's
// own constructors.
import decisions
import decisions_usage/first_point

pub fn build(context, recommendation) {
  #(
    first_point.desk(),
    decisions.proposal(context:, recommending: recommendation)
      |> decisions.asked_by("felipe"),
  )
}
