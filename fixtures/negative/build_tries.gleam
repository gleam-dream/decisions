// Must not compile: tries built by hand, which could be none. Make them
// with `decisions.tries`, which refuses fewer than one.
import decisions

pub fn none() {
  decisions.Tries(0)
}
