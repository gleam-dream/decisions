//// Bundles and their cards, for the tests of the bundle use cases.

import decisions.{type Card, type Desk}
import decisions/bundle.{type Bundle}
import decisions/entry
import decisions/memory.{type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{type Item, type Validator}
import gleam/list
import support/proposing
import support/world.{type World}

/// An item a test names. Crashes on text that is not one: it is set-up.
pub fn named(name: String) -> Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

/// The bundle of these commands, in this order, under these names.
pub fn bundle_of(items: List(#(String, command))) -> Bundle(command) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

/// The card `by` opens on `key`, in a transaction of its own.
pub fn card(
  w: World,
  desk: Desk(o, k, Tx),
  key: String,
  by: Validator,
) -> Card(o) {
  card_of(w, desk, proposing.key_of(key), by)
}

pub fn card_of(
  w: World,
  desk: Desk(o, k, Tx),
  id: decisions.Key,
  by: Validator,
) -> Card(o) {
  let assert Ok(card) = world.in_tx(w, world.open(desk, _, id, by))
  card
}

pub fn kinds(known: Occurrence(o)) -> List(String) {
  list.map(known.entries, fn(e) { entry.kind(e.event) })
}
