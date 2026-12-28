//// How the desks of a bundle point and its delegate points are connected
//// (`delegating`, `returning_to`): several delegates of one bundle point, one
//// delegate of several bundle points, and a desk that is not connected.

import decisions.{type Bundled, type Desk, type Ordinary, Gated}
import decisions/bundle.{type Bundle}
import decisions/entry
import decisions/fact
import decisions/item_policy
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/vocabulary.{
  Approve, Manifest, Reason, Recommendation, RuleFired, Rules, Trigger,
}
import decisions/wire
import gleam/list
import gleam/option.{type Option, None, Some}
import support/bundles
import support/policies
import support/proposing
import support/world.{type World}

fn tool(name: String) -> fn(o) -> decisions.Gated(o, Tx) {
  fn(_) {
    Gated(name:, guard: fn(_, _) { Ok([]) }, execute: fn(_, _) { Ok(Nil) })
  }
}

fn asking(role: String) -> policy.Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding(role))
}

fn command() -> fact.Key(String) {
  fact.text("command")
}

/// A bundle desk that hands `refund` to `refunds` and every other item to
/// `review`, connected to neither.
fn alone(point: String) -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [
        item_policy.When(
          policy.is(command(), "refund"),
          item_policy.HandTo("refunds"),
        ),
      ],
      otherwise: item_policy.HandTo("review"),
    )
  decisions.desk(
    decisions.bundle_point(point, of: wire.text())
      |> decisions.hands_to("review")
      |> decisions.hands_to("refunds")
      |> decisions.item_fact(command(), fn(text) { text }),
    drives: tool("send"),
    under: fn(_) { Ok(asking("finance")) },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(items) })
}

fn connected(point: String) -> Desk(Bundle(String), Bundled, Tx) {
  alone(point)
  |> decisions.delegating(to: review)
  |> decisions.delegating(to: refunds)
}

fn orders() -> Desk(Bundle(String), Bundled, Tx) {
  connected("orders")
}

fn invoices() -> Desk(Bundle(String), Bundled, Tx) {
  connected("invoices")
}

fn delegate_at(point: String) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point(point, wire.text()),
    drives: tool("return"),
    under: fn(_) { Ok(asking("finance")) },
    over: memory.port(),
  )
}

fn review() -> Desk(String, Ordinary, Tx) {
  delegate_at("review")
  |> decisions.returning_to(orders)
  |> decisions.returning_to(invoices)
}

fn refunds() -> Desk(String, Ordinary, Tx) {
  delegate_at("refunds")
  |> decisions.returning_to(orders)
}

fn recommend(
  w: World,
  desk: Desk(Bundle(String), Bundled, Tx),
  key: String,
  items: List(#(String, String)),
) -> Result(occurrence.Occurrence(Bundle(String)), decisions.Refusal) {
  world.in_tx(w, proposing.recommend_once(
    desk,
    _,
    key:,
    proposal: proposing.proposal(
      trigger: Trigger(kind: "message", id: key),
      about: world.ana,
      context: Manifest(refs: [], renderer: "r-1"),
      recommending: Recommendation(
        output: bundles.bundle_of(items),
        by: Rules("rules", "1"),
        explanation: RuleFired("order"),
        signals: [],
        reads: vocabulary.no_reads,
      ),
    ),
  ))
}

fn approve(
  w: World,
  desk: Desk(String, Ordinary, Tx),
  key: String,
) -> Result(decisions.VerdictAnswer(String), decisions.Refusal) {
  world.in_tx(w, world.open_and_decide(
    desk,
    _,
    proposing.key_of(key),
    world.bia,
    Approve,
  ))
}

/// Who approved each item, with the point that returned it.
fn returns(
  w: World,
  desk: Desk(Bundle(String), Bundled, Tx),
  key: String,
) -> List(#(String, String, Option(String))) {
  world.read(w, desk, proposing.key_of(key)).entries
  |> list.filter_map(fn(one) {
    case one.event {
      entry.Returned(from:, item:, by:, result: entry.DelegateApproved, ..) ->
        Ok(#(from, vocabulary.item_name(item), by))
      _ -> Error(Nil)
    }
  })
}

/// Each item is recommended at the point it was handed to and returns from
/// it.
pub fn a_bundle_hands_items_to_several_delegates_test() -> Nil {
  let w = world.new()
  let assert Ok(made) =
    recommend(w, orders(), "order", [#("a", "invoice"), #("b", "refund")])
  assert occurrence.outstanding(made) == [#("a", "review"), #("b", "refunds")]
  let assert Ok(_) = approve(w, refunds(), "order/b/1")
  let assert Ok(_) = approve(w, review(), "order/a/1")
  assert returns(w, orders(), "order")
    == [#("refunds", "b", Some("bia")), #("review", "a", Some("bia"))]
}

/// One delegate point serves two bundle points. A result goes to the bundle
/// that handed the item over, whichever desk was connected last.
pub fn a_delegate_returns_to_the_bundle_point_that_handed_the_item_over_test() -> Nil {
  let w = world.new()
  let assert Ok(_) = recommend(w, orders(), "order", [#("a", "ship")])
  let assert Ok(_) = recommend(w, invoices(), "invoice", [#("a", "send")])
  let assert Ok(_) = approve(w, review(), "order/a/1")
  assert returns(w, orders(), "order") == [#("review", "a", Some("bia"))]
  assert returns(w, invoices(), "invoice") == []
  let assert Ok(_) = approve(w, review(), "invoice/a/1")
  assert returns(w, invoices(), "invoice") == [#("review", "a", Some("bia"))]
}

/// The bundle desk names no desk for the point its item policy hands to, so
/// nothing is recommended.
pub fn an_item_for_a_point_that_is_not_connected_is_refused_test() -> Nil {
  let w = world.new()
  let half = alone("orders") |> decisions.delegating(to: review)
  assert recommend(w, half, "order", [#("b", "refund")])
    == Error(decisions.HandOverFailed(
      point: "refunds",
      reason: "no delegate point is wired to judge an item at refunds",
    ))
  assert memory.entries(w.db, proposing.key_of("order")) == []
}

/// A bundle that ends must recall the item that is out. A desk that cannot
/// reach the delegate leaves both waiting.
pub fn a_bundle_does_not_end_without_recalling_its_delegate_test() -> Nil {
  let w = world.new()
  let assert Ok(_) = recommend(w, orders(), "order", [#("a", "ship")])
  let reject = fn(desk) {
    let card = bundles.card(w, desk, "order", world.bia)
    world.in_tx(
      w,
      decisions.reject_bundle(
        desk,
        _,
        card,
        reason: Reason("wrong", None),
        reasons: [],
      ),
    )
  }
  assert reject(alone("orders"))
    == Error(decisions.RecallFailed(
      point: "review",
      reason: "no delegate point is wired to recall an item from review",
    ))
  let out = world.read(w, review(), proposing.key_of("order/a/1"))
  let assert occurrence.Awaiting(_) = out.status
  let assert Ok(_) = reject(orders())
  let recalled = world.read(w, review(), proposing.key_of("order/a/1"))
  let assert occurrence.Expired(_) = recalled.status
  Nil
}

/// The verdict on a handed-over item is refused when the delegate desk is
/// connected to no bundle desk, or to none that holds the bundle: the bundle
/// would wait until its deadline for a result that was given.
pub fn a_delegate_does_not_settle_without_returning_test() -> Nil {
  let w = world.new()
  let assert Ok(_) = recommend(w, orders(), "order", [#("a", "ship")])
  assert approve(w, delegate_at("review"), "order/a/1")
    == Error(decisions.ReturnFailed("no bundle desk is wired to return to"))
  let elsewhere = delegate_at("review") |> decisions.returning_to(invoices)
  assert approve(w, elsewhere, "order/a/1")
    == Error(
      decisions.ReturnFailed(decisions.describe(decisions.UnknownOccurrence)),
    )
  let assert Ok(_) = approve(w, review(), "order/a/1")
  assert returns(w, orders(), "order") == [#("review", "a", Some("bia"))]
}
