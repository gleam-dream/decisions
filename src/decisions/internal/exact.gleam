//// Exact JSON values for the parts of a record that hold an output: a
//// json_blueprint `Value` keeps every number as written, where `gleam/json`
//// reads numbers as floats. The parts that hold no output are read with
//// their `gleam/json` decoders.

import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import json/blueprint/value.{type Value}

/// A `gleam/json` value as a `Value`. The text is the library's own, so it
/// parses without the limits for untrusted input, and it always parses.
pub fn from_json(item: Json) -> Value {
  let assert Ok(parsed) = value.parse(json.to_string(item), value.unlimited())
  parsed
}

/// An object whose `"t"` member names the variant, followed by `fields`.
pub fn tagged(tag: String, fields: List(#(String, Value))) -> Value {
  value.Object([#("t", value.String(tag)), ..fields])
}

/// The members of a JSON object.
pub fn members(raw: Value) -> Result(List(#(String, Value)), String) {
  case raw {
    value.Object(members) -> Ok(members)
    _ -> Error("expected an object")
  }
}

/// Why a `gleam/json` decoder refused a text, written as json_blueprint
/// writes its own errors, such as `$["seen"]: expected Int, found String`.
/// It repeats nothing of a text that is not JSON.
pub fn describe(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "invalid JSON: unexpected end of input"
    json.UnexpectedByte(_) | json.UnexpectedSequence(_) ->
      "invalid JSON: unexpected character"
    json.UnableToDecode([decode.DecodeError(expected:, found:, path:), ..]) ->
      list.fold(path, "$", fn(text, segment) {
        text <> "[" <> json.to_string(json.string(segment)) <> "]"
      })
      <> ": expected "
      <> expected
      <> ", found "
      <> found
    json.UnableToDecode([]) -> "the value does not decode"
  }
}

/// The error of a member's own value, with the member first in its path.
fn within(name: String, error: json.DecodeError) -> json.DecodeError {
  case error {
    json.UnableToDecode(errors) ->
      json.UnableToDecode(
        list.map(errors, fn(error) {
          decode.DecodeError(..error, path: [name, ..error.path])
        }),
      )
    _ -> error
  }
}

/// A member that holds no output, read with its `gleam/json` decoder.
pub fn member(
  members: List(#(String, Value)),
  name: String,
  decoder: Decoder(a),
) -> Result(a, String) {
  case list.key_find(members, name) {
    Ok(found) ->
      json.parse(value.to_string(found), decoder)
      |> result.map_error(fn(error) { describe(within(name, error)) })
    Error(Nil) -> Error("\"" <> name <> "\" is missing")
  }
}

/// A member that may be absent or null, read with its `gleam/json` decoder.
pub fn optional_member(
  members: List(#(String, Value)),
  name: String,
  decoder: Decoder(a),
) -> Result(Option(a), String) {
  case list.key_find(members, name) {
    Ok(_) -> member(members, name, decode.optional(decoder))
    Error(Nil) -> Ok(None)
  }
}

/// A member that holds a value with an output, read with `read`.
pub fn output_member(
  members: List(#(String, Value)),
  name: String,
  read: fn(Value) -> Result(a, String),
) -> Result(a, String) {
  case list.key_find(members, name) {
    Ok(found) -> read(found)
    Error(Nil) -> Error("\"" <> name <> "\" is missing")
  }
}
