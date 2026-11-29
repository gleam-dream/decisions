// Must not compile: an item built without `vocabulary.item`, which would
// skip the refusal of an empty name or a slash.
import decisions/vocabulary

pub fn forge() {
  vocabulary.Item(name: "b/c")
}
