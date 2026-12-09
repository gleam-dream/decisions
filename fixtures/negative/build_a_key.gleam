// Must not compile: a key built by hand, which could be empty. Make one
// with `decisions.key` or `decisions.new_key`.
import decisions

pub fn forge() {
  decisions.Key("")
}
