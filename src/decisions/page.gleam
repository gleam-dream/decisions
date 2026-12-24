//// How many rows a page may hold.
////
//// ```gleam
//// import decisions/page
////
//// queue.page(db, for: bia, limit: page.size(50), after: None)
//// ```
////
//// A page of size 0 would be empty whatever the store holds, and a reader
//// would stop early and believe it had read everything. So a `Size` is at
//// least 1, and a page is never empty because of its size.
////
//// An empty page says that this read found nothing. A later read can still
//// find a row: PostgreSQL's `settled_since` holds settlements back while an
//// older transaction is open, and the in-memory `expectations` leaves out a
//// record that began or ended while the page was read.
////
//// Target-independent: builds for Erlang and JavaScript.

import gleam/int

/// The most rows a page holds: at least 1.
pub opaque type Size {
  Size(count: Int)
}

/// A size of `count` rows. A `count` below 1 is 1, so a reader that
/// computed it wrong still moves on.
pub fn size(count: Int) -> Size {
  Size(count: int.max(1, count))
}

/// The number of rows, at least 1. For a store that reads the page.
pub fn count(size: Size) -> Int {
  size.count
}
