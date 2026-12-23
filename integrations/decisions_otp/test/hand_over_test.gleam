//// A bundle's hand-over over the process-safe store (ADR 0078): the item
//// policy's pre-judgments, the `handed_over` and `returned` entries and the
//// bundle's release in the delegate's transaction, written and read back
//// through the OTP store.

import decisions.{type Bundled, type Desk, type Ordinary, Gated}
import decisions/bundle.{type Bundle}
import decisions/entry
import decisions/fact
import decisions/item_policy
import decisions/occurrence
import decisions/policy
import decisions/vocabulary.{
  Manifest, Reason, Recommendation, RuleFired, Rules, Subject, Trigger,
  Validator,
}
import decisions/wire
import decisions_otp/store.{type Store, type Tx}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import support/lab

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn order(items: List(#(String, String))) -> Bundle(String) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

fn kind() -> fact.Key(String) {
  fact.text("kind")
}

fn review() -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("invoice-review", wire.text())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(lab.asking("finance")) },
    over: store.port(),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(orders(), tx, sent)
    |> result.map(fn(_) { Nil })
    |> result.map_error(decisions.DeskRefused)
  })
}

fn orders() -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [
        item_policy.When(policy.is(kind(), "reply"), item_policy.PreApprove),
        item_policy.When(
          policy.is(kind(), "invoice"),
          item_policy.HandTo("invoice-review"),
        ),
      ],
      otherwise: item_policy.NeedsOperator,
    )
  decisions.desk(
    decisions.bundle_point("orders", of: wire.text())
      |> decisions.hands_to("invoice-review")
      |> decisions.item_fact(kind(), fn(command) {
        string.split(command, " ") |> list.first |> result.unwrap("")
      }),
    drives: fn(_) {
      Gated(name: "orders", guard: fn(_, _) { Ok([]) }, execute: fn(tx, out) {
        store.add(
          tx,
          "orders",
          string.join(
            list.map(bundle.items(decisions.output(out)), fn(one) { one.1 }),
            ",",
          ),
        )
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(lab.proceeding()) },
    over: store.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(items) })
  |> decisions.handing_over(
    hand: fn(tx, h) {
      decisions.take(review(), tx, h)
      |> result.map(fn(_) { Nil })
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, r) {
      decisions.recall(review(), tx, r)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

fn read(
  s: Store,
  desk: Desk(o, k, Tx),
  id: String,
) -> occurrence.Occurrence(o) {
  let assert Ok(known) =
    store.transaction(s, decisions.read(desk, _, lab.key_of(id)))
  known
}

pub fn a_hand_over_and_its_return_round_trip_through_the_store_test() {
  let s = lab.start()
  let assert Ok(_) =
    store.transaction(s, decisions.recommend_once(
      orders(),
      _,
      key: lab.key_of("order-1"),
      expectation: decisions.expectation(
        trigger: Trigger("message", "m1"),
        about: Subject("person", "ana"),
        recommend_by: decisions.Within(duration.hours(24)),
        tries: lab.tries(20),
      ),
      proposal: decisions.proposal(
        context: Manifest(refs: [], renderer: "order-1"),
        recommending: Recommendation(
          output: order([
            #("reply", "reply thanks"),
            #("invoice", "invoice 1200"),
          ]),
          by: Rules("order-model", "1"),
          explanation: RuleFired("order"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  // The item policy handed the invoice over at admission; the policy
  // proceeds, so the bundle waits only for its return.
  let waiting = read(s, orders(), "order-1")
  assert waiting.status == occurrence.WaitingForReturns
  assert occurrence.outstanding(waiting) == [#("invoice", "invoice-review")]
  let assert Ok(_) =
    store.transaction(s, fn(tx) {
      use card <- result.try(
        decisions.open(
          review(),
          tx,
          occurrence: lab.key_of("order-1/invoice/1"),
          by: Validator("bia", ["finance"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      lab.answer(
        review(),
        tx,
        decisions.with_verdict(
          card,
          vocabulary.Reject(Reason("billed already", None)),
        ),
      )
    })
  // The return only recorded; the bundle's next wake-up asks and releases.
  let assert Ok(_) =
    store.transaction(s, decisions.wake(
      orders(),
      _,
      occurrence: lab.key_of("order-1"),
    ))
  let known = read(s, orders(), "order-1")
  let assert occurrence.Released(final:, ..) = known.status
  assert final == order([#("reply", "reply thanks")])
  assert list.map(known.entries, fn(e) { entry.kind(e.event) })
    == [
      "expected",
      "recommended",
      "policy_applied",
      "returned",
      "policy_applied",
      "released",
    ]
  assert occurrence.item_states(known)
    == [
      #("reply", occurrence.PreJudged(item_policy.PreApprove)),
      #(
        "invoice",
        occurrence.ByDelegate(
          point: "invoice-review",
          by: Some("bia"),
          kept: False,
        ),
      ),
    ]
  assert lab.within(s, store.count(_, "orders")) == 1
}
