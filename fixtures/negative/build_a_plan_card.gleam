// Must not compile: a plan card built without `decisions.open_plan`, which
// would let a verdict be given on a plan never shown to its validator.
import decisions

pub fn forge(card) {
  decisions.PlanCard(card:)
}
