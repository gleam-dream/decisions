//// A read's argument is Fabric's: two calls Fabric recalls are one read
//// here, and two it runs apart are two. Fabric's key is internal, so each
//// case is checked through its behaviour: a read tool whose source answers
//// anew on every body, called twice in two turns.

import decisions_fabric
import fabric/run
import fabric/tool
import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string
import json/blueprint/codec.{type Codec}
import support.{Call, Finish}

/// Whether Fabric recalled the second call, after checking that the reads
/// derived from the run agree: one read when it did, two when it did not.
fn recalled(input: Codec(input), first: String, second: String) -> Bool {
  let definition = tool.define("probe", "A probe.", input, codec.string())
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "prober",
        [Call([#("probe", first)]), Call([#("probe", second)]), Finish],
        fn() {
          [
            tool.read(definition, fn(_, _, _) {
              Ok(int.to_string(support.next(source)))
            }),
          ]
        },
      ),
    )
  let assert [one, two] = snapshot.actions
  let assert run.Succeeded(_) = one.state
  let assert run.Succeeded(_) = two.state
  let recalled = two.recalled_from == Some(one.id)
  let assert Ok(reads) =
    support.reads(snapshot, [decisions_fabric.read(definition)])
  assert list.length(reads)
    == case recalled {
      True -> 1
      False -> 2
    }
  recalled
}

fn two_fields(first: String, second: String) -> Codec(#(String, String)) {
  use a <- codec.field(first, codec.string(), get: fn(pair: #(String, String)) {
    pair.0
  })
  use b <- codec.field(second, codec.string(), get: fn(pair: #(String, String)) {
    pair.1
  })
  codec.success(#(a, b))
}

pub fn non_ascii_keys_in_another_order_are_one_read_test() {
  assert recalled(
    two_fields("é", "ñ"),
    "{\"é\":\"a\",\"ñ\":\"b\"}",
    "{ \"ñ\" : \"b\", \"é\" : \"a\" }",
  )
}

fn items() -> Codec(List(#(String, String))) {
  use items <- codec.field(
    "items",
    codec.list(two_fields("b", "a")),
    get: fn(items) { items },
  )
  codec.success(items)
}

pub fn nested_objects_in_another_key_order_are_one_read_test() {
  assert recalled(
    items(),
    "{\"items\":[{\"b\":\"1\",\"a\":\"2\"},{\"b\":\"3\",\"a\":\"4\"}]}",
    "{\"items\":[{\"a\":\"2\",\"b\":\"1\"},{\"a\":\"4\",\"b\":\"3\"}]}",
  )
}

pub fn an_array_in_another_order_is_another_read_test() {
  assert !recalled(
    items(),
    "{\"items\":[{\"b\":\"1\",\"a\":\"2\"},{\"b\":\"3\",\"a\":\"4\"}]}",
    "{\"items\":[{\"b\":\"3\",\"a\":\"4\"},{\"b\":\"1\",\"a\":\"2\"}]}",
  )
}

fn one(name: String, inner: Codec(a)) -> Codec(a) {
  use value <- codec.field(name, inner, get: fn(value) { value })
  codec.success(value)
}

pub fn one_and_one_point_zero_as_a_float_are_one_read_test() {
  assert recalled(one("n", codec.float()), "{\"n\":1}", "{\"n\":1.0}")
}

pub fn one_and_one_point_zero_as_a_value_are_one_read_test() {
  assert recalled(one("n", codec.value()), "{\"n\":1}", "{\"n\":1.0}")
}

fn note() -> Codec(Option(Option(String))) {
  use note <- codec.optional_field(
    "note",
    codec.nullable(codec.string()),
    get: fn(note) { note },
  )
  codec.success(note)
}

pub fn null_and_an_absent_optional_field_are_two_reads_test() {
  assert !recalled(note(), "{}", "{\"note\":null}")
}

pub fn an_empty_object_spelled_twice_is_one_read_test() {
  assert recalled(codec.success(Nil), "{}", "{ }")
}

pub fn a_value_of_more_than_32_keys_in_another_order_is_one_read_test() {
  let keys =
    list.index_map(list.repeat(Nil, 40), fn(_, n) { "k" <> int.to_string(n) })
  let object = fn(keys: List(String)) {
    "{\"doc\":{"
    <> string.join(
      list.map(keys, fn(key) { "\"" <> key <> "\":\"" <> key <> "\"" }),
      ",",
    )
    <> "}}"
  }
  assert recalled(
    one("doc", codec.value()),
    object(keys),
    object(list.reverse(keys)),
  )
}
