// Must not compile: 0.5.0's `recommend`, which began a record with no
// expectation. A record begins with `recommend_once`, which writes the
// key's expectation with the recommendation.
import decisions
import decisions_usage/first_point

pub fn admit(tx, proposal) {
  decisions.recommend(first_point.desk(), tx, proposal)
}
