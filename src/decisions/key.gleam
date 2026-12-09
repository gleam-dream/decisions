//// A key: the id of a record. A trigger's expectation and recommendation
//// live under it, and every verb that names a record takes one. Keys are
//// one namespace across every point of a store. `decisions.key` builds
//// one from text; an occurrence, a hand-over and a release give theirs.

import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/result
import gleam/string
import json/blueprint/codec as blueprint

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
  let bytes = bit_array.byte_size(bit_array.from_string(text))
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

/// Why a text is not a key, as one line.
pub fn describe(error: KeyError) -> String {
  case error {
    EmptyKey -> "the key is empty"
    KeyTooLong(bytes:) ->
      "the key is "
      <> int.to_string(bytes)
      <> " bytes, over "
      <> int.to_string(max_bytes)
    KeyHoldsNul -> "the key holds U+0000"
  }
}

/// The key a store gave back or made (`new_id`, `waiting`, a queue's
/// page, a row), read once with `new`. A store holds only keys the desk
/// wrote, so text that is not a key is a corrupt record; the error says
/// which text and why.
@internal
pub fn from_store(text: String) -> Result(Key, String) {
  new(text)
  |> result.map_error(fn(error) {
    "the store holds "
    <> string.inspect(text)
    <> " where a key belongs: "
    <> describe(error)
  })
}

/// Decodes a key written as text, refusing text that is not one.
@internal
pub fn decoder() -> Decoder(Key) {
  use text <- decode.then(decode.string)
  case new(text) {
    Ok(key) -> decode.success(key)
    Error(error) -> decode.failure(placeholder, describe(error))
  }
}

/// A key as JSON text, refusing text that is not one.
@internal
pub fn codec() -> blueprint.Codec(Key) {
  blueprint.try_map(
    blueprint.string(),
    decode: fn(text) { new(text) |> result.map_error(describe) },
    encode: fn(key) { Ok(to_string(key)) },
    placeholder:,
  )
}

/// What a failed decode stands on; never a key anyone sees.
const placeholder = Key("-")
