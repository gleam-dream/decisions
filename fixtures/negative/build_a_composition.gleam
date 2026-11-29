// Must not compile: a composition built without `decisions.compose`, which
// would skip the refusal of no items and of an item given twice, and would
// let a verdict list items nobody admitted.
import decisions

pub fn forge() {
  decisions.Composition(items: [])
}
