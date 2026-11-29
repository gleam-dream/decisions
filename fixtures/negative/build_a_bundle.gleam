// Must not compile: a bundle built without `bundle.new`, which would skip
// the refusal of an item name given twice.
import decisions/bundle
import decisions/vocabulary

pub fn forge() {
  let assert Ok(build) = vocabulary.item(name: "build")
  bundle.Bundle(items: [#(build, "build"), #(build, "build --release")])
}
