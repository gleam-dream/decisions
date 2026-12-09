//// A key: the id of a record. A trigger's expectation and recommendation
//// live under it, and every verb that names a record takes one. Keys are
//// one namespace across every point of a store. `decisions.key` builds
//// one from text; an occurrence, a hand-over and a release give theirs.

import gleam/string

/// The id of a record.
pub opaque type Key {
  Key(text: String)
}

/// Why a text is not a key.
pub type KeyError {
  /// The text is empty.
  EmptyKey
  /// The text is longer than `max_bytes`.
  KeyTooLong(bytes: Int)
  /// The text holds U+0000, which a PostgreSQL text column cannot hold.
  KeyHoldsNul
}

/// The longest key, in bytes: the longest id a store must keep. The
/// PostgreSQL store bounds its ids and point names by it.
pub const max_bytes = 255

/// The key `text` names, when a store can hold it: not empty, at most
/// `max_bytes` bytes, and without U+0000.
pub fn new(text: String) -> Result(Key, KeyError) {
  let bytes = string.byte_size(text)
  case bytes, bytes > max_bytes, string.contains(text, "\u{0}") {
    0, _, _ -> Error(EmptyKey)
    _, True, _ -> Error(KeyTooLong(bytes:))
    _, False, True -> Error(KeyHoldsNul)
    _, False, False -> Ok(Key(text))
  }
}

/// The key as text, as a store keeps it.
pub fn to_string(key: Key) -> String {
  key.text
}

/// The key a store gave back or made (`new_id`, `waiting`, a queue's
/// page): a store holds only keys the desk wrote, so it is not checked
/// again.
@internal
pub fn stored(text: String) -> Key {
  Key(text)
}
