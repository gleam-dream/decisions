//// A wake-up that ends a bundle recalls what it handed over, and one that
//// ends a delegate returns to its bundle. When the desk the handler calls
//// refuses, the wake-up did not act: its record still waits, so the wake-up
//// must still be there, and the record itself is not at fault.

import decisions.{type Bundled, type Desk, type Ordinary, DeskRefused, Gated}
import decisions/bundle.{type Bundle}
import decisions/item_policy
import decisions/store
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions/wire
import decisions_postgres.{type Tx}
import gleam/dynamic/decode
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import kit
import pog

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
      orders(store, Names(..names, orders: to), fn(_, _) { Ok(Nil) }),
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

/// Deliver what is due in two hours to these wakers, and answer how many
/// wake-ups of `id` are then left.
fn delivered(env: kit.Env, wakers, id: String) -> Int {
  let assert Ok(_) =
    decisions_postgres.deliver_due(later(env), env.pool, wakers, limit: 10_000)
  kit.scalar(
    env.db,
    "SELECT count(*)::bigint FROM decisions_wakes WHERE occurrence_id = $1",
    [pog.text(id)],
    decode.int,
  )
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
  let left =
    delivered(env, [decisions.waker(orders(later(env), names, failing))], id)
  assert #(status(env, id), left) == #("awaiting", 1)
}

/// The nested desk refuses as if its own record had moved on. That says
/// nothing about the bundle.
pub fn a_recall_refused_for_good_keeps_the_bundles_wake_up_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let refusing = fn(_, _) { Error(DeskRefused(decisions.NotAwaiting)) }
  let id = handed_out(env, orders(env.store, names, refusing))
  let left =
    delivered(env, [decisions.waker(orders(later(env), names, refusing))], id)
  assert #(status(env, id), left) == #("awaiting", 1)
}

/// The delegate returns to a desk of the wrong point, which knows no such
/// bundle.
pub fn a_return_refused_for_good_keeps_the_delegates_wake_up_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let names = Names(kit.tag("orders"), kit.tag("review"))
  let id = handed_out(env, orders(env.store, names, fn(_, _) { Ok(Nil) }))
  let out = id <> "/refund/1"
  let elsewhere = review(later(env), names, kit.tag("elsewhere"))
  let left = delivered(env, [decisions.waker(elsewhere)], out)
  assert #(status(env, out), left) == #("awaiting", 1)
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
  let _ =
    delivered(env, [decisions.waker(orders(later(env), names, refusing))], id)
  assert kit.scalar(
    env.db,
    "SELECT set_aside_at IS NULL FROM decisions_occurrences WHERE id = $1",
    [pog.text(id)],
    decode.bool,
  )
}
