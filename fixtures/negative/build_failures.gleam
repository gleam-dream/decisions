// Must not compile: failed attempts built by hand, which could count none.
// Make them with `store.failures`, which refuses a count below one.
import decisions/model
import decisions/store

pub fn forge() {
  store.Failures(count: 0, last: model.Raised("down"))
}
