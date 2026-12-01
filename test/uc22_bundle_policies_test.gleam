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
import decisions/item_policy
import decisions/memory.{type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{
  type Policy, Always, AnyoneHolding, Deny, Never, Proceed, When,
}
import decisions/testing
import decisions/view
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
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      bundle.whole(decisions.judging(c), final: with_refund, reasons: [
        #(named("refund"), Reason("customer overpaid", None)),
      ]),
    ))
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
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      bundle.whole(decisions.judging(c), final: shown, reasons: []),
    ))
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

// -- Item policies -------------------------------------------------------------------

fn kind() -> Key(String) {
  fact.text("kind")
}

fn amount() -> Key(Float) {
  fact.number("amount")
}

fn kind_of(command: Command) -> String {
  case command {
    Reply(_) -> "reply"
    IssueInvoice(_) -> "invoice"
    Refund(_) -> "refund"
    ScheduleFollowup(_) -> "followup"
  }
}

fn itemised() -> Point(Bundle(Command)) {
  point()
  |> decisions.item_fact(kind(), kind_of)
  |> decisions.item_fact(amount(), fn(command) {
    case command {
      IssueInvoice(amount) | Refund(amount) -> int.to_float(amount)
      _ -> 0.0
    }
  })
}

const refund_rule = Reason(category: "refunds need a ticket", note: None)

/// Replies and follow-ups are pre-approved, refunds pre-denied, and
/// everything else is left to the operators.
fn item_rules() -> item_policy.ItemPolicy {
  let assert Ok(made) =
    item_policy.new(
      version: 7,
      rules: [
        item_policy.When(policy.is(kind(), "reply"), item_policy.PreApprove),
        item_policy.When(policy.is(kind(), "followup"), item_policy.PreApprove),
        item_policy.When(
          policy.is(kind(), "refund"),
          item_policy.PreDeny(refund_rule),
        ),
      ],
      otherwise: item_policy.NeedsOperator,
    )
  made
}

/// Proceed when nothing needs a person and the total is under 2000;
/// otherwise ask the operators.
fn bundle_rules() -> Policy {
  policies.checked(
    version: 1,
    rules: [
      When(
        policy.All([
          policy.below(fact.pending(), 1.0),
          policy.below(total(), 2000.0),
        ]),
        Proceed(Never, None),
      ),
    ],
    otherwise: AnyoneHolding("ops"),
  )
}

fn itemised_desk(bundle_policy: Policy) -> Desk(Bundle(Command), Tx) {
  decisions.desk(
    itemised(),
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
    under: fn(_) { Ok(bundle_policy) },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(item_rules()) })
}

fn pre_judgments(
  known: Occurrence(o),
) -> #(List(#(String, item_policy.Answer)), option.Option(Int)) {
  let assert Ok(found) =
    list.find_map(known.entries, fn(e) {
      case e.event {
        entry.PolicyApplied(items:, item_version: Some(version), ..) ->
          Ok(#(items, Some(version)))
        _ -> Error(Nil)
      }
    })
  found
}

pub fn a_routine_bundle_runs_with_no_person_test() {
  let w = world.new()
  let d = itemised_desk(bundle_rules())
  let known =
    recommend(
      w,
      d,
      "order-90",
      order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))]),
    )
  let assert occurrence.Released(by: occurrence.ByPolicy(1), ..) = known.status
  assert pre_judgments(known)
    == #(
      [
        #("reply", item_policy.PreApprove),
        #("followup", item_policy.PreApprove),
      ],
      Some(7),
    )
  assert world.all(w.db, "sent") == ["reply,followup"]
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn approving_the_last_item_that_needs_a_person_releases_test() {
  let w = world.new()
  let d = itemised_desk(bundle_rules())
  let known =
    recommend(
      w,
      d,
      "order-91",
      order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(400))]),
    )
  let assert occurrence.Awaiting(_) = known.status
  assert occurrence.judgment_counts(known)
    == occurrence.JudgmentCounts(
      pending: 1,
      pre_approved: 1,
      approved_by_person: 0,
      pre_denied: 0,
      denied_by_person: 0,
      handed_over: 0,
      overridden: 0,
    )
  let c = card(w, d, "order-91", ana)
  // The card marks each item.
  assert view.marks(decisions.shown(c))
    == [
      view.ItemMark("reply", "pre_approved", None, None, None),
      view.ItemMark("invoice", "needs_you", None, None, None),
    ]
  // The preview names the item still to judge, and then says it releases.
  assert world.in_tx(w, decisions.preview(d, _, c, decisions.judging(c)))
    == Error(decisions.ItemUnjudged("invoice"))
  let kept = decisions.judging(c) |> bundle.keep(named("invoice"), reason: None)
  let assert Ok(decisions.WouldRelease(_)) =
    world.in_tx(w, decisions.preview(d, _, c, kept))
  // The preview wrote nothing.
  assert kinds(world.read(w, d, "order-91"))
    == ["recommended", "policy_applied", "opened"]
  // Approving without judging the invoice is refused.
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, decisions.judging(c)))
    == Error(decisions.ItemUnjudged("invoice"))
  let assert Ok(released) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, kept))
  let assert occurrence.Released(..) = released.status
  assert kinds(released)
    == [
      "recommended", "policy_applied", "opened", "decided", "policy_applied",
      "released",
    ]
  let assert [judged] =
    list.filter_map(released.entries, fn(e) {
      case e.event {
        entry.Decided(judged:, ..) -> Ok(judged)
        _ -> Error(Nil)
      }
    })
  assert judged == [entry.JudgedItem("invoice", True)]
  assert occurrence.judgment_counts(released).approved_by_person == 1
  assert world.all(w.db, "sent") == ["reply,invoice"]
}

pub fn a_pre_denied_item_is_left_out_unless_kept_with_a_reason_test() {
  let w = world.new()
  // The operators judge every bundle, so the refund can be kept.
  let always_ask =
    policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("ops"))
  let d = itemised_desk(always_ask)
  let _ =
    recommend(
      w,
      d,
      "order-92",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let c = card(w, d, "order-92", ana)
  // The card's list leaves the refund out: approving it as shown would
  // release the reply alone, the operator's approval meeting the re-ask.
  assert world.in_tx(w, decisions.preview(d, _, c, decisions.judging(c)))
    == Ok(decisions.WouldRelease(order([#("reply", Reply("thanks"))])))
  let no_reason =
    decisions.judging(c) |> bundle.keep(named("refund"), reason: None)
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, no_reason))
    == Error(decisions.ReasonMissing("refund"))
  let with_reason =
    decisions.judging(c)
    |> bundle.keep(
      named("refund"),
      reason: Some(Reason("ticket 5512 in the old tracker", None)),
    )
  let assert Ok(kept) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, with_reason))
  // The policy asked again on the corrected list asks the operators, and
  // the corrector's own approval meets it: the refund is back, in place.
  let assert occurrence.Released(final:, ..) = kept.status
  assert final == order([#("reply", Reply("thanks")), #("refund", Refund(80))])
  assert occurrence.judgment_counts(kept).overridden == 1
}

pub fn a_routine_list_without_its_denied_items_is_released_test() {
  let w = world.new()
  let d = itemised_desk(bundle_rules())
  let known =
    recommend(
      w,
      d,
      "order-93",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let assert occurrence.Released(final:, ..) = known.status
  assert final == order([#("reply", Reply("thanks"))])
  assert world.all(w.db, "sent") == ["reply"]
}

pub fn a_list_every_item_of_which_is_denied_is_rejected_test() {
  let w = world.new()
  let d = itemised_desk(bundle_rules())
  let known = recommend(w, d, "order-94", order([#("refund", Refund(80))]))
  assert known.status
    == occurrence.Rejected(
      reason: Reason("every_item_denied", None),
      by: occurrence.ByPolicy(1),
    )
}

pub fn no_unjudged_item_proceeds_test() {
  let w = world.new()
  let always_proceed =
    policies.checked(
      version: 1,
      rules: [When(Always, Proceed(Never, None))],
      otherwise: AnyoneHolding("ops"),
    )
  let d = itemised_desk(always_proceed)
  let known =
    recommend(w, d, "order-95", order([#("invoice", IssueInvoice(400))]))
  assert known.status == occurrence.Awaiting(AnyoneHolding("ops"))
}

pub fn a_bundle_point_keeps_the_judgment_count_names_test() {
  let clashing = point() |> decisions.fact(fact.pending(), fn(_) { 0.0 })
  assert decisions.publishable(clashing, bundle_rules())
    == Error([policy.ReservedFact("pending")])
  assert decisions.publishable(point(), bundle_rules()) == Ok(Nil)
  assert decisions.item_publishable(point(), item_rules())
    == Error([policy.UndeclaredFact("kind")])
  assert decisions.item_publishable(itemised(), item_rules()) == Ok(Nil)
}
