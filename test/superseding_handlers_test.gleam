//// `happened` when a handler refuses: a bundle that ends recalls the items
//// it handed over, and a delegate that ends returns to its bundle. The
//// ending and the recall, or the return, are one act: both stay or neither.
//// So a handler's refusal is the answer of `happened`, and only a record
//// that could not be read, about which nothing was written, is reported
//// beside the others.

import decisions.{
  type Bundled, type Desk, type HandlerFailure, type Ordinary, type Recall,
  type Refusal, type Return, type Supersession, ApplicationFailed, DeskRefused,
  Gated,
}
import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/item_policy
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/store
import decisions/vocabulary.{
  Manifest, Recommendation, Ref, RuleFired, Rules, Trigger,
}
import decisions/wire
import gleam/list
import gleam/result
import gleam/string
import support/bundles
import support/policies
import support/proposing
import support/world.{type World}

const event = "customer.cancelled"

/// How the two handlers under test answer.
type Handlers {
  Handlers(
    recall: fn(Tx, Recall) -> Result(Nil, HandlerFailure),
    send: fn(Tx, Return(String)) -> Result(Nil, HandlerFailure),
  )
}

fn wired() -> Handlers {
  Handlers(
    recall: fn(tx, recall) {
      decisions.recall(review(wired()), tx, recall)
      |> result.map_error(DeskRefused)
    },
    send: fn(tx, sent) {
      decisions.returned(orders(wired()), tx, sent)
      |> result.replace(Nil)
      |> result.map_error(DeskRefused)
    },
  )
}

fn asking(role: String) -> policy.Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding(role))
}

/// The bundle point hands every item to `review`.
fn orders(handlers: Handlers) -> Desk(Bundle(String), Bundled, Tx) {
  orders_at("orders", handlers)
}

fn orders_at(
  point: String,
  handlers: Handlers,
) -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [],
      otherwise: item_policy.HandTo("review"),
    )
  decisions.desk(
    decisions.bundle_point(point, of: wire.text())
      |> decisions.hands_to("review")
      |> decisions.superseded_by(event),
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(asking("ops")) },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(items) })
  |> decisions.handing_over(
    hand: fn(tx, hand_over) {
      decisions.take(review(wired()), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(DeskRefused)
    },
    recall: handlers.recall,
  )
}

fn review(handlers: Handlers) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("review", wire.text()) |> decisions.superseded_by(event),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(asking("finance")) },
    over: memory.port(),
  )
  |> decisions.returning(with: handlers.send)
}

/// A bundle under `key` whose one item is out at `review`.
fn handed_out(w: World, key: String) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, proposing.recommend_once(
      orders(wired()),
      _,
      key:,
      proposal: proposing.proposal(
        trigger: Trigger(kind: "message", id: key),
        about: world.ana,
        context: Manifest(refs: [Ref("message", key, "1")], renderer: "r-1"),
        recommending: Recommendation(
          output: bundles.bundle_of([#("refund", "refund 80")]),
          by: Rules("rules", "1"),
          explanation: RuleFired("refund"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  Nil
}

fn happened(
  w: World,
  desk: Desk(o, k, Tx),
) -> Result(Supersession(o), Refusal) {
  world.in_tx(w, decisions.happened(desk, _, event, about: world.ana))
}

fn stored(w: World, key: String) -> List(store.Stored) {
  memory.entries(w.db, proposing.key_of(key))
}

/// The bundle stays with its delegate, both waiting, and so does the other
/// bundle about the subject. The event given again, with the handler
/// repaired, ends all of them.
pub fn a_recall_that_fails_is_the_answer_and_nothing_ends_test() {
  let w = world.new()
  handed_out(w, "order-1")
  handed_out(w, "order-2")
  let keys = ["order-1", "order-1/refund/1", "order-2", "order-2/refund/1"]
  let before = list.map(keys, stored(w, _))
  // The first bundle's recall succeeds, the second's fails.
  let broken =
    orders(
      Handlers(..wired(), recall: fn(tx, recall) {
        world.push(tx, "recalls", decisions.recall_point(recall))
        case world.list_in(tx, "recalls") {
          [_] -> wired().recall(tx, recall)
          _ -> Error(ApplicationFailed("the ledger is closed"))
        }
      }),
    )
  assert happened(w, broken)
    == Error(decisions.RecallFailed("review", "the ledger is closed"))
  assert list.map(keys, stored(w, _)) == before

  let assert Ok(done) = happened(w, orders(wired()))
  assert list.map(done.expired, fn(known) { known.id })
    == [proposing.key_of("order-1"), proposing.key_of("order-2")]
  assert done.unreadable == []
  use out <- list.each(["order-1/refund/1", "order-2/refund/1"])
  assert world.read(w, review(wired()), proposing.key_of(out)).status
    == occurrence.Expired(ending.Recalled)
}

/// A recall can find the delegate's record unreadable. The bundle itself was
/// read, so it is not reported as a record that could not be: the recall
/// failed, and says why.
pub fn a_recall_of_an_unreadable_delegate_is_the_answer_test() {
  let w = world.new()
  handed_out(w, "order-1")
  let out = proposing.key_of("order-1/refund/1")
  memory.tamper(w.db, out, 1, "{\"not\":\"an entry\"}")
  let before = stored(w, "order-1")
  let assert Error(decisions.RecallFailed(reason:, ..)) =
    happened(w, orders(wired()))
  assert string.contains(reason, "does not decode")
  // Not `SetAside`, which would speak about the bundle, and not `Drop`.
  assert decisions.disposition(decisions.RecallFailed(point: "review", reason:))
    == decisions.Backoff
  assert stored(w, "order-1") == before
}

/// A bundle that cannot be read is reported, and the others still end with
/// their delegates.
pub fn an_unreadable_bundle_does_not_stop_the_others_test() {
  let w = world.new()
  handed_out(w, "order-1")
  handed_out(w, "order-2")
  let first = proposing.key_of("order-1")
  memory.tamper(w.db, first, 1, "{\"not\":\"an entry\"}")
  let assert Ok(done) = happened(w, orders(wired()))
  let assert [#(id, decisions.Unreadable(_))] = done.unreadable
  assert id == first
  assert list.map(done.expired, fn(known) { known.id })
    == [proposing.key_of("order-2")]
}

/// The delegate returns to the desk of another bundle point, which holds no
/// such bundle. `UnknownOccurrence` would tell a runtime to drop the event;
/// the failed return tells it to deliver the event again.
pub fn a_return_to_the_wrong_desk_is_tried_again_test() {
  let w = world.new()
  handed_out(w, "order-1")
  let keys = ["order-1", "order-1/refund/1"]
  let before = list.map(keys, stored(w, _))
  let miswired =
    review(
      Handlers(..wired(), send: fn(tx, sent) {
        decisions.returned(orders_at("invoices", wired()), tx, sent)
        |> result.replace(Nil)
        |> result.map_error(DeskRefused)
      }),
    )
  let assert Error(refusal) = happened(w, miswired)
  assert refusal
    == decisions.ReturnFailed(decisions.describe(decisions.UnknownOccurrence))
  assert decisions.disposition(refusal) == decisions.Backoff
  assert list.map(keys, stored(w, _)) == before

  let assert Ok(done) = happened(w, review(wired()))
  assert list.map(done.expired, fn(known) { known.id })
    == [proposing.key_of("order-1/refund/1")]
}

/// The bundle recalls its item at the desk of another point, which holds no
/// such delegate. An `Ok` would end the bundle while the delegate still
/// waits.
pub fn a_recall_at_the_wrong_desk_is_tried_again_test() {
  let w = world.new()
  handed_out(w, "order-1")
  let keys = ["order-1", "order-1/refund/1"]
  let before = list.map(keys, stored(w, _))
  let miswired =
    orders(
      Handlers(..wired(), recall: fn(tx, recall) {
        decisions.recall(orders(wired()), tx, recall)
        |> result.map_error(DeskRefused)
      }),
    )
  let assert Error(refusal) = happened(w, miswired)
  assert refusal
    == decisions.RecallFailed(
      point: "review",
      reason: "the recall was given to the desk of orders",
    )
  assert decisions.disposition(refusal) == decisions.Backoff
  assert list.map(keys, stored(w, _)) == before

  let assert Ok(done) = happened(w, orders(wired()))
  assert list.map(done.expired, fn(known) { known.id })
    == [proposing.key_of("order-1")]
  let out = proposing.key_of("order-1/refund/1")
  assert world.read(w, review(wired()), out).status
    == occurrence.Expired(ending.Recalled)
}

/// The bundle ended without recalling its delegate, so nobody waits for the
/// delegate's return. The refusal `NotHandedOver` says so, and the delegate
/// ends all the same.
pub fn a_return_nobody_waits_for_does_not_keep_the_delegate_test() {
  let w = world.new()
  handed_out(w, "order-1")
  let forgetful = orders(Handlers(..wired(), recall: fn(_, _) { Ok(Nil) }))
  let assert Ok(_) = happened(w, forgetful)
  let bundle = stored(w, "order-1")

  let assert Ok(done) = happened(w, review(wired()))
  let out = proposing.key_of("order-1/refund/1")
  assert list.map(done.expired, fn(known) { known.id }) == [out]
  assert world.read(w, review(wired()), out).status
    == occurrence.Expired(ending.Superseded(event))
  assert stored(w, "order-1") == bundle
}

/// The event ends the delegate, whose return fails: the bundle would wait
/// for an item that never comes back.
pub fn a_return_that_fails_is_the_answer_and_nothing_ends_test() {
  let w = world.new()
  handed_out(w, "order-1")
  let keys = ["order-1", "order-1/refund/1"]
  let before = list.map(keys, stored(w, _))
  let broken =
    review(
      Handlers(..wired(), send: fn(_, _) {
        Error(ApplicationFailed("the ledger is closed"))
      }),
    )
  assert happened(w, broken)
    == Error(decisions.ReturnFailed("the ledger is closed"))
  assert list.map(keys, stored(w, _)) == before

  let assert Ok(done) = happened(w, review(wired()))
  assert list.map(done.expired, fn(known) { known.id })
    == [proposing.key_of("order-1/refund/1")]
  let bundle = world.read(w, orders(wired()), proposing.key_of("order-1"))
  assert occurrence.outstanding(bundle) == []
}
