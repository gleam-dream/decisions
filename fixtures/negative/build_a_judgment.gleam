// Must not compile: a judgment built field by field, which would hold acts
// that no function of `decisions/bundle` recorded.
import decisions/bundle

pub fn forge() {
  bundle.Judgment(occurrence: "deploy-9", seen: 3, acts: [])
}
