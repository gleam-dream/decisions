//// Use case 22: policies at two levels, and handing one item over. An
//// order's reply, invoice, refund and follow-up are commands of one
//// bundle. An item policy pre-judges each command from its own facts, the
//// bundle policy answers over the whole list, a deny is never passed, and
//// one item may be handed to a delegate point and judged there alone
//// (ADR 0078).

import decisions.{type Desk, type Point, Gated}
import decisions/bundle.{type Bundle}
import decisions/entry
import decisions/fact.{type Key}
import decisions/memory.{type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{type Policy, Always, AnyoneHolding, Deny, When}
import decisions/testing
import decisions/vocabulary.{
  type Item, type Validator, Correct, Manifest, Reason, Recommendation,
  RuleFired, Rules, Trigger, Validator,
}
import decisions/wire
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import json/blueprint/codec
import support/policies
import support/world.{type World}

/// What an order desk can be told to do.
pub type Command {
  Reply(text: String)
  IssueInvoice(amount: Int)
  Refund(amount: Int)
  ScheduleFollowup(days: Int)
}

fn command_codec() -> wire.Codec(Command) {
  wire.codec(
    codec.union({
      use reply <- codec.variant("reply", of: codec.string(), construct: Reply)
      use invoice <- codec.variant(
        "invoice",
        of: codec.int(),
        construct: IssueInvoice,
      )
      use refund <- codec.variant("refund", of: codec.int(), construct: Refund)
      use followup <- codec.variant(
        "followup",
        of: codec.int(),
        construct: ScheduleFollowup,
      )
      codec.match(fn(command) {
        case command {
          Reply(text) -> reply(text)
          IssueInvoice(amount) -> invoice(amount)
          Refund(amount) -> refund(amount)
          ScheduleFollowup(days) -> followup(days)
        }
      })
    }),
  )
}

/// Whether the list holds both an invoice and a refund.
fn invoice_and_refund() -> Key(Bool) {
  fact.flag("invoice_and_refund")
}

fn total() -> Key(Float) {
  fact.number("total")
}

fn point() -> Point(Bundle(Command)) {
  decisions.bundle_point("order.reply", of: command_codec())
  |> decisions.fact(invoice_and_refund(), fn(order: Bundle(Command)) {
    let commands = list.map(bundle.items(order), fn(item) { item.1 })
    list.any(commands, fn(c) {
      case c {
        IssueInvoice(_) -> True
        _ -> False
      }
    })
    && list.any(commands, fn(c) {
      case c {
        Refund(_) -> True
        _ -> False
      }
    })
  })
  |> decisions.fact(total(), fn(order: Bundle(Command)) {
    bundle.items(order)
    |> list.fold(0, fn(sum, item) {
      case item.1 {
        IssueInvoice(amount) -> sum + amount
        _ -> sum
      }
    })
    |> int.to_float
  })
}

const ana = Validator(subject: "ana", holds: ["ops"])

const denial = Reason(category: "invoice_with_refund", note: None)

/// Never an invoice and a refund together; otherwise ask the operators.
fn deny_policy() -> Policy {
  policies.checked(
    version: 1,
    rules: [When(policy.is(invoice_and_refund(), True), Deny(denial))],
    otherwise: AnyoneHolding("ops"),
  )
}

fn desk_under(policy: Policy) -> Desk(Bundle(Command), Tx) {
  decisions.desk(
    point(),
    drives: fn(_) {
      Gated(name: "sender", guard: fn(_, _) { Ok([]) }, execute: fn(tx, out) {
        Ok(world.push(
          tx,
          "sent",
          string.join(
            list.map(bundle.items(decisions.output(out)), fn(item) {
              vocabulary.item_name(item.0)
            }),
            ",",
          ),
        ))
      })
    },
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

fn named(name: String) -> Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn order(items: List(#(String, Command))) -> Bundle(Command) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

fn proposal(
  key: String,
  output: Bundle(Command),
) -> decisions.Proposal(Bundle(Command)) {
  decisions.proposal(
    trigger: Trigger(kind: "message", id: key),
    about: world.ana,
    context: Manifest(
      refs: [vocabulary.Ref("message", key, "1")],
      renderer: "order-1",
    ),
    recommending: Recommendation(
      output:,
      by: Rules("order-model", "1"),
      explanation: RuleFired("order"),
      signals: [],
      reads: [],
    ),
  )
}

fn recommend(
  w: World,
  d: Desk(Bundle(Command), Tx),
  key: String,
  output: Bundle(Command),
) -> Occurrence(Bundle(Command)) {
  let assert Ok(known) =
    world.in_tx(w, decisions.recommend_once(
      d,
      _,
      key:,
      proposal: proposal(key, output),
    ))
  known
}

fn card(
  w: World,
  d: Desk(Bundle(Command), Tx),
  key: String,
  by: Validator,
) -> decisions.Card(Bundle(Command)) {
  let assert Ok(card) =
    world.in_tx(
      w,
      decisions.open(d, _, occurrence: key, by:, latest: fn(ref) {
        ref.revision
      }),
    )
  card
}

fn kinds(known: Occurrence(o)) -> List(String) {
  list.map(known.entries, fn(e) { entry.kind(e.event) })
}

// -- Deny -------------------------------------------------------------------------

pub fn a_deny_at_admission_rejects_by_the_policy_test() {
  let w = world.new()
  let d = desk_under(deny_policy())
  let known =
    recommend(
      w,
      d,
      "order-81",
      order([#("invoice", IssueInvoice(1200)), #("refund", Refund(80))]),
    )
  assert known.status
    == occurrence.Rejected(reason: denial, by: occurrence.ByPolicy(1))
  assert kinds(known) == ["recommended", "policy_applied"]
  assert occurrence.decided_by(known) == Some(occurrence.ThePolicy(1))
  assert occurrence.account(known)
    == occurrence.Denied(version: 1, reason: denial)
  // No card: nobody can pass a deny.
  let assert Error(_) =
    world.in_tx(
      w,
      decisions.open(d, _, occurrence: "order-81", by: ana, latest: fn(ref) {
        ref.revision
      }),
    )
  assert world.all(w.db, "sent") == []
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn a_verdict_the_policy_denies_is_refused_and_kept_test() {
  let w = world.new()
  let d = desk_under(deny_policy())
  let shown =
    order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(1200))])
  let _ = recommend(w, d, "order-82", shown)
  let c = card(w, d, "order-82", ana)
  let with_refund =
    order([
      #("reply", Reply("thanks")),
      #("invoice", IssueInvoice(1200)),
      #("refund", Refund(80)),
    ])
  let assert Error(decisions.PolicyDenies(reason:, rollback:)) =
    world.in_tx(
      w,
      decisions.decide_bundle(d, _, c, final: with_refund, reasons: [
        #(named("refund"), Reason("customer overpaid", None)),
      ]),
    )
  assert reason == denial
  // Nothing was written by the refused verdict.
  let before = world.read(w, d, "order-82")
  assert kinds(before) == ["recommended", "policy_applied", "opened"]
  let assert occurrence.Awaiting(_) = before.status
  // The attempt is kept on the record.
  let assert Ok(kept) = world.in_tx(w, decisions.record_refusal(d, _, rollback))
  let assert [refused] =
    list.filter_map(kept.entries, fn(e) {
      case e.event {
        entry.VerdictRefused(by:, verdict:, reason:, ..) ->
          Ok(#(by, verdict, reason))
        _ -> Error(Nil)
      }
    })
  assert refused.0 == "ana"
  assert refused.1 == Correct(with_refund, Reason("revised", None))
  assert string.contains(refused.2, "invoice_with_refund")
  let assert occurrence.Awaiting(_) = kept.status
  assert world.all(w.db, "sent") == []
  // A list the policy allows still passes.
  let assert Ok(released) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, final: shown, reasons: []))
  let assert occurrence.Released(..) = released.status
}

pub fn a_later_step_that_denies_rejects_on_wake_test() {
  let w = world.new()
  let d =
    desk_under(policies.checked(
      version: 2,
      rules: [When(policy.waited(60), Deny(Reason("unanswered", None)))],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ = recommend(w, d, "order-83", order([#("reply", Reply("thanks"))]))
  world.at(w, duration.minutes(61))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(d, _, occurrence: "order-83"))
  let known = world.read(w, d, "order-83")
  assert known.status
    == occurrence.Rejected(
      reason: Reason("unanswered", None),
      by: occurrence.ByPolicy(2),
    )
}

pub fn a_deny_round_trips_and_needs_a_category_test() {
  let made =
    policies.checked(
      version: 3,
      rules: [
        When(Always, Deny(Reason("never", Some("closed account")))),
      ],
      otherwise: AnyoneHolding("ops"),
    )
  let text = policy.to_json(made) |> json.to_string
  let assert Ok(back) = json.parse(text, policy.decoder())
  assert back == made
  assert policy.new(
      version: 1,
      rules: [When(Always, Deny(Reason(" ", None)))],
      otherwise: AnyoneHolding("ops"),
    )
    == Error([policy.DenyWithoutReason])
}
