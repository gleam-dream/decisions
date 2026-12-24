//// A wake-up that ends a bundle recalls what it handed over, and one that
//// ends a delegate returns to its bundle. When the desk the handler calls
//// refuses, the runtime counts a failure of the wake-up: the record still
//// waits, so the job is not done, and the record itself is not at fault.

import decisions.{type Bundled, type Desk, type Ordinary, DeskRefused, Gated}
import decisions/bundle.{type Bundle}
import decisions/item_policy
import decisions/store as port_types
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions/wire
import decisions_otp/backlog
import decisions_otp/runtime
import decisions_otp/store.{type Store, type Tx}
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import support/lab

type Recalling =
  fn(Tx, decisions.Recall) -> Result(Nil, decisions.HandlerFailure)

fn orders(
  name: String,
  recall: Recalling,
) -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [],
      otherwise: item_policy.HandTo("review"),
    )
  decisions.desk(
    decisions.bundle_point(name, of: wire.text())
      |> decisions.hands_to("review")
      |> decisions.valid_for(duration.hours(1)),
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(lab.asking("finance")) },
    over: store.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(items) })
  |> decisions.handing_over(
    hand: fn(tx, hand_over) {
      decisions.take(review("orders"), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(DeskRefused)
    },
    recall:,
  )
}

/// The delegate point, which returns to the bundle point `to`.
fn review(to: String) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("review", wire.text())
      |> decisions.valid_for(duration.hours(1)),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(lab.asking("finance")) },
    over: store.port(),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(orders(to, fn(_, _) { Ok(Nil) }), tx, sent)
    |> result.replace(Nil)
    |> result.map_error(DeskRefused)
  })
}

/// A store two hours after a bundle handed its one item out.
fn handed_out(desk: Desk(Bundle(String), Bundled, Tx)) -> Store {
  let s = lab.start()
  let assert Ok(item) = vocabulary.item(name: "refund")
  let assert Ok(output) = bundle.new([#(item, "refund 80")])
  let trigger = Trigger("message", "order-1")
  let assert Ok(_) =
    store.transaction(s, fn(tx) {
      decisions.recommend_once(
        desk,
        tx,
        key: lab.key_of("order-1"),
        expectation: decisions.expectation(
          trigger:,
          about: lab.ana,
          recommend_by: decisions.Within(duration.hours(1)),
          tries: lab.tries(1),
        ),
        proposal: decisions.proposal(
          context: Manifest(refs: [], renderer: "r-1"),
          recommending: Recommendation(
            output:,
            by: Rules("rules", "1"),
            explanation: RuleFired("refund"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        ),
      )
    })
  store.advance(s, duration.hours(2))
  s
}

/// The runtime over `desk` tries the due wake-up of `id` three times and
/// sets the wake-up alone aside; the record still waits.
fn counted(s: Store, desk: Desk(o, k, Tx), id: String) -> Nil {
  let tree =
    lab.start_runtime(
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(desk, settled: runtime.nothing_follows)],
          work: fn(_) { Ok(runtime.Done) },
        ),
        attempts: 3,
      )
      |> lab.quick,
    )
  let attempts = fn() {
    let assert Ok(asides) = store.backlog(s).aside()
    list.filter_map(asides, fn(aside) {
      case aside.job {
        backlog.WakeJob(wake:) if wake.occurrence == id -> Ok(aside.attempts)
        _ -> Error(Nil)
      }
    })
  }
  let _ = lab.wait_until(fn() { attempts() != [] }, within: 2000)
  lab.stop_runtime(tree)
  assert attempts() == [3]
  let assert Some(head) = store.head(s, lab.key_of(id))
  assert head.status == port_types.Awaiting
}

/// The nested desk refuses as if its own record had moved on. That says
/// nothing about the bundle.
pub fn a_recall_refused_for_good_is_counted_test() {
  let desk =
    orders("orders", fn(_, _) { Error(DeskRefused(decisions.NotAwaiting)) })
  counted(handed_out(desk), desk, "order-1")
}

/// The bundle recalls at a desk of the wrong point, which knows no such
/// delegate. The bundle must not end at its deadline without it.
pub fn a_recall_at_the_wrong_desk_is_counted_test() {
  let desk =
    orders("orders", fn(tx, recall) {
      decisions.recall(orders("elsewhere", fn(_, _) { Ok(Nil) }), tx, recall)
      |> result.map_error(DeskRefused)
    })
  counted(handed_out(desk), desk, "order-1")
}

/// The delegate returns to a desk of the wrong point, which knows no such
/// bundle.
pub fn a_return_refused_for_good_is_counted_test() {
  let s = handed_out(orders("orders", fn(_, _) { Ok(Nil) }))
  counted(s, review("elsewhere"), "order-1/refund/1")
}

/// The delegate's record does not decode. The bundle's does, so the bundle
/// is not set aside for it.
pub fn an_unreadable_delegate_is_counted_and_leaves_its_bundle_test() {
  let desk =
    orders("orders", fn(_, _) {
      Error(DeskRefused(decisions.Unreadable("entry recommended at 1")))
    })
  let s = handed_out(desk)
  counted(s, desk, "order-1")
  let assert Ok(waiting) =
    store.transaction(s, store.port().waiting(_, "orders", lab.ana))
  assert waiting == ["order-1"]
}
