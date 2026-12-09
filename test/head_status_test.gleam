//// A head's status carries its ending: only an expired head has one, so
//// a store cannot hold an expired head that does not say how it ended.

import decisions/ending
import decisions/store
import gleam/list
import gleam/option.{None, Some}

const recalled = ending.AfterRecommendation(ending.Recalled)

pub fn an_expired_name_reads_back_only_with_its_ending_test() {
  assert store.status_of("expired", ended: Some(recalled))
    == Ok(store.Expired(recalled))
  assert store.status_of("expired", ended: None) == Error(Nil)
}

pub fn an_ending_beside_another_name_is_refused_test() {
  list.each(store.status_names, fn(name) {
    case name {
      "expired" -> Nil
      _ -> {
        assert store.status_of(name, ended: Some(recalled)) == Error(Nil)
        let assert Ok(status) = store.status_of(name, ended: None)
        assert store.status_name(status) == name
        assert store.ending_of(status) == None
      }
    }
  })
}

pub fn a_name_no_status_has_is_refused_test() {
  assert store.status_of("paused", ended: None) == Error(Nil)
}
