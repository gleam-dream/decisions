//// A bundle that ends while it hands its items over. The code that takes an
//// item is partly the application's: the bundle desk's handler, and the
//// delegate desk's policy reader and consult handler. When it ends the bundle,
//// no delegate may be left waiting for it.

import decisions.{type Bundled, type Desk, type Ordinary, DeskRefused, Gated}
import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/item_policy
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy.{type Policy, AnyoneHolding}
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules, Trigger}
import decisions/wire
import gleam/list
import gleam/result
import support/bundles
import support/policies
import support/proposing
import support/world

const event = "customer.cancelled"

/// Application code that can end the bundle.
type Hooks {
  Hooks(
    before_take: fn(Tx) -> Nil,
    in_policy: fn(Tx) -> Nil,
    in_consult: fn(Tx) -> Nil,
    delegate_policy: Policy,
  )
}

fn quiet() -> Hooks {
  let nothing = fn(_) { Nil }
  Hooks(
    before_take: nothing,
    in_policy: nothing,
    in_consult: nothing,
    delegate_policy: asking("finance"),
  )
}

fn asking(role: String) -> Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding(role))
}

fn orders(hooks: Hooks) -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [],
      otherwise: item_policy.HandTo("review"),
    )
  decisions.desk(
    decisions.bundle_point("orders", of: wire.text())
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
      hooks.before_take(tx)
      decisions.take(review(hooks), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(DeskRefused)
    },
    recall: fn(tx, recall) {
      decisions.recall(review(quiet()), tx, recall)
      |> result.map_error(DeskRefused)
    },
  )
}

fn review(hooks: Hooks) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("review", wire.text()),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(tx) {
      hooks.in_policy(tx)
      Ok(hooks.delegate_policy)
    },
    over: memory.port(),
  )
  |> decisions.consulting(with: fn(tx, _) {
    hooks.in_consult(tx)
    Ok(Nil)
  })
}

fn end_the_bundle(tx: Tx) -> Nil {
  let assert Ok(_) =
    decisions.happened(orders(quiet()), tx, event, about: world.ana)
  Nil
}

/// Recommend a bundle of two items and commit. The bundle is on the record
/// as the application ended it, and no delegate waits.
fn ends_with_no_delegate_waiting(hooks: Hooks) -> Nil {
  let w = world.new()
  let assert Ok(made) =
    world.in_tx(w, proposing.recommend_once(
      orders(hooks),
      _,
      key: "order-1",
      proposal: proposing.proposal(
        trigger: Trigger(kind: "message", id: "order-1"),
        about: world.ana,
        context: Manifest(refs: [], renderer: "r-1"),
        recommending: Recommendation(
          output: bundles.bundle_of([#("a", "x"), #("b", "y")]),
          by: Rules("rules", "1"),
          explanation: RuleFired("refund"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  assert made.status == occurrence.Expired(ending.Superseded(event))
  list.each(["order-1/a/1", "order-1/b/1"], fn(key) {
    let key = proposing.key_of(key)
    case memory.entries(w.db, key) {
      [] -> Nil
      _ -> {
        assert world.read(w, review(quiet()), key).status
          == occurrence.Expired(ending.Recalled)
      }
    }
  })
}

pub fn the_handler_ends_the_bundle_test() {
  ends_with_no_delegate_waiting(Hooks(..quiet(), before_take: end_the_bundle))
}

/// The policy is read before the delegate is on the record, so the recall
/// of that ending finds nothing to take back.
pub fn the_delegates_policy_reader_ends_the_bundle_test() {
  ends_with_no_delegate_waiting(Hooks(..quiet(), in_policy: end_the_bundle))
}

pub fn the_delegates_consult_ends_the_bundle_test() {
  ends_with_no_delegate_waiting(
    Hooks(
      ..quiet(),
      in_consult: end_the_bundle,
      delegate_policy: policies.checked(
        version: 1,
        rules: [policy.When(policy.Always, policy.Consult("risk"))],
        otherwise: AnyoneHolding("finance"),
      ),
    ),
  )
}
