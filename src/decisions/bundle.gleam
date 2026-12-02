//// A bundle: an ordered list of named commands that one recommendation
//// proposes together, judged by one operator in one atomic verdict.
////
//// A command is data, a value of the application's own type (a union such
//// as `Run(script)` or `IssueInvoice(to, amount)`); it describes an action
//// to run later, not an action taken now. A bundle is the output of one
//// ordinary occurrence of a point declared with `decisions.bundle_point`:
//// one card, one verdict, the point's policy over facts of the whole list,
//// and one release that hands the approved list, as proposed or as
//// modified, to the gated tool. `decisions.decide_bundle` gives that
//// verdict with a reason per changed item (a bundle point's desk takes no
//// plain `decisions.decide`), and `diff` and
//// `decisions/learning.bundle_tally` measure what changed.
////
//// Every item is named by a `vocabulary.Item`, and no name appears twice;
//// the list is never empty. Nothing here reads a store or a clock.
////
//// ```gleam
//// import decisions/bundle
//// import decisions/vocabulary
////
//// let assert Ok(build) = vocabulary.item(name: "build")
//// let assert Ok(smoke) = vocabulary.item(name: "smoke")
//// let assert Ok(plan) =
////   bundle.new([#(build, Run("build")), #(smoke, Run("smoke"))])
//// ```
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/vocabulary.{type Item}
import decisions/wire.{type Codec}
import gleam/dict
import gleam/list
import gleam/result
import gleam/set
import json/blueprint/codec as blueprint

/// An ordered list of named commands, no name twice. Build it with `new`,
/// or decode it with the codec of its point (`decisions.codec` of a
/// `decisions.bundle_point`).
pub opaque type Bundle(o) {
  Bundle(items: List(#(Item, o)))
}

/// Why `new` refuses a list.
pub type Fault {
  /// The list holds no item. Abstaining is a command of its own, such as
  /// `NoReply(reason)`, and a wrong approach is a rejection, so no list,
  /// recommended or final, is empty.
  Empty
  /// The item with this name is given more than once.
  RepeatedItem(item: String)
}

/// The bundle of these items, in this order; refused when the list is
/// empty or a name repeats.
pub fn new(items: List(#(Item, o))) -> Result(Bundle(o), Fault) {
  case
    items,
    repeated(list.map(items, fn(item) { vocabulary.item_name(item.0) }))
  {
    [], _ -> Error(Empty)
    _, Ok(name) -> Error(RepeatedItem(name))
    _, Error(Nil) -> Ok(Bundle(items:))
  }
}

/// The first name given twice.
fn repeated(names: List(String)) -> Result(String, Nil) {
  list.fold_until(names, #(set.new(), Error(Nil)), fn(acc, name) {
    case set.contains(acc.0, name) {
      True -> list.Stop(#(acc.0, Ok(name)))
      False -> list.Continue(#(set.insert(acc.0, name), Error(Nil)))
    }
  }).1
}

/// The bundle's items, in order.
pub fn items(bundle: Bundle(o)) -> List(#(Item, o)) {
  bundle.items
}

/// The JSON form of a bundle: an array of
/// `{"item": name, "command": <the command>}` in order, each command
/// written exactly by `of`. Decoding refuses a name that `vocabulary.item`
/// refuses and a name given twice. The schema is an array of such objects,
/// with the command's schema from `of`.
///
/// Internal: `decisions.bundle_point` is its one caller, so the only point
/// over this codec is a bundle point. An application reads the codec back
/// with `decisions.codec(point)`.
@internal
pub fn codec(of command: Codec(o)) -> Codec(Bundle(o)) {
  let command = wire.blueprint(command)
  let assert Ok(placeholder_item) = vocabulary.item(name: "item")
  let item =
    blueprint.try_map(
      blueprint.string(),
      decode: fn(name) {
        vocabulary.item(name:)
        |> result.replace_error(
          "an item name must be non-empty and hold no slash",
        )
      },
      encode: fn(item) { Ok(vocabulary.item_name(item)) },
      placeholder: placeholder_item,
    )
  let entry = {
    use name <- blueprint.field("item", item, get: fn(pair: #(Item, o)) {
      pair.0
    })
    use given <- blueprint.field("command", command, get: fn(pair: #(Item, o)) {
      pair.1
    })
    blueprint.success(#(name, given))
  }
  wire.codec(blueprint.try_map(
    blueprint.list(entry),
    decode: fn(items) {
      new(items)
      |> result.map_error(fn(fault) {
        case fault {
          Empty -> "a bundle holds at least one item"
          RepeatedItem(item:) -> "the item " <> item <> " is given twice"
        }
      })
    },
    encode: fn(bundle) { Ok(bundle.items) },
    placeholder: Bundle(items: []),
  ))
}

/// What became of one item between the recommended list and the final
/// one, matched by name. `moved` says a kept or corrected item does not
/// keep its place relative to the other items both lists hold; an added or
/// removed item has no place in one of the lists, so it carries none.
///
/// Items are matched by name only: renaming an item reads as the old name
/// removed and the new one added, and reusing a name for another command
/// reads as that item corrected.
pub type Change(o) {
  /// In both lists with the same command.
  Kept(command: o, moved: Bool)
  /// In both lists, with the command changed from `from` to `to`.
  Corrected(from: o, to: o, moved: Bool)
  /// Only in the recommended list.
  Removed(command: o)
  /// Only in the final list.
  Added(command: o)
}

/// One item of a `diff`.
pub type ItemDiff(o) {
  ItemDiff(item: Item, change: Change(o))
}

/// Whether the change moved the item: true only for a kept or corrected
/// item that changed place.
pub fn is_moved(change: Change(o)) -> Bool {
  case change {
    Kept(moved:, ..) | Corrected(moved:, ..) -> moved
    Removed(_) | Added(_) -> False
  }
}

/// What changed between `recommended` and `final`, item by item, matched
/// by name. The items come in the final list's order, then the removed
/// items in the recommended order.
///
/// `moved` is True for a kept or corrected item outside the longest common
/// subsequence of the names both lists hold, so the fewest items read as
/// moved; added and removed items carry no `moved`. When several
/// subsequences are equally long, the one that keeps the recommended list's
/// items placed earliest is chosen: of two swapped items, the one the
/// recommendation put second reads as moved.
pub fn diff(recommended: Bundle(o), final: Bundle(o)) -> List(ItemDiff(o)) {
  let proposed = recommended.items
  let names = fn(items: List(#(Item, o))) {
    list.map(items, fn(item) { vocabulary.item_name(item.0) })
  }
  let in_final = set.from_list(names(final.items))
  let in_proposed = set.from_list(names(proposed))
  let common_proposed = list.filter(names(proposed), set.contains(in_final, _))
  let common_final =
    list.filter(names(final.items), set.contains(in_proposed, _))
  let staying = set.from_list(common_subsequence(common_proposed, common_final))
  let ahead =
    list.map(final.items, fn(item) {
      let #(name, command) = item
      case list.find(proposed, fn(pair) { pair.0 == name }) {
        Ok(#(_, was)) if was == command ->
          ItemDiff(
            name,
            Kept(
              command,
              moved: !set.contains(staying, vocabulary.item_name(name)),
            ),
          )
        Ok(#(_, was)) ->
          ItemDiff(
            name,
            Corrected(
              from: was,
              to: command,
              moved: !set.contains(staying, vocabulary.item_name(name)),
            ),
          )
        Error(Nil) -> ItemDiff(name, Added(command))
      }
    })
  let removed =
    list.filter_map(proposed, fn(item) {
      case set.contains(in_final, vocabulary.item_name(item.0)) {
        True -> Error(Nil)
        False -> Ok(ItemDiff(item.0, Removed(item.1)))
      }
    })
  list.append(ahead, removed)
}

/// The names of a longest common subsequence of two lists of the same
/// distinct names, preferring the names that come earliest in `proposed`
/// when several are equally long. With distinct names it is the longest
/// increasing run of `final`'s names by their place in `proposed`.
fn common_subsequence(
  proposed: List(String),
  final: List(String),
) -> List(String) {
  let place =
    list.index_fold(proposed, dict.new(), fn(table, name, i) {
      dict.insert(table, name, i)
    })
  let placed =
    list.map(final, fn(name) {
      #(name, dict.get(place, name) |> result.unwrap(0))
    })
  // Each name with the length of the longest increasing run that starts
  // at it, in `final`'s order.
  let scored =
    list.fold(list.reverse(placed), [], fn(later, item) {
      let longest =
        list.fold(later, 0, fn(best, after: #(String, Int, Int)) {
          case after.1 > item.1 && after.2 > best {
            True -> after.2
            False -> best
          }
        })
      [#(item.0, item.1, longest + 1), ..later]
    })
  let need = list.fold(scored, 0, fn(best, item) { int_max(best, item.2) })
  pick(scored, -1, need, [])
}

/// Choose, among the names after the last one chosen, the one placed
/// earliest in `proposed` that still starts a run of `need`.
fn pick(
  rest: List(#(String, Int, Int)),
  last: Int,
  need: Int,
  chosen: List(String),
) -> List(String) {
  let candidates =
    list.filter(rest, fn(item) { item.1 > last && item.2 == need })
  case
    need > 0,
    list.reduce(candidates, fn(a, b) {
      case a.1 <= b.1 {
        True -> a
        False -> b
      }
    })
  {
    True, Ok(next) -> {
      let after =
        list.drop_while(rest, fn(item) { item.0 != next.0 }) |> list.drop(1)
      pick(after, next.1, need - 1, [next.0, ..chosen])
    }
    _, _ -> list.reverse(chosen)
  }
}

fn int_max(a: Int, b: Int) -> Int {
  case a > b {
    True -> a
    False -> b
  }
}
