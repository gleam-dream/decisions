// Control for a_key_as_text and build_a_key: a key made from text or
// taken fresh, and a record begun with `recommend_once`, which names its
// trigger and subject beside the proposal.
import decisions
import decisions_usage/first_point
import gleam/result

pub fn admit(tx, trigger, subject, proposal) {
  let desk = first_point.desk()
  use key <- result.try(case decisions.key("fee-1") {
    Ok(key) -> Ok(key)
    Error(_) -> decisions.new_key(desk, tx)
  })
  decisions.recommend_once(desk, tx, key:, trigger:, about: subject, proposal:)
}
