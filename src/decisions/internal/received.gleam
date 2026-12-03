//// Lists kept as received: in order, and with repeats. The reads on a
//// recommendation, a failure and an export are such lists, so taking some
//// away has to count: a read made twice and accounted for once is still
//// there once.

import gleam/list

/// `from` without one occurrence of each of `taken`, the rest in the order
/// they were in: what `from` holds beyond `taken`, counting repeats.
pub fn without_each(from: List(a), taken: List(a)) -> List(a) {
  list.fold(taken, from, fn(left, one) { without_one(left, one, []) })
}

fn without_one(left: List(a), one: a, before: List(a)) -> List(a) {
  case left {
    [] -> list.reverse(before)
    [first, ..rest] if first == one -> list.append(list.reverse(before), rest)
    [first, ..rest] -> without_one(rest, one, [first, ..before])
  }
}
