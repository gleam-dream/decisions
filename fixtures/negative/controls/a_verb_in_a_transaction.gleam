// Control for a_verb_on_the_store.
import decisions
import decisions/memory.{type Memory}
import decisions_usage/clinic
import decisions_usage/first_point

pub fn inside(store: Memory, id: decisions.Key) {
  use tx <- memory.transaction(store)
  decisions.open(
    first_point.desk(),
    tx,
    occurrence: id,
    by: clinic.felipe,
    latest: fn(r) { r.revision },
  )
}
