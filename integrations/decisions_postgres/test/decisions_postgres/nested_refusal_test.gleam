//// A wake-up that ends a bundle recalls what it handed over, and one that
//// ends a delegate returns to its bundle. When the desk the handler calls
//// refuses, the wake-up did not act: its record still waits, so the wake-up
//// must still be there, and the record itself is not at fault.

import decisions.{type Bundled, type Desk, type Ordinary, DeskRefused, Gated}
import decisions/bundle.{type Bundle}
import decisions/item_policy
import decisions/page
import decisions/store
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions/wire
import decisions_postgres.{type Tx}
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import kit

type Names {
  Names(orders: String, review: String)
}

type Recalling =
  fn(Tx, decisions.Recall) -> Result(Nil, decisions.HandlerFailure)

fn orders(
  store: decisions_postgres.Store,
  names: Names,
  recall: Recalling,
) -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [],
      otherwise: item_policy.HandTo(names.review),
    )
  decisions.desk(
    decisions.bundle_point(names.orders, of: wire.text())
      |> decisions.hands_to(names.review)
      |> decisions.valid_for(duration.hours(1)),
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(kit.ask()) },
    over: decisions_postgres.port(store),
  )
  |> decisions.item_policy(under: fn(_) { Ok(items) })
  |> decisions.handing_over(
    hand: fn(tx, hand_over) {
      decisions.take(review(store, names, names.orders), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(DeskRefused)
    },
    recall:,
  )
}

/// The delegate point, which returns to the bundle point `to`.
fn review(
  store: decisions_postgres.Store,
  names: Names,
  to: String,
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point(names.review, wire.text())
      |> decisions.valid_for(duration.hours(1)),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(kit.ask()) },
    over: decisions_postgres.port(store),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(
      orders(store, Names(..names, orders: to), recalled),
      tx,
      sent,
    )
    |> result.replace(Nil)
    |> result.map_error(DeskRefused)
  })
}

/// A bundle whose one item is out, and its key.
fn handed_out(env: kit.Env, desk: Desk(Bundle(String), Bundled, Tx)) -> String {
  let id = kit.tag("order")
  let assert Ok(item) = vocabulary.item(name: "refund")
  let assert Ok(output) = bundle.new([#(item, "refund 80")])
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: id,
      proposal: kit.propose(
        trigger: Trigger("message", id),
        about: kit.ana,
        context: Manifest(refs: [], renderer: "r-1"),
        recommending: Recommendation(
          output:,
          by: Rules("rules", "1"),
          explanation: RuleFired("refund"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  id
}

fn status(env: kit.Env, id: String) -> String {
  let assert Ok(Some(head)) =
    decisions_postgres.head(env.pool, occurrence: kit.key_of(id))
  store.status_name(head.status)
}

/// Deliver what is due in two hours with the `broken` waker, which fails,
/// and then with the `repaired` one. Answers the record's status after each:
/// a wake-up that was dropped or set aside would not run again.
fn delivered(env: kit.Env, id: String, broken, repaired) -> #(String, String) {
  let deliver = fn(waker) {
    let assert Ok(_) =
      decisions_postgres.deliver_due(
        later(env),
        env.pool,
        [waker],
        limit: page.size(10_000),
      )
    status(env, id)
  }
  let failed = deliver(decisions.waker(broken))
  #(failed, deliver(decisions.waker(repaired)))
}

fn recalled(_: Tx, _: decisions.Recall) {
  Ok(Nil)
}

fn later(env: kit.Env) -> decisions_postgres.Store {
  decisions_postgres.with_clock_offset(env.store, duration.hours(2))
}

/// The control: a failure of the application's own keeps the wake-up.
pub fn a_recall_that_fails_keeps_the_bundles_wake_up_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let failing = fn(_, _) { Error(decisions.ApplicationFailed("closed")) }
  let id = handed_out(env, orders(env.store, names, failing))
  let desk = orders(later(env), names, _)
  assert delivered(env, id, desk(failing), desk(recalled))
    == #("awaiting", "expired")
}

/// The nested desk refuses as if its own record had moved on. That says
/// nothing about the bundle.
pub fn a_recall_refused_for_good_keeps_the_bundles_wake_up_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let refusing = fn(_, _) { Error(DeskRefused(decisions.NotAwaiting)) }
  let id = handed_out(env, orders(env.store, names, refusing))
  let desk = orders(later(env), names, _)
  assert delivered(env, id, desk(refusing), desk(recalled))
    == #("awaiting", "expired")
}

/// The bundle recalls at a desk of the wrong point, which knows no such
/// delegate. The bundle must not end at its deadline without it.
pub fn a_recall_at_the_wrong_desk_keeps_the_bundles_wake_up_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let recall_at = fn(point) {
    fn(tx, recall) {
      let at = review(env.store, Names(..names, review: point), names.orders)
      decisions.recall(at, tx, recall) |> result.map_error(DeskRefused)
    }
  }
  let id = handed_out(env, orders(env.store, names, recalled))
  let desk = orders(later(env), names, _)
  assert delivered(
      env,
      id,
      desk(recall_at(kit.tag("elsewhere"))),
      desk(recall_at(names.review)),
    )
    == #("awaiting", "expired")
}

/// The delegate returns to a desk of the wrong point, which knows no such
/// bundle.
pub fn a_return_refused_for_good_keeps_the_delegates_wake_up_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let id = handed_out(env, orders(env.store, names, recalled))
  let out = id <> "/refund/1"
  let desk = review(later(env), names, _)
  assert delivered(env, out, desk(kit.tag("elsewhere")), desk(names.orders))
    == #("awaiting", "expired")
}

/// The delegate's record does not decode. The bundle's does, so the bundle
/// is not set aside for it.
pub fn an_unreadable_delegate_does_not_set_its_bundle_aside_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let refusing = fn(_, _) {
    Error(DeskRefused(decisions.Unreadable("entry recommended at 1")))
  }
  let id = handed_out(env, orders(env.store, names, refusing))
  let desk = orders(later(env), names, _)
  assert delivered(env, id, desk(refusing), desk(recalled))
    == #("awaiting", "expired")
}
