// Control for build_failures: failed attempts are made with
// `store.failures` and read through their functions.
import decisions/model
import decisions/store

pub fn build() {
  store.failures(count: 1, last: model.Raised("down"))
}

pub fn read(failures: store.Failures) {
  #(store.failure_count(failures), store.last_failure(failures))
}
