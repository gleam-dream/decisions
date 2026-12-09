// Must not compile: tries built by hand with the constructor of
// `decisions/tries`, which could make none. `Tries` is opaque: make them
// with `decisions.tries`, which refuses fewer than one.
import decisions/tries

pub fn none() {
  tries.Tries(0)
}
