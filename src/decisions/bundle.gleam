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

import decisions/key.{type Key}
import decisions/vocabulary.{type Item, type Reason}
import decisions/wire.{type Codec}
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import json/blueprint/codec as blueprint
import json/blueprint/value.{type Value}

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
        |> result.replace_error("an item name must be non-empty")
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

/// The command of the item named in a bundle's JSON form, as `codec`
/// wrote it, so a reader that holds only the point's codec can take one
/// command out of an encoded list. `Error(Nil)` when the form holds no
/// such item.
@internal
pub fn encoded_command(
  encoded: Value,
  item name: String,
) -> Result(Value, Nil) {
  case encoded {
    value.Array(entries) ->
      list.find_map(entries, fn(entry) {
        case entry {
          value.Object(members) ->
            case
              list.key_find(members, "item"),
              list.key_find(members, "command")
            {
              Ok(value.String(found)), Ok(command) if found == name ->
                Ok(command)
              _, _ -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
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

// -- An operator's judgment ------------------------------------------------------

/// One operator's judgment of a bundle, item by item, started from a card
/// (`decisions.judging(card)`) and given in one atomic act with
/// `decisions.decide_bundle` (ADR 0078). Each function names one item and
/// says what the operator did with it; an item the judgment never names
/// stands as the item policy pre-judged it.
///
/// A judgment holds only what the operator did, in order, and which showing
/// it answers. It holds nothing about the bundle: the list shown, the items
/// the item policy set aside and the items out with a delegate point are
/// read from the record when the judgment is given or previewed, so none of
/// them can be invented. A mistake (an item the list does not hold, or one
/// added twice) is found then, and refused.
pub opaque type Judgment(o) {
  Judgment(
    occurrence: Key,
    seen: Int,
    /// What the operator did, the latest first.
    acts: List(Act(o)),
  )
}

type Act(o) {
  Keep(item: Item, reason: Option(Reason))
  Change(item: Item, command: o, reason: Reason)
  Remove(item: Item, reason: Reason)
  Add(item: Item, command: o, after: Option(Item), reason: Reason)
  Move(item: Item, after: Option(Item))
  HandOver(item: Item, point: String)
  Whole(final: Bundle(o), reasons: List(#(Item, Reason)))
}

/// A judgment applied to the bundle its card showed (`apply`): the list it
/// leaves, the items it judged, its reasons, the items it hands over and
/// its mistakes. The library builds one when a judgment is given or
/// previewed.
pub opaque type Applied(o) {
  Applied(
    shown: Bundle(o),
    /// Items the item policy pre-denied, in the recommended order, each
    /// with the name of the item it followed there.
    set_aside: List(#(#(Item, o), List(String))),
    items: List(#(Item, o)),
    judged: List(String),
    reasons: List(#(Item, Reason)),
    hand_over: List(#(Item, String)),
    /// Items out with a delegate point: only their delegate judges them.
    out: List(String),
    /// The points an item may be handed to.
    delegates: List(String),
    faults: List(JudgmentFault),
  )
}

/// A mistake in a judgment.
pub type JudgmentFault {
  /// The judgment names an item the list does not hold. Only `keep` puts
  /// back an item the item policy set aside.
  NotInList(item: String)
  /// The judgment adds an item whose name the list already holds.
  AlreadyInList(item: String)
  /// The judgment names an item that is out with a delegate point.
  ItemIsOut(item: String)
  /// The judgment both hands an item over and judges it.
  HandedAndJudged(item: String)
  /// The judgment hands an item to a point the bundle point does not
  /// declare as a delegate (`decisions.hands_to`).
  NotADelegate(point: String)
}

/// A judgment that names nothing yet, answering the showing numbered
/// `seen` of the occurrence named. `decisions.judging(card)` starts one
/// from a card; given with another card it is refused.
pub fn judging(occurrence occurrence: Key, seen seen: Int) -> Judgment(o) {
  Judgment(occurrence:, seen:, acts: [])
}

/// The showing a judgment answers: the occurrence and the sequence number
/// of the card's `opened` entry.
pub fn showing(judgment: Judgment(o)) -> #(Key, Int) {
  #(judgment.occurrence, judgment.seen)
}

fn then(judgment: Judgment(o), act: Act(o)) -> Judgment(o) {
  Judgment(..judgment, acts: [act, ..judgment.acts])
}

/// Keep `item` as it is. Keeping an item the item policy pre-denied puts
/// it back where it was recommended, and needs a reason.
pub fn keep(
  judgment: Judgment(o),
  item: Item,
  reason reason: Option(Reason),
) -> Judgment(o) {
  then(judgment, Keep(item:, reason:))
}

/// Replace the command of `item` with `command`, for `reason`.
pub fn change(
  judgment: Judgment(o),
  item: Item,
  to command: o,
  reason reason: Reason,
) -> Judgment(o) {
  then(judgment, Change(item:, command:, reason:))
}

/// Take `item` out of the list, for `reason`.
pub fn remove(
  judgment: Judgment(o),
  item: Item,
  reason reason: Reason,
) -> Judgment(o) {
  then(judgment, Remove(item:, reason:))
}

/// Add `command` named `item` after the item `after`, or first when
/// `after` is `None`, for `reason`: a command the recommender missed.
pub fn add(
  judgment: Judgment(o),
  item: Item,
  command: o,
  after after: Option(Item),
  reason reason: Reason,
) -> Judgment(o) {
  then(judgment, Add(item:, command:, after:, reason:))
}

/// Move `item` after the item `after`, or first when `after` is `None`. A
/// move alone needs no reason.
pub fn move(
  judgment: Judgment(o),
  item: Item,
  after after: Option(Item),
) -> Judgment(o) {
  then(judgment, Move(item:, after:))
}

/// Hand `item` to the delegate point named `point`, where someone judges
/// it alone; it stays in the list as it is until it returns.
pub fn hand_over(
  judgment: Judgment(o),
  item: Item,
  to point: String,
) -> Judgment(o) {
  then(judgment, HandOver(item:, point:))
}

/// Judge every item at once: the list becomes `final`, and every item of
/// the list shown or of `final` counts as judged, with `reasons` given by
/// item. For an interface that edits the whole list rather than item by
/// item; the reason rules are the same. An item out with a delegate point
/// is left unjudged, and must stand in `final` as it is.
pub fn whole(
  judgment: Judgment(o),
  final final: Bundle(o),
  reasons reasons: List(#(Item, Reason)),
) -> Judgment(o) {
  then(judgment, Whole(final:, reasons:))
}

/// The judgment applied to `shown`, the list its card showed. `set_aside`
/// holds the items the item policy pre-denied, each with the names of the
/// recommended items before it, so keeping one puts it back where it was
/// recommended; `out` names the items out with a delegate point, which a
/// judgment may not name; `delegates` names the points an item may be
/// handed to. `decisions.decide_bundle` and `decisions.preview` read the
/// first three from the record and the last from the point; a caller that
/// supplies its own learns what the judgment would do to that list, and
/// decides nothing.
pub fn apply(
  judgment: Judgment(o),
  to shown: Bundle(o),
  set_aside set_aside: List(#(#(Item, o), List(String))),
  out out: List(String),
  delegates delegates: List(String),
) -> Applied(o) {
  let start =
    Applied(
      shown:,
      set_aside:,
      items: shown.items,
      judged: [],
      reasons: [],
      hand_over: [],
      out:,
      delegates:,
      faults: [],
    )
  list.fold(list.reverse(judgment.acts), start, fn(applied, act) {
    case act {
      Keep(item:, reason:) -> apply_keep(applied, item, reason)
      Change(item:, command:, reason:) ->
        apply_change(applied, item, command, reason)
      Remove(item:, reason:) -> apply_remove(applied, item, reason)
      Add(item:, command:, after:, reason:) ->
        apply_add(applied, item, command, after, reason)
      Move(item:, after:) -> apply_move(applied, item, after)
      HandOver(item:, point:) -> apply_hand_over(applied, item, point)
      Whole(final:, reasons:) -> apply_whole(applied, final, reasons)
    }
  })
}

fn apply_keep(
  judgment: Applied(o),
  item: Item,
  reason: Option(Reason),
) -> Applied(o) {
  let name = vocabulary.item_name(item)
  let judgment = with_reason(judgment, item, reason)
  case holds(judgment.items, name) {
    True -> judged(judgment, name)
    False ->
      case
        list.find(judgment.set_aside, fn(one) {
          vocabulary.item_name(one.0.0) == name
        })
      {
        Ok(#(command, before)) ->
          Applied(
            ..judged(judgment, name),
            items: insert_after_any(judgment.items, before, command),
          )
        Error(Nil) -> fault(judgment, NotInList(name))
      }
  }
}

fn apply_change(
  judgment: Applied(o),
  item: Item,
  command: o,
  reason: Reason,
) -> Applied(o) {
  let name = vocabulary.item_name(item)
  case holds(judgment.items, name) {
    True ->
      Applied(
        ..judged(with_reason(judgment, item, Some(reason)), name),
        items: list.map(judgment.items, fn(one) {
          case vocabulary.item_name(one.0) == name {
            True -> #(one.0, command)
            False -> one
          }
        }),
      )
    False -> fault(judgment, NotInList(name))
  }
}

fn apply_remove(
  judgment: Applied(o),
  item: Item,
  reason: Reason,
) -> Applied(o) {
  let name = vocabulary.item_name(item)
  case holds(judgment.items, name) {
    True ->
      Applied(
        ..judged(with_reason(judgment, item, Some(reason)), name),
        items: list.filter(judgment.items, fn(one) {
          vocabulary.item_name(one.0) != name
        }),
      )
    False -> fault(judgment, NotInList(name))
  }
}

fn apply_add(
  judgment: Applied(o),
  item: Item,
  command: o,
  after: Option(Item),
  reason: Reason,
) -> Applied(o) {
  let name = vocabulary.item_name(item)
  case holds(judgment.items, name), after {
    True, _ -> fault(judgment, AlreadyInList(name))
    False, Some(before) ->
      case holds(judgment.items, vocabulary.item_name(before)) {
        True ->
          Applied(
            ..judged(with_reason(judgment, item, Some(reason)), name),
            items: insert_after_any(
              judgment.items,
              [vocabulary.item_name(before)],
              #(item, command),
            ),
          )
        False -> fault(judgment, NotInList(vocabulary.item_name(before)))
      }
    False, None ->
      Applied(..judged(with_reason(judgment, item, Some(reason)), name), items: [
        #(item, command),
        ..judgment.items
      ])
  }
}

fn apply_move(
  judgment: Applied(o),
  item: Item,
  after: Option(Item),
) -> Applied(o) {
  let name = vocabulary.item_name(item)
  case
    list.find(judgment.items, fn(one) { vocabulary.item_name(one.0) == name })
  {
    Error(Nil) -> fault(judgment, NotInList(name))
    Ok(moving) -> {
      let rest =
        list.filter(judgment.items, fn(one) {
          vocabulary.item_name(one.0) != name
        })
      case after {
        None -> Applied(..judged(judgment, name), items: [moving, ..rest])
        Some(before) ->
          case holds(rest, vocabulary.item_name(before)) {
            True ->
              Applied(
                ..judged(judgment, name),
                items: insert_after_any(
                  rest,
                  [vocabulary.item_name(before)],
                  moving,
                ),
              )
            False -> fault(judgment, NotInList(vocabulary.item_name(before)))
          }
      }
    }
  }
}

fn apply_hand_over(
  judgment: Applied(o),
  item: Item,
  point: String,
) -> Applied(o) {
  let name = vocabulary.item_name(item)
  use <- bool.lazy_guard(!list.contains(judgment.delegates, point), fn() {
    fault(judgment, NotADelegate(point))
  })
  case
    holds(judgment.items, name),
    list.contains(judgment.out, name),
    list.contains(judgment.judged, name)
  {
    True, True, _ -> fault(judgment, ItemIsOut(name))
    True, False, True -> fault(judgment, HandedAndJudged(name))
    True, False, False ->
      Applied(
        ..judgment,
        hand_over: list.append(
          list.filter(judgment.hand_over, fn(one) {
            vocabulary.item_name(one.0) != name
          }),
          [#(item, point)],
        ),
      )
    False, _, _ -> fault(judgment, NotInList(name))
  }
}

/// The list as the judgment leaves it, or why it cannot be a bundle (every
/// item removed: reject the list instead).
pub fn outcome(judgment: Applied(o)) -> Result(Bundle(o), Fault) {
  new(judgment.items)
}

/// Every item the judgment named, in the order first named, and whether it
/// is in the list the judgment leaves.
pub fn judged_items(judgment: Applied(o)) -> List(#(String, Bool)) {
  list.map(judgment.judged, fn(name) { #(name, holds(judgment.items, name)) })
}

/// The reasons the judgment gave, by item, in the order given.
pub fn reasons(judgment: Applied(o)) -> List(#(Item, Reason)) {
  judgment.reasons
}

/// The items handed over, each with its delegate point.
pub fn handed_over(judgment: Applied(o)) -> List(#(Item, String)) {
  judgment.hand_over
}

/// The mistakes in the judgment, in the order made.
pub fn faults(judgment: Applied(o)) -> List(JudgmentFault) {
  judgment.faults
}

fn holds(items: List(#(Item, o)), name: String) -> Bool {
  list.any(items, fn(one) { vocabulary.item_name(one.0) == name })
}

fn judged(judgment: Applied(o), name: String) -> Applied(o) {
  let handed =
    list.any(judgment.hand_over, fn(one) { vocabulary.item_name(one.0) == name })
  case
    list.contains(judgment.out, name),
    handed,
    list.contains(judgment.judged, name)
  {
    True, _, _ -> fault(judgment, ItemIsOut(name))
    _, True, _ -> fault(judgment, HandedAndJudged(name))
    False, False, True -> judgment
    False, False, False ->
      Applied(..judgment, judged: list.append(judgment.judged, [name]))
  }
}

fn with_reason(
  judgment: Applied(o),
  item: Item,
  reason: Option(Reason),
) -> Applied(o) {
  case reason {
    Some(reason) ->
      Applied(
        ..judgment,
        reasons: list.append(judgment.reasons, [#(item, reason)]),
      )
    None -> judgment
  }
}

fn fault(judgment: Applied(o), fault: JudgmentFault) -> Applied(o) {
  Applied(..judgment, faults: list.append(judgment.faults, [fault]))
}

/// `item` placed after the last item of `items` whose name is in `before`,
/// or first when none is.
fn insert_after_any(
  items: List(#(Item, o)),
  before: List(String),
  item: #(Item, o),
) -> List(#(Item, o)) {
  let last =
    list.index_fold(items, -1, fn(found, one, index) {
      case list.contains(before, vocabulary.item_name(one.0)) {
        True -> index
        False -> found
      }
    })
  let #(head, tail) = list.split(items, last + 1)
  list.flatten([head, [item], tail])
}

fn apply_whole(
  judgment: Applied(o),
  final: Bundle(o),
  reasons: List(#(Item, Reason)),
) -> Applied(o) {
  let names =
    list.append(judgment.items, final.items)
    |> list.map(fn(one) { vocabulary.item_name(one.0) })
    |> list.unique
  let find = fn(items: List(#(Item, o)), name) {
    list.find(items, fn(one) { vocabulary.item_name(one.0) == name })
    |> result.map(fn(one) { one.1 })
  }
  // An item out with a delegate point is left unjudged, and must stand
  // in `final` as it is.
  let judgment =
    list.fold(names, judgment, fn(judgment, name) {
      case list.contains(judgment.out, name) {
        True ->
          case find(judgment.items, name) == find(final.items, name) {
            True -> judgment
            False -> fault(judgment, ItemIsOut(name))
          }
        False -> judged(judgment, name)
      }
    })
  Applied(
    ..judgment,
    items: final.items,
    reasons: list.append(judgment.reasons, reasons),
  )
}
