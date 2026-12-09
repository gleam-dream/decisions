// Control for a_key_as_text and build_a_key: a key made from text or
// taken fresh, and a record begun with `recommend_once`, its expectation
// beside the proposal.
import decisions
import decisions_usage/first_point
import gleam/result
import gleam/time/duration

pub fn admit(tx, trigger, subject, proposal, tries) {
  let desk = first_point.desk()
  use key <- result.try(case decisions.key("fee-1") {
    Ok(key) -> Ok(key)
    Error(_) -> decisions.new_key(desk, tx)
  })
  decisions.recommend_once(
    desk,
    tx,
    key:,
    expectation: decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.Within(duration.hours(1)),
      tries:,
    ),
    proposal:,
  )
}
