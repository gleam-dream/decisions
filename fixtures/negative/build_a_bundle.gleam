// Must not compile: a bundle built without `vocabulary.bundle`, which would
// skip the refusal of an empty key.
import decisions/vocabulary

pub fn forge() {
  vocabulary.Bundle(key: "")
}
