// Must not compile: a surface built without `vocabulary.surface`, which
// would let an entry hold an empty surface, or one of any length.
import decisions/vocabulary

pub fn forge() {
  vocabulary.Surface(name: "")
}
