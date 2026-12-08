// Must not compile: an attempt built by hand. Only `expect`, `attempt`
// and `settle` give one, numbered from the record.
import decisions
import gleam/option.{None}

pub fn forge(key) {
  decisions.Attempt(
    point: "refund",
    key:,
    number: 1,
    recommend_by: None,
  )
}
