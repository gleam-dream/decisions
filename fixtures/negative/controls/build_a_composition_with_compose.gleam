// Control for build_a_composition: the same composition built with
// `decisions.compose` compiles.
import decisions
import decisions/vocabulary

pub fn build() {
  let assert Ok(item) = vocabulary.item(name: "l1")
  decisions.compose([item])
}
