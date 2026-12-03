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
import decisions/learning
import decisions/memory.{type Tx}
import decisions/model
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
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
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

// -- Hand-over ------------------------------------------------------------------------

const bo = Validator(subject: "bo", holds: ["finance"])

/// Replies are pre-approved, invoices of 1000 or more go to
/// `invoice-review`, and everything else is the operators'.
fn handing_rules(hand_large: Bool) -> item_policy.ItemPolicy {
  let assert Ok(made) =
    item_policy.new(
      version: 8,
      rules: case hand_large {
        True -> [
          item_policy.When(policy.is(kind(), "reply"), item_policy.PreApprove),
          item_policy.When(
            policy.All([
              policy.is(kind(), "invoice"),
              policy.at_least(amount(), 1000.0),
            ]),
            item_policy.HandTo("invoice-review"),
          ),
        ]
        False -> [
          item_policy.When(policy.is(kind(), "reply"), item_policy.PreApprove),
        ]
      },
      otherwise: item_policy.NeedsOperator,
    )
  made
}

fn review_point() -> Point(Command) {
  decisions.point("invoice-review", command_codec())
  |> decisions.allowing(vocabulary.ApproveRejectOrCorrect)
  |> decisions.valid_for(duration.hours(24))
}

/// The delegate point: finance judges one command, and the result returns
/// to its bundle in the same transaction.
fn review_desk(hand_large: Bool) -> Desk(Command, Tx) {
  review_desk_with(hand_large, False)
}

/// A strict order desk also denies any list whose total is under 500.
fn review_desk_with(hand_large: Bool, strict: Bool) -> Desk(Command, Tx) {
  decisions.desk(
    review_point(),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [],
        otherwise: AnyoneHolding("finance"),
      ))
    },
    over: memory.port(),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(order_desk_with(hand_large, strict), tx, sent)
    |> result.map(fn(_) { Nil })
    |> result.map_error(decisions.DeskRefused)
  })
}

/// The bundle point, handing items to `invoice-review`.
fn order_desk(hand_large: Bool) -> Desk(Bundle(Command), Tx) {
  order_desk_with(hand_large, False)
}

fn order_desk_with(
  hand_large: Bool,
  strict: Bool,
) -> Desk(Bundle(Command), Tx) {
  decisions.desk(
    itemised() |> decisions.valid_for(duration.hours(72)),
    drives: fn(_) {
      Gated(name: "sender", guard: fn(_, _) { Ok([]) }, execute: fn(tx, out) {
        Ok(world.push(
          tx,
          "sent",
          string.join(
            list.map(bundle.items(decisions.output(out)), fn(item) {
              vocabulary.item_name(item.0) <> "=" <> show(item.1)
            }),
            ",",
          ),
        ))
      })
    },
    under: fn(_) {
      Ok(case strict {
        True ->
          policies.checked(
            version: 2,
            rules: [
              When(
                policy.below(total(), 500.0),
                Deny(Reason("too small", None)),
              ),
              ..policy.rules(bundle_rules())
            ],
            otherwise: AnyoneHolding("ops"),
          )
        False -> bundle_rules()
      })
    },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(handing_rules(hand_large)) })
  |> decisions.handing_over(
    hand: fn(tx, h) {
      decisions.recommend_once(
        review_desk_with(hand_large, strict),
        tx,
        key: h.key,
        proposal: decisions.delegated(h),
      )
      |> result.map(fn(_) { Nil })
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, r) {
      decisions.recall(review_desk_with(hand_large, strict), tx, r)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

fn show(command: Command) -> String {
  case command {
    Reply(text) -> text
    IssueInvoice(amount) -> "invoice " <> int.to_string(amount)
    Refund(amount) -> "refund " <> int.to_string(amount)
    ScheduleFollowup(days) -> "followup " <> int.to_string(days)
  }
}

fn order_77() -> Bundle(Command) {
  order([
    #("reply", Reply("thanks")),
    #("invoice", IssueInvoice(1200)),
    #("followup", ScheduleFollowup(7)),
  ])
}

fn open_review(w: World, hand_large: Bool, key: String) {
  let assert Ok(c) =
    world.in_tx(
      w,
      decisions.open(
        review_desk(hand_large),
        _,
        occurrence: key,
        by: bo,
        latest: fn(ref) { ref.revision },
      ),
    )
  c
}

pub fn a_handed_over_item_is_judged_alone_and_returns_test() {
  let w = world.new()
  let d = order_desk(False)
  let _ = recommend(w, d, "order-77", order_77())
  let c = card(w, d, "order-77", ana)
  let judgment =
    decisions.judging(c)
    |> bundle.keep(named("followup"), reason: None)
    |> bundle.hand_over(named("invoice"), to: "invoice-review")
  let assert Ok(decisions.WouldWaitForReturns) =
    world.in_tx(w, decisions.preview(d, _, c, judgment))
  let assert Ok(handed) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  assert handed.status == occurrence.Recommended(consulting: None)
  assert occurrence.outstanding(handed) == [#("invoice", "invoice-review")]
  // Nobody judges the bundle while the invoice is out.
  assert world.in_tx(
      w,
      decisions.open(d, _, occurrence: "order-77", by: ana, latest: fn(ref) {
        ref.revision
      }),
    )
    == Error(decisions.NotAwaiting)
  // Finance sees the invoice, the bundle's context and a reference to the
  // bundle's record, with the other commands as recommended.
  let review = open_review(w, False, "order-77/invoice/1")
  let shown = decisions.shown(review)
  assert shown.recommendation.output == IssueInvoice(1200)
  assert list.contains(
    shown.context.refs,
    vocabulary.Ref("message", "order-77", "1"),
  )
  assert list.any(shown.context.refs, fn(ref) {
    ref.kind == "occurrence" && ref.id == "order-77"
  })
  let assert Ok(_) =
    world.in_tx(w, decisions.decide(
      review_desk(False),
      _,
      review,
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    ))
  // The return accepts the list; it is released at the bundle's next
  // wake-up, outside finance's transaction.
  assert world.all(w.db, "sent") == []
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(d, _, occurrence: "order-77"))
  let released = world.read(w, d, "order-77")
  assert kinds(released)
    == [
      "recommended", "policy_applied", "opened", "handed_over", "returned",
      "policy_applied", "held", "released",
    ]
  assert world.all(w.db, "sent")
    == ["reply=thanks,invoice=invoice 1150,followup=followup 7"]
  let assert [returned] =
    list.filter_map(released.entries, fn(e) {
      case e.event {
        entry.Returned(from:, item:, by:, result:, ..) ->
          Ok(#(from, item, by, result))
        _ -> Error(Nil)
      }
    })
  assert returned
    == #(
      "invoice-review",
      "invoice",
      Some("bo"),
      entry.DelegateCorrected(Reason("contract discount", None)),
    )
  // The same return sent again is refused.
  let assert Some(again) =
    decisions.return_of(world.read(w, review_desk(False), "order-77/invoice/1"))
  assert world.in_tx(w, decisions.returned(d, _, again))
    == Error(decisions.NotHandedOver("invoice"))
  world.invariants_hold(w, [
    testing.audit_record(d),
    testing.audit_record(review_desk(False)),
  ])
}

pub fn the_operator_judges_the_rest_while_an_item_is_out_test() {
  let w = world.new()
  let d = order_desk(True)
  // The item policy hands the invoice over at admission; the follow-up
  // still needs the operators.
  let known = recommend(w, d, "order-78", order_77())
  let assert occurrence.Awaiting(_) = known.status
  assert occurrence.outstanding(known) == [#("invoice", "invoice-review")]
  let c = card(w, d, "order-78", ana)
  assert view.marks(decisions.shown(c))
    == [
      view.ItemMark("reply", "pre_approved", None, None, None),
      view.ItemMark(
        "invoice",
        "handed_over",
        None,
        None,
        Some("invoice-review"),
      ),
      view.ItemMark("followup", "needs_you", None, None, None),
    ]
  // The invoice is finance's.
  assert world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.keep(named("invoice"), reason: None),
    ))
    == Error(decisions.ItemHandedOver("invoice"))
  let assert Ok(judged) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
  assert judged.status == occurrence.Recommended(consulting: None)
  assert world.all(w.db, "sent") == []
  // Finance approves; the policy, asked again, releases the list.
  let review = open_review(w, True, "order-78/invoice/1")
  let assert Ok(_) =
    world.in_tx(w, decisions.decide(
      review_desk(True),
      _,
      review,
      vocabulary.Approve,
    ))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(d, _, occurrence: "order-78"))
  let assert occurrence.Released(..) = world.read(w, d, "order-78").status
  assert world.all(w.db, "sent")
    == ["reply=thanks,invoice=invoice 1200,followup=followup 7"]
}

pub fn a_hand_over_nobody_judged_comes_back_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-79", order_77())
  world.at(w, duration.hours(25))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: "order-79/invoice/1",
    ))
  let back = world.read(w, d, "order-79")
  assert occurrence.outstanding(back) == []
  let assert occurrence.Awaiting(_) = back.status
  let c = card(w, d, "order-79", ana)
  assert list.contains(
    view.marks(decisions.shown(c)),
    view.ItemMark(
      "invoice",
      "needs_you",
      None,
      Some("expired"),
      Some("invoice-review"),
    ),
  )
  // The returned invoice needs the operator's judgment like any other.
  assert world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
    == Error(decisions.ItemUnjudged("invoice"))
}

pub fn a_bundle_that_settles_first_recalls_its_delegate_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-80", order_77())
  let c = card(w, d, "order-80", ana)
  // The operator rejects the list while the invoice is out.
  let assert Ok(rejected) =
    world.in_tx(w, decisions.decide(
      d,
      _,
      c,
      vocabulary.Reject(Reason("wrong customer", None)),
    ))
  let assert occurrence.Rejected(..) = rejected.status
  let recalled = world.read(w, review_desk(True), "order-80/invoice/1")
  assert recalled.status == occurrence.Expired(vocabulary.Recalled)
  // A recalled delegate returns nothing.
  assert decisions.return_of(recalled) == None
}

// -- Measurement ---------------------------------------------------------------------

pub fn the_measurement_tells_model_policy_automation_and_escalation_apart_test() {
  let w = world.new()
  // Automated: every item pre-approved, released with no person.
  let routine =
    recommend(
      w,
      itemised_desk(bundle_rules()),
      "order-100",
      order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))]),
    )
  // A policy error: the operator keeps a refund the item policy denied.
  let always_ask =
    policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("ops"))
  let asks = itemised_desk(always_ask)
  let _ =
    recommend(
      w,
      asks,
      "order-101",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let c = card(w, asks, "order-101", ana)
  let assert Ok(kept) =
    world.in_tx(w, decisions.decide_bundle(
      asks,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("refund"), reason: Some(Reason("ticket", None))),
    ))
  // An escalation: finance corrects the handed-over invoice.
  let d = order_desk(False)
  let _ = recommend(w, d, "order-102", order_77())
  let c = card(w, d, "order-102", ana)
  let assert Ok(_) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let review = open_review(w, False, "order-102/invoice/1")
  let assert Ok(_) =
    world.in_tx(w, decisions.decide(
      review_desk(False),
      _,
      review,
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    ))
  let escalated = world.read(w, d, "order-102")
  // A denial at admission.
  let denied =
    recommend(
      w,
      desk_under(deny_policy()),
      "order-103",
      order([#("invoice", IssueInvoice(10)), #("refund", Refund(80))]),
    )
  let all = [routine, kept, escalated, denied]
  let assert [#(_, tally)] = learning.bundle_tally(all)
  // Automation: the routine bundle's two items, and the reply of
  // order-101 and order-102, no person judged.
  assert tally.unverified == 4
  assert tally.denied == 1
  assert tally.rejected == 0
  // The model: of the items a person judged, the refund (kept), the
  // follow-up (kept) and the invoice (corrected by finance).
  assert tally.items_proposed == 3
  assert tally.kept == 2
  assert tally.corrected == 1
  // The policies: the refund's pre-denial was too strict.
  assert learning.policy_tally(all)
    == [
      #(
        7,
        learning.PolicyTally(
          pre_approved: 3,
          pre_denied: 1,
          upheld: 0,
          too_permissive: 0,
          too_strict: 1,
          unchecked: 3,
        ),
      ),
      #(
        8,
        learning.PolicyTally(
          pre_approved: 1,
          pre_denied: 0,
          upheld: 0,
          too_permissive: 0,
          too_strict: 0,
          unchecked: 1,
        ),
      ),
    ]
  assert learning.deny_tally(all) == [#(1, learning.DenyTally(1, 0, 0))]
  // The escalations: one item to invoice-review, corrected there.
  assert learning.escalations(all)
    == [#("invoice-review", learning.Escalations(1, 0, 1, 0, 0, 0, 0))]
}

// -- Review round 1: regressions ------------------------------------------------------

fn review_by_bo(w: World, desk: Desk(Command, Tx), key: String, verdict) {
  let assert Ok(c) =
    world.in_tx(
      w,
      decisions.open(desk, _, occurrence: key, by: bo, latest: fn(ref) {
        ref.revision
      }),
    )
  world.in_tx(w, decisions.decide(desk, _, c, verdict))
}

pub fn a_card_shown_before_a_return_is_stale_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-110", order_77())
  // The operator opens the card while the invoice is out.
  let c = card(w, d, "order-110", ana)
  // Finance rejects the invoice; the follow-up still needs the operator.
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk(True),
      "order-110/invoice/1",
      vocabulary.Reject(Reason("billed already", None)),
    )
  let back = world.read(w, d, "order-110")
  let assert occurrence.Awaiting(_) = back.status
  // The old card would put the rejected invoice back: refused.
  assert world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
    == Error(decisions.OutputChanged)
  // A fresh card judges the list as it stands, and releases it.
  let fresh = card(w, d, "order-110", ana)
  let assert Ok(released) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      fresh,
      decisions.judging(fresh) |> bundle.keep(named("followup"), reason: None),
    ))
  let assert occurrence.Released(final:, ..) = released.status
  assert final
    == order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))])
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn a_plain_verdict_keeps_the_item_rules_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-111", order_77())
  let c = card(w, d, "order-111", ana)
  // `decide` cannot wave the follow-up through.
  assert world.in_tx(w, decisions.decide(d, _, c, vocabulary.Approve))
    == Error(decisions.ItemUnjudged("followup"))
  let d2 = itemised_desk(bundle_rules())
  let _ =
    recommend(
      w,
      d2,
      "order-112",
      order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(400))]),
    )
  let c2 = card(w, d2, "order-112", ana)
  assert world.in_tx(w, decisions.decide(d2, _, c2, vocabulary.Approve))
    == Error(decisions.ItemUnjudged("invoice"))
}

pub fn an_item_handed_over_again_gets_a_new_delegate_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-113", order_77())
  world.at(w, duration.hours(25))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: "order-113/invoice/1",
    ))
  let c = card(w, d, "order-113", ana)
  let assert Ok(handed) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  assert occurrence.outstanding(handed) == [#("invoice", "invoice-review")]
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk(True),
      "order-113/invoice/2",
      vocabulary.Approve,
    )
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(d, _, occurrence: "order-113"))
  let assert occurrence.Released(..) = world.read(w, d, "order-113").status
}

pub fn a_return_after_the_bundle_lapsed_expires_it_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-114", order_77())
  // Past both deadlines, only the delegate's wake-up runs.
  world.at(w, duration.hours(73))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: "order-114/invoice/1",
    ))
  assert world.read(w, d, "order-114").status
    == occurrence.Expired(vocabulary.DeadlinePassed)
  assert world.all(w.db, "sent") == []
}

pub fn a_hand_over_sent_again_differently_is_not_swallowed_test() {
  let w = world.new()
  let d = order_desk(False)
  let _ = recommend(w, d, "order-115", order_77())
  let c = card(w, d, "order-115", ana)
  let first =
    decisions.judging(c)
    |> bundle.keep(named("followup"), reason: None)
    |> bundle.hand_over(named("invoice"), to: "invoice-review")
  let assert Ok(_) = world.in_tx(w, decisions.decide_bundle(d, _, c, first))
  // The same act again stands.
  let assert Ok(_) = world.in_tx(w, decisions.decide_bundle(d, _, c, first))
  // Another act on the same card is not the same act.
  let other =
    decisions.judging(c)
    |> bundle.change(
      named("followup"),
      to: ScheduleFollowup(3),
      reason: Reason("sooner", None),
    )
    |> bundle.hand_over(named("invoice"), to: "invoice-review")
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, other))
    == Error(decisions.NotAwaiting)
}

pub fn a_judgment_cannot_hand_over_and_judge_one_item_test() {
  let w = world.new()
  let d = order_desk(False)
  let _ = recommend(w, d, "order-116", order_77())
  let c = card(w, d, "order-116", ana)
  assert world.in_tx(w, decisions.preview(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.hand_over(named("invoice"), to: "invoice-review")
        |> bundle.remove(named("invoice"), reason: Reason("gone", None)),
    ))
    == Error(decisions.BadJudgment(bundle.HandedAndJudged("invoice")))
}

pub fn a_whole_list_judgment_leaves_out_items_alone_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-117", order_77())
  let c = card(w, d, "order-117", ana)
  let assert Ok(judged) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      bundle.whole(decisions.judging(c), final: order_77(), reasons: []),
    ))
  assert judged.status == occurrence.Recommended(consulting: None)
  // Changing the invoice in the whole list is the delegate's to do.
  let w2 = world.new()
  let _ = recommend(w2, d, "order-118", order_77())
  let c2 = card(w2, d, "order-118", ana)
  assert world.in_tx(w2, decisions.decide_bundle(
      d,
      _,
      c2,
      bundle.whole(
        decisions.judging(c2),
        final: order([
          #("reply", Reply("thanks")),
          #("invoice", IssueInvoice(1)),
          #("followup", ScheduleFollowup(7)),
        ]),
        reasons: [#(named("invoice"), Reason("cheaper", None))],
      ),
    ))
    == Error(decisions.ItemHandedOver("invoice"))
}

pub fn a_deny_after_a_return_is_recorded_and_sends_the_bundle_back_test() {
  let w = world.new()
  let d = order_desk_with(False, True)
  let _ = recommend(w, d, "order-119", order_77())
  let c = card(w, d, "order-119", ana)
  let assert Ok(_) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  // Finance cuts the invoice to 100: the list's total falls under 500.
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk_with(False, True),
      "order-119/invoice/1",
      Correct(IssueInvoice(100), Reason("goodwill", None)),
    )
  let back = world.read(w, d, "order-119")
  assert back.status == occurrence.Awaiting(AnyoneHolding("ops"))
  let assert Ok(last) = list.last(back.entries)
  let assert entry.PolicyApplied(
    outcome: Deny(Reason("too small", None)),
    deny_asks: Some(AnyoneHolding("ops")),
    ..,
  ) = last.event
  assert learning.deny_tally([back]) == [#(2, learning.DenyTally(0, 0, 1))]
  // The delegate's reason is on the bundle, by who gave it.
  assert list.contains(
    occurrence.item_reasons(back),
    occurrence.ItemReason("bo", named("invoice"), Reason("goodwill", None)),
  )
}

pub fn an_item_only_a_policy_approved_is_automated_test() {
  let counts =
    occurrence.counts_of([
      #("a", occurrence.ByDelegate(point: "p", by: None, kept: True)),
      #("b", occurrence.ByDelegate(point: "p", by: Some("bo"), kept: True)),
    ])
  assert counts.pre_approved == 1
  assert counts.approved_by_person == 1
}

// -- Review round 2: regressions ------------------------------------------------------

pub fn an_approval_before_a_return_does_not_count_after_it_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-120", order_77())
  let c = card(w, d, "order-120", ana)
  let judgment =
    decisions.judging(c) |> bundle.keep(named("followup"), reason: None)
  let assert Ok(_) = world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  // Finance raises the invoice to 2500: the total asks the operators again.
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk(True),
      "order-120/invoice/1",
      Correct(IssueInvoice(2500), Reason("late fee", None)),
    )
  let back = world.read(w, d, "order-120")
  assert back.status == occurrence.Awaiting(AnyoneHolding("ops"))
  assert world.all(w.db, "sent") == []
  // The operator's act before the return, sent again, is refused: the list
  // changed since.
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
    == Error(decisions.OutputChanged)
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn a_plain_correction_cannot_override_a_pre_judgment_test() {
  let w = world.new()
  let always_ask =
    policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("ops"))
  let d = itemised_desk(always_ask)
  let _ =
    recommend(
      w,
      d,
      "order-121",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let c = card(w, d, "order-121", ana)
  assert world.in_tx(w, decisions.decide(
      d,
      _,
      c,
      Correct(
        order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
        Reason("revised", None),
      ),
    ))
    == Error(decisions.ReasonMissing("refund"))
}

pub fn a_retry_after_the_release_stands_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-122", order_77())
  let c = card(w, d, "order-122", ana)
  let judgment =
    decisions.judging(c) |> bundle.keep(named("followup"), reason: None)
  let assert Ok(_) = world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk(True),
      "order-122/invoice/1",
      vocabulary.Approve,
    )
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(d, _, occurrence: "order-122"))
  let assert Ok(again) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  let assert occurrence.Released(..) = again.status
}

pub fn an_earlier_delegates_return_is_refused_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-123", order_77())
  world.at(w, duration.hours(25))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: "order-123/invoice/1",
    ))
  let c = card(w, d, "order-123", ana)
  let assert Ok(_) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  // The first delegate's return does not stand for the second hand-over.
  let assert Some(old) =
    decisions.return_of(world.read(w, review_desk(True), "order-123/invoice/1"))
  assert world.in_tx(w, decisions.returned(d, _, old))
    == Error(decisions.NotHandedOver("invoice"))
}

pub fn a_deny_after_a_return_ends_the_timeline_test() {
  let w = world.new()
  let d = order_desk_with(False, True)
  let _ = recommend(w, d, "order-124", order_77())
  let c = card(w, d, "order-124", ana)
  let assert Ok(_) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk_with(False, True),
      "order-124/invoice/1",
      Correct(IssueInvoice(100), Reason("goodwill", None)),
    )
  let back = world.read(w, d, "order-124")
  assert back.later == []
}

pub fn a_return_to_a_lapsed_bundle_is_kept_on_the_record_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-125", order_77())
  world.at(w, duration.hours(73))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: "order-125/invoice/1",
    ))
  let lapsed = world.read(w, d, "order-125")
  assert kinds(lapsed)
    == ["recommended", "policy_applied", "returned", "expired"]
  assert learning.escalations([lapsed])
    == [#("invoice-review", learning.Escalations(1, 0, 0, 0, 1, 0, 0))]
}

// -- Learning from items (ADR 0080) -----------------------------------------------------

fn archive() -> learning.Archive {
  learning.Archive(
    render: fn(_) { Ok("prompt") },
    reads: fn(_) { [] },
    content: fn(_) { Ok("content") },
  )
}

fn exported(
  w: World,
  known: Occurrence(Bundle(Command)),
) -> learning.Example(Bundle(Command)) {
  let assert Ok(example) =
    learning.example(known, as_of: memory.now(w.db), from: archive())
  example
}

/// A candidate that answers each order with the list `lists` names for
/// it, by the message the context refers to.
fn answering(
  lists: List(#(String, Bundle(Command))),
) -> model.Model(Bundle(Command)) {
  model.new(fn(context, _) {
    let assert [ref, ..] = context.refs
    case list.key_find(lists, ref.id) {
      Ok(output) ->
        Ok(
          Recommendation(
            output:,
            by: Rules("candidate", "2"),
            explanation: RuleFired("candidate"),
            signals: [],
            reads: [],
          ),
        )
      Error(Nil) -> Error(model.Declined("no list for " <> ref.id))
    }
  })
}

/// An operator takes the follow-up out of a list judged whole, with no
/// item policy: their verdict judges every item.
fn corrected_order(w: World) -> Occurrence(Bundle(Command)) {
  let asks =
    desk_under(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ =
    recommend(
      w,
      asks,
      "order-130",
      order([
        #("reply", Reply("thanks")),
        #("invoice", IssueInvoice(10)),
        #("followup", ScheduleFollowup(7)),
      ]),
    )
  let c = card(w, asks, "order-130", ana)
  let assert Ok(judged) =
    world.in_tx(w, decisions.decide_bundle(
      asks,
      _,
      c,
      decisions.judging(c)
        |> bundle.remove(
          named("followup"),
          reason: Reason("already booked", None),
        ),
    ))
  judged
}

pub fn a_candidate_list_is_scored_item_by_item_test() {
  let w = world.new()
  let judged = corrected_order(w)
  let examples = [exported(w, judged)]
  // The recorded recommendation: two of three items kept, one removed.
  let assert [#(_, recorded)] = learning.bundle_tally([judged])
  assert #(recorded.items_proposed, recorded.kept, recorded.removed)
    == #(3, 2, 1)
  // A candidate that proposes the two right items, in another order, is
  // right on every item it proposed, though its list is not the final one.
  let near =
    learning.bundle_replay(
      examples,
      answering([
        #(
          "order-130",
          order([#("invoice", IssueInvoice(10)), #("reply", Reply("thanks"))]),
        ),
      ]),
    )
  assert near.unanswered == []
  assert near.tally.items_proposed == 2
  assert near.tally.kept == 2
  assert near.tally.moved == 1
  assert near.tally.modified == 1
  assert learning.bundle_precision(near.tally) == Ok(1.0)
  assert learning.bundle_recall(near.tally) == Ok(1.0)
  // A candidate that proposes none of it scores nothing, where the whole
  // list scores both candidates alike: neither is the final list.
  let far =
    learning.bundle_replay(
      examples,
      answering([#("order-130", order([#("refund", Refund(80))]))]),
    )
  assert #(far.tally.items_proposed, far.tally.removed, far.tally.added)
    == #(1, 1, 2)
  assert learning.bundle_precision(far.tally) == Ok(0.0)
  assert learning.bundle_recall(far.tally) == Ok(0.0)
  let whole = fn(lists) {
    learning.replay(examples, answering(lists), same: fn(a, b) { a == b }).tally
  }
  assert whole([
      #(
        "order-130",
        order([#("invoice", IssueInvoice(10)), #("reply", Reply("thanks"))]),
      ),
    ])
    == whole([#("order-130", order([#("refund", Refund(80))]))])
}

pub fn a_candidate_that_repeats_the_record_scores_what_the_record_scores_test() {
  let w = world.new()
  // Automation, a pre-denial kept by a person, an escalation corrected at
  // the delegate point, a denial, and a list judged whole.
  let routine =
    recommend(
      w,
      itemised_desk(bundle_rules()),
      "order-131",
      order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))]),
    )
  let asks =
    itemised_desk(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ =
    recommend(
      w,
      asks,
      "order-132",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let c = card(w, asks, "order-132", ana)
  let assert Ok(kept) =
    world.in_tx(w, decisions.decide_bundle(
      asks,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("refund"), reason: Some(Reason("ticket", None))),
    ))
  let d = order_desk(False)
  let _ = recommend(w, d, "order-133", order_77())
  let c = card(w, d, "order-133", ana)
  let assert Ok(_) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk(False),
      "order-133/invoice/1",
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    )
  let escalated = world.read(w, d, "order-133")
  let denied =
    recommend(
      w,
      desk_under(deny_policy()),
      "order-134",
      order([#("invoice", IssueInvoice(10)), #("refund", Refund(80))]),
    )
  let all = [
    routine,
    kept,
    escalated,
    denied,
    corrected_order(w),
    reviewed_order(w),
  ]
  let repeat =
    answering(
      list.map(all, fn(known) {
        let assert [ref, ..] = known.context.refs
        #(ref.id, known.recommendation.output)
      }),
    )
  let replayed = learning.bundle_replay(list.map(all, exported(w, _)), repeat)
  assert replayed.unanswered == []
  assert learning.bundle_tally(all)
    == [#(Rules("order-model", "1"), replayed.tally)]
  // A candidate that proposes what the reviewer left is as proposed.
  let reviewed = reviewed_order(world.new())
  let right =
    learning.bundle_replay(
      [exported(w, reviewed)],
      answering([#("order-139", order([#("reply", Reply("thanks"))]))]),
    )
  assert #(right.tally.as_proposed, right.tally.kept, right.tally.added)
    == #(1, 1, 0)
}

pub fn an_item_nobody_saw_is_not_counted_against_a_candidate_test() {
  let w = world.new()
  // Every item pre-approved and released: nobody judged any of them.
  let routine =
    recommend(
      w,
      itemised_desk(bundle_rules()),
      "order-135",
      order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))]),
    )
  let replayed =
    learning.bundle_replay(
      [exported(w, routine)],
      answering([
        #(
          "order-135",
          order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
        ),
      ]),
    )
  // The reply nobody judged, the refund nobody saw, and the follow-up the
  // candidate left out that nobody judged: none counts for or against it,
  // as none counts in the recorded tally.
  assert replayed.tally.unverified == 3
  assert replayed.tally.items_proposed == 0
  assert replayed.tally.added == 0
  assert learning.bundle_recall(replayed.tally) == Error(Nil)
  let assert [#(_, recorded)] = learning.bundle_tally([routine])
  assert learning.bundle_recall(recorded) == Error(Nil)
  // A candidate that cannot answer is reported, and counts nowhere.
  let silent = learning.bundle_replay([exported(w, routine)], answering([]))
  assert silent.tally.proposed == 0
  let assert [#(id, _)] = silent.unanswered
  assert id == routine.id
}

pub fn leaving_out_an_item_nobody_judged_keeps_the_recall_test() {
  let w = world.new()
  // The reply is pre-approved and nobody judges it; the operator keeps the
  // refund the item policy denied.
  let asks =
    itemised_desk(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ =
    recommend(
      w,
      asks,
      "order-138",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let c = card(w, asks, "order-138", ana)
  let assert Ok(kept) =
    world.in_tx(w, decisions.decide_bundle(
      asks,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("refund"), reason: Some(Reason("ticket", None))),
    ))
  let assert [#(_, recorded)] = learning.bundle_tally([kept])
  assert learning.bundle_recall(recorded) == Ok(1.0)
  let replayed =
    learning.bundle_replay(
      [exported(w, kept)],
      answering([#("order-138", order([#("refund", Refund(80))]))]),
    )
  assert replayed.tally.added == 0
  assert replayed.tally.unverified == 1
  assert learning.bundle_recall(replayed.tally) == Ok(1.0)
}

const rhea = Validator(subject: "rhea", holds: ["auditors"])

/// A list the policy released and sampled, and a reviewer corrected
/// afterwards, taking the follow-up out.
fn reviewed_order(w: World) -> Occurrence(Bundle(Command)) {
  let sampled =
    decisions.desk(
      point() |> decisions.reviewed_by("auditors"),
      drives: fn(_) {
        Gated(name: "sender", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
          Ok(Nil)
        })
      },
      under: fn(_) {
        Ok(policies.checked(
          version: 1,
          rules: [When(Always, Proceed(policy.PerCent(100), None))],
          otherwise: AnyoneHolding("nobody"),
        ))
      },
      over: memory.port(),
    )
  let released =
    recommend(
      w,
      sampled,
      "order-139",
      order([
        #("reply", Reply("thanks")),
        #("followup", ScheduleFollowup(7)),
      ]),
    )
  let assert occurrence.Released(..) = released.status
  let assert Ok(reviewed) =
    world.in_tx(
      w,
      decisions.review_bundle(
        sampled,
        _,
        card(w, sampled, "order-139", rhea),
        final: order([#("reply", Reply("thanks"))]),
        reasons: [#(named("followup"), Reason("already booked", None))],
      ),
    )
  reviewed
}

fn document(example: learning.Example(Bundle(Command))) -> String {
  let assert Ok(document) =
    learning.example_to_json(example, bundle.codec(of: command_codec()))
  document
}

fn list_at(text: String, name: String, decoder: decode.Decoder(a)) -> List(a) {
  let assert Ok(found) =
    json.parse(text, decode.at([name], decode.list(decoder)))
  found
}

pub fn the_export_keeps_the_item_supervision_test() {
  let w = world.new()
  let d = order_desk(True)
  // The invoice of 1200 goes to finance by the item policy; the operator
  // takes the follow-up out with a reason, and finance corrects the
  // invoice.
  let _ = recommend(w, d, "order-136", order_77())
  let c = card(w, d, "order-136", ana)
  let assert Ok(_) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.remove(
          named("followup"),
          reason: Reason("already booked", None),
        ),
    ))
  let assert Ok(_) =
    review_by_bo(
      w,
      review_desk(True),
      "order-136/invoice/1",
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    )
  let text = document(exported(w, world.read(w, d, "order-136")))
  let string_at = fn(path) { decode.at(path, decode.string) }
  let by = decode.at(["by"], decode.optional(decode.string))
  // The same document format, with more members.
  assert json.parse(text, string_at(["format"])) == Ok("decision-example.v1")
  // The item policy's answers at admission.
  assert json.parse(text, decode.at(["item_policy_version"], decode.int))
    == Ok(8)
  assert list_at(text, "pre_judgments", {
      use item <- decode.then(string_at(["item"]))
      use answer <- decode.then(string_at(["answer", "t"]))
      decode.success(#(item, answer))
    })
    == [
      #("reply", "pre_approve"),
      #("invoice", "hand_to"),
      #("followup", "needs_operator"),
    ]
  // Where each item stands.
  assert list_at(text, "items", {
      use item <- decode.then(string_at(["item"]))
      use state <- decode.then(string_at(["state", "t"]))
      decode.success(#(item, state))
    })
    == [
      #("reply", "pre_judged"),
      #("invoice", "by_delegate"),
      #("followup", "judged_by_person"),
    ]
  // Every item reason, with who gave it: the operator's and finance's.
  assert list_at(text, "item_reasons", {
      use who <- decode.then(string_at(["by"]))
      use item <- decode.then(string_at(["item"]))
      use category <- decode.then(string_at(["reason", "category"]))
      decode.success(#(who, item, category))
    })
    == [
      #("ana", "followup", "already booked"),
      #("bo", "invoice", "contract discount"),
    ]
  // The hand-over the item policy made, and how the item came back.
  assert list_at(text, "hand_overs", {
      use item <- decode.then(string_at(["item"]))
      use point <- decode.then(string_at(["point"]))
      use who <- decode.then(by)
      decode.success(#(item, point, who))
    })
    == [#("invoice", "invoice-review", None)]
  assert list_at(text, "returns", {
      use item <- decode.then(string_at(["item"]))
      use who <- decode.then(by)
      use result <- decode.then(string_at(["result", "t"]))
      decode.success(#(item, who, result))
    })
    == [#("invoice", Some("bo"), "corrected")]
}

pub fn a_list_judged_whole_without_reasons_exports_as_before_test() {
  let w = world.new()
  let asks =
    desk_under(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ = recommend(w, asks, "order-137", order([#("reply", Reply("thanks"))]))
  let c = card(w, asks, "order-137", ana)
  let assert Ok(approved) =
    world.in_tx(w, decisions.decide(asks, _, c, vocabulary.Approve))
  let assert Ok(object) =
    json.parse(
      document(exported(w, approved)),
      decode.dict(decode.string, decode.dynamic),
    )
  assert list.sort(dict.keys(object), string.compare)
    == list.sort(
      [
        "format", "occurrence", "point", "as_of", "renderer", "prompt",
        "context", "reads", "recommendation", "policy_version", "expansions",
        "notes", "verdicts", "assessments", "final",
      ],
      string.compare,
    )
  // Without an item policy a verdict judges the whole list: the reasons
  // are written, and no item states, which would hold only the items the
  // verdict named.
  let assert Ok(object) =
    json.parse(
      document(exported(w, corrected_order(w))),
      decode.dict(decode.string, decode.dynamic),
    )
  assert dict.has_key(object, "item_reasons")
  assert !dict.has_key(object, "items")
  assert !dict.has_key(object, "pre_judgments")
}
