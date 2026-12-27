//// Use case 22: policies at two levels, and handing one item over. An
//// order's reply, invoice, refund and follow-up are commands of one
//// bundle. An item policy pre-judges each command from its own facts, the
//// bundle policy answers over the whole list, a deny is never passed, and
//// one item may be handed to a delegate point and judged there alone
//// (ADR 0078).

import decisions.{type Bundled, type Desk, type Ordinary, type Point, Gated}
import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/entry
import decisions/fact.{type Key}
import decisions/item_policy
import decisions/learning
import decisions/memory.{type Tx}
import decisions/model
import decisions/occurrence.{type Occurrence}
import decisions/policy.{
  type Policy, Always, AnyoneHolding, Deny, Never, Proceed, Several, When,
}
import decisions/store
import decisions/testing
import decisions/view
import decisions/vocabulary.{
  type Validator, Approve, Correct, Manifest, Reason, Recommendation, RuleFired,
  Rules, Trigger, Validator,
}
import decisions/wire
import gleam/bit_array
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
import json/blueprint/value
import support/bundles.{bundle_of as order, card, kinds, named}
import support/held
import support/policies
import support/proposing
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

fn point() -> Point(Bundle(Command), Bundled) {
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

/// The tool that keeps the names of the items it was handed under "sent".
fn name_sender(_: Bundle(Command)) -> decisions.Gated(Bundle(Command), Tx) {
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
}

/// The tool that keeps each item it was handed with its command.
fn sender(_: Bundle(Command)) -> decisions.Gated(Bundle(Command), Tx) {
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
}

/// The tool that keeps nothing, where no test reads what was sent.
fn silent_sender(_: Bundle(Command)) -> decisions.Gated(Bundle(Command), Tx) {
  Gated(name: "sender", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
    Ok(Nil)
  })
}

fn desk_under(policy: Policy) -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    point(),
    drives: name_sender,
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

fn proposal(
  key: String,
  output: Bundle(Command),
) -> proposing.Proposed(Bundle(Command)) {
  proposing.proposal(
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
      reads: vocabulary.no_reads,
    ),
  )
}

fn recommend(
  w: World,
  d: Desk(Bundle(Command), Bundled, Tx),
  key: String,
  output: Bundle(Command),
) -> Occurrence(Bundle(Command)) {
  let assert Ok(known) =
    world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key:,
      proposal: proposal(key, output),
    ))
  known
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
  assert kinds(known) == ["expected", "recommended", "policy_applied"]
  assert occurrence.decided_by(known) == Some(occurrence.ThePolicy(1))
  assert occurrence.account(known)
    == occurrence.Denied(version: 1, reason: denial)
  // No card: nobody can pass a deny.
  let assert Error(_) =
    world.in_tx(w, decisions.open(
      d,
      _,
      occurrence: proposing.key_of("order-81"),
      by: ana,
      latest: world.unchanged,
    ))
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
  let assert Ok(decisions.VerdictRefused(
    refusal: decisions.PolicyDenies(reason:),
    occurrence: kept,
  )) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      bundle.whole(decisions.judging(c), final: with_refund, reasons: [
        #(named("refund"), Reason("customer overpaid", None)),
      ]),
    ))
  assert reason == denial
  // The attempt is kept on the record, and nothing else was written.
  assert world.read(w, d, proposing.key_of("order-82")).entries == kept.entries
  assert kinds(kept)
    == [
      "expected",
      "recommended",
      "policy_applied",
      "opened",
      "verdict_refused",
    ]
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
  let assert Ok(decisions.VerdictStands(released)) =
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
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-83"),
    ))
  let known = world.read(w, d, proposing.key_of("order-83"))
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

fn itemised() -> Point(Bundle(Command), Bundled) {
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

fn itemised_desk(bundle_policy: Policy) -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    itemised(),
    drives: name_sender,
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
  assert kinds(world.read(w, d, proposing.key_of("order-91")))
    == ["expected", "recommended", "policy_applied", "opened"]
  // Approving without judging the invoice is refused.
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, decisions.judging(c)))
    == Error(decisions.ItemUnjudged("invoice"))
  let assert Ok(decisions.VerdictStands(released)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, kept))
  let assert occurrence.Released(..) = released.status
  assert kinds(released)
    == [
      "expected", "recommended", "policy_applied", "opened", "decided",
      "policy_applied", "released",
    ]
  let assert [judged] =
    list.filter_map(released.entries, fn(e) {
      case e.event {
        entry.Decided(judged:, ..) -> Ok(judged)
        _ -> Error(Nil)
      }
    })
  assert judged == [entry.JudgedItem("invoice", entry.Kept)]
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
  let assert Ok(decisions.VerdictStands(kept)) =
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

fn review_point() -> Point(Command, Ordinary) {
  decisions.point("invoice-review", command_codec())
  |> decisions.allowing(vocabulary.ApproveRejectOrCorrect)
  |> decisions.valid_for(duration.hours(24))
}

/// The delegate point: finance judges one command, and the result returns
/// to its bundle in the same transaction.
fn review_desk(hand_large: Bool) -> Desk(Command, Ordinary, Tx) {
  review_desk_with(hand_large, False)
}

/// A strict order desk also denies any list whose total is under 500.
fn review_desk_with(
  hand_large: Bool,
  strict: Bool,
) -> Desk(Command, Ordinary, Tx) {
  decisions.desk(
    review_point(),
    drives: invoicer,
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
fn order_desk(hand_large: Bool) -> Desk(Bundle(Command), Bundled, Tx) {
  order_desk_with(hand_large, False)
}

fn order_desk_with(
  hand_large: Bool,
  strict: Bool,
) -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    itemised()
      |> decisions.hands_to("invoice-review")
      |> decisions.valid_for(duration.hours(72)),
    drives: sender,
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
      decisions.take(review_desk_with(hand_large, strict), tx, h)
      |> result.map(fn(_) { Nil })
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, r) {
      decisions.recall(review_desk_with(hand_large, strict), tx, r)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

/// The delegate point's own tool: it issues an invoice recommended at the
/// point directly. A handed-over item never reaches it.
fn invoicer(_: Command) -> decisions.Gated(Command, Tx) {
  Gated(name: "invoicer", guard: fn(_, _) { Ok([]) }, execute: fn(tx, out) {
    Ok(world.push(tx, "invoiced", show(decisions.output(out))))
  })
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
    world.in_tx(w, decisions.open(
      review_desk(hand_large),
      _,
      occurrence: proposing.key_of(key),
      by: bo,
      latest: world.unchanged,
    ))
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
  let assert Ok(decisions.VerdictStands(handed)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  assert handed.status == occurrence.WaitingForReturns
  // A head keeps it as `recommended`: undecided, and nobody is asked.
  assert occurrence.status_name(handed.status) == "recommended"
  assert occurrence.outstanding(handed) == [#("invoice", "invoice-review")]
  // Nobody judges the bundle while the invoice is out.
  assert world.in_tx(w, decisions.open(
      d,
      _,
      occurrence: proposing.key_of("order-77"),
      by: ana,
      latest: world.unchanged,
    ))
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
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide(
      review_desk(False),
      _,
      review,
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    ))
  // The return only records, in finance's transaction: the bundle's policy
  // is not read there and nothing is released.
  let recorded = world.read(w, d, proposing.key_of("order-77"))
  // Nothing is out any more, and nobody is asked until the wake-up.
  assert recorded.status == occurrence.WaitingForReturns
  assert occurrence.outstanding(recorded) == []
  assert kinds(recorded)
    == [
      "expected",
      "recommended",
      "policy_applied",
      "opened",
      "handed_over",
      "returned",
    ]
  assert world.all(w.db, "sent") == []
  // The bundle's next wake-up, due at once, asks the policy and releases.
  let assert Ok(decisions.Woken(_)) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-77"),
    ))
  let released = world.read(w, d, proposing.key_of("order-77"))
  assert kinds(released)
    == [
      "expected", "recommended", "policy_applied", "opened", "handed_over",
      "returned", "policy_applied", "released",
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
      named("invoice"),
      Some("bo"),
      entry.DelegateCorrected(Reason("contract discount", None)),
    )
  // The same return sent again is refused.
  let assert Some(again) =
    decisions.return_of(world.read(
      w,
      review_desk(False),
      proposing.key_of("order-77/invoice/1"),
    ))
  assert world.in_tx(w, decisions.returned(d, _, again))
    == Error(decisions.NotHandedOver(proposing.key_of("order-77/invoice/1")))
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
  let assert Ok(decisions.VerdictStands(judged)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
  assert judged.status == occurrence.WaitingForReturns
  assert world.all(w.db, "sent") == []
  // Finance approves; the policy, asked again, releases the list.
  let review = open_review(w, True, "order-78/invoice/1")
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide(
      review_desk(True),
      _,
      review,
      vocabulary.Approve,
    ))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-78"),
    ))
  let assert occurrence.Released(..) =
    world.read(w, d, proposing.key_of("order-78")).status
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
      occurrence: proposing.key_of("order-79/invoice/1"),
    ))
  wake_bundle(w, d, "order-79")
  let back = world.read(w, d, proposing.key_of("order-79"))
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
    world.in_tx(
      w,
      decisions.reject_bundle(
        d,
        _,
        c,
        reason: Reason("wrong customer", None),
        reasons: [],
      ),
    )
  let assert occurrence.Rejected(..) = rejected.status
  let recalled =
    world.read(w, review_desk(True), proposing.key_of("order-80/invoice/1"))
  assert recalled.status == occurrence.Expired(ending.Recalled)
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
  let assert Ok(decisions.VerdictStands(kept)) =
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
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let review = open_review(w, False, "order-102/invoice/1")
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide(
      review_desk(False),
      _,
      review,
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    ))
  wake_bundle(w, d, "order-102")
  let escalated = world.read(w, d, proposing.key_of("order-102"))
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

/// The bundle's wake-up, which a return makes due at once: the
/// application's scheduler delivers it.
fn wake_bundle(
  w: World,
  d: Desk(Bundle(Command), Bundled, Tx),
  key: String,
) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(d, _, occurrence: proposing.key_of(key)))
  Nil
}

fn review_by_bo(
  w: World,
  desk: Desk(Command, Ordinary, Tx),
  key: String,
  verdict,
) {
  let assert Ok(c) =
    world.in_tx(w, decisions.open(
      desk,
      _,
      occurrence: proposing.key_of(key),
      by: bo,
      latest: world.unchanged,
    ))
  world.in_tx(w, decisions.decide(desk, _, c, verdict))
}

pub fn a_card_shown_before_a_return_is_stale_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-110", order_77())
  // The operator opens the card while the invoice is out.
  let c = card(w, d, "order-110", ana)
  // Finance rejects the invoice; the follow-up still needs the operator.
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk(True),
      "order-110/invoice/1",
      vocabulary.Reject(Reason("billed already", None)),
    )
  wake_bundle(w, d, "order-110")
  let back = world.read(w, d, proposing.key_of("order-110"))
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
  let assert Ok(decisions.VerdictStands(released)) =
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

pub fn an_item_handed_over_again_gets_a_new_delegate_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-113", order_77())
  world.at(w, duration.hours(25))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: proposing.key_of("order-113/invoice/1"),
    ))
  wake_bundle(w, d, "order-113")
  let c = card(w, d, "order-113", ana)
  let assert Ok(decisions.VerdictStands(handed)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  assert occurrence.outstanding(handed) == [#("invoice", "invoice-review")]
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk(True),
      "order-113/invoice/2",
      vocabulary.Approve,
    )
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-113"),
    ))
  let assert occurrence.Released(..) =
    world.read(w, d, proposing.key_of("order-113")).status
}

pub fn a_bundle_that_lapsed_before_a_return_expires_at_its_wake_up_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-114", order_77())
  // Past both deadlines, the delegate's wake-up runs first: its return is
  // recorded and decides nothing.
  world.at(w, duration.hours(73))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: proposing.key_of("order-114/invoice/1"),
    ))
  assert occurrence.is_undecided(
    world.read(w, d, proposing.key_of("order-114")).status,
  )
  wake_bundle(w, d, "order-114")
  let lapsed = world.read(w, d, proposing.key_of("order-114"))
  assert lapsed.status == occurrence.Expired(ending.DeadlinePassed)
  assert kinds(lapsed)
    == ["expected", "recommended", "policy_applied", "returned", "expired"]
  assert learning.escalations([lapsed])
    == [#("invoice-review", learning.Escalations(1, 0, 0, 0, 1, 0, 0))]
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
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, first))
  // The same act again stands.
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, first))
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

/// A hand-over sent again with the same item changed to another command,
/// for the same reason, is another act: the list it leaves differs.
pub fn a_hand_over_that_leaves_another_list_is_not_a_retry_test() {
  let w = world.new()
  let d = order_desk(False)
  let _ = recommend(w, d, "order-156", order_77())
  let c = card(w, d, "order-156", ana)
  let handing = fn(days) {
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.change(
          named("followup"),
          to: ScheduleFollowup(days),
          reason: Reason("sooner", None),
        )
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  }
  let assert Ok(_) = handing(3)
  let assert Ok(_) = handing(3)
  assert handing(4) == Error(decisions.NotAwaiting)
}

/// A hand-over asks the policy again, as a correction does, also when it
/// leaves the list as shown and the point has no item policy: a policy
/// published since that denies the list refuses it.
pub fn a_hand_over_of_a_list_the_policy_now_denies_is_refused_test() {
  let w = world.new()
  let _ = recommend(w, plain_order_desk(Asked), "order-157", order_77())
  let denying =
    decisions.desk(
      point()
        |> decisions.hands_to("invoice-review")
        |> decisions.valid_for(duration.hours(72)),
      drives: silent_sender,
      under: fn(_) {
        Ok(policies.checked(
          version: 4,
          rules: [When(Always, Deny(no_invoices))],
          otherwise: AnyoneHolding("ops"),
        ))
      },
      over: memory.port(),
    )
    |> decisions.handing_over(hand: fn(_, _) { Ok(Nil) }, recall: fn(_, _) {
      Ok(Nil)
    })
  let c = card(w, denying, "order-157", ana)
  let assert Ok(decisions.VerdictRefused(
    refusal: decisions.PolicyDenies(reason:),
    ..,
  )) =
    world.in_tx(w, decisions.decide_bundle(
      denying,
      _,
      c,
      decisions.judging(c)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  assert reason == no_invoices
}

/// A hand-over is kept as an approval of the list it leaves. On one card,
/// denied for one reason, it is the same refused verdict as a judgment that
/// keeps the item: the record holds one entry.
pub fn a_denied_hand_over_and_a_denied_keep_are_one_entry_test() {
  let w = world.new()
  let under = fn(rules) {
    order_desk_under(fn(_) {
      Ok(policies.checked(version: 1, rules:, otherwise: AnyoneHolding("ops")))
    })
    |> decisions.item_policy(under: fn(_) { Ok(handing_rules(False)) })
  }
  let _ = recommend(w, under([]), "order-167", order_77())
  let c = card(w, under([]), "order-167", ana)
  let denied = fn(judged) {
    let assert Ok(decisions.VerdictRefused(occurrence: kept, ..)) =
      world.in_tx(w, decisions.decide_bundle(
        under([When(Always, Deny(denial))]),
        _,
        c,
        decisions.judging(c)
          |> bundle.keep(named("followup"), reason: None)
          |> judged,
      ))
    occurrence.refusals(kept)
  }
  let assert [#("ana", Approve, _)] as once =
    denied(bundle.hand_over(_, named("invoice"), to: "invoice-review"))
  assert denied(bundle.keep(_, named("invoice"), reason: None)) == once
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
  let assert Ok(decisions.VerdictStands(judged)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      bundle.whole(decisions.judging(c), final: order_77(), reasons: []),
    ))
  assert judged.status == occurrence.WaitingForReturns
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
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  // Finance cuts the invoice to 100: the list's total falls under 500.
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk_with(False, True),
      "order-119/invoice/1",
      Correct(IssueInvoice(100), Reason("goodwill", None)),
    )
  wake_bundle(w, d, "order-119")
  let back = world.read(w, d, proposing.key_of("order-119"))
  assert back.status == occurrence.Awaiting(AnyoneHolding("ops"))
  assert back.later == []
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

pub fn an_approval_before_a_return_does_not_count_after_it_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-120", order_77())
  let c = card(w, d, "order-120", ana)
  let judgment =
    decisions.judging(c) |> bundle.keep(named("followup"), reason: None)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  // Finance raises the invoice to 2500: the total asks the operators again.
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk(True),
      "order-120/invoice/1",
      Correct(IssueInvoice(2500), Reason("late fee", None)),
    )
  wake_bundle(w, d, "order-120")
  let back = world.read(w, d, proposing.key_of("order-120"))
  assert back.status == occurrence.Awaiting(AnyoneHolding("ops"))
  assert world.all(w.db, "sent") == []
  // The operator's act before the return, sent again, is refused: the list
  // changed since.
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
    == Error(decisions.OutputChanged)
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn a_retry_stands_until_a_return_changes_the_judgments_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-122", order_77())
  let c = card(w, d, "order-122", ana)
  let judgment =
    decisions.judging(c) |> bundle.keep(named("followup"), reason: None)
  let assert Ok(decisions.VerdictStands(first)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  // Sent again while the invoice is out, the same act stands.
  let assert Ok(decisions.VerdictStands(again)) =
    world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
  assert again.entries == first.entries
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk(True),
      "order-122/invoice/1",
      vocabulary.Approve,
    )
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-122"),
    ))
  let assert occurrence.Released(..) =
    world.read(w, d, proposing.key_of("order-122")).status
  // After the return the card no longer shows the judgments that stand:
  // it is refused as any stale card is, whatever the bundle has become.
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
    == Error(decisions.OutputChanged)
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
      occurrence: proposing.key_of("order-123/invoice/1"),
    ))
  wake_bundle(w, d, "order-123")
  let c = card(w, d, "order-123", ana)
  let assert Ok(decisions.VerdictStands(_)) =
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
    decisions.return_of(world.read(
      w,
      review_desk(True),
      proposing.key_of("order-123/invoice/1"),
    ))
  assert world.in_tx(w, decisions.returned(d, _, old))
    == Error(decisions.NotHandedOver(proposing.key_of("order-123/invoice/1")))
}

/// An item name may hold a slash (ADR 0077): the return is matched by its
/// delegate key, which is never parsed, so the item comes back.
pub fn an_item_whose_name_holds_a_slash_returns_test() {
  let w = world.new()
  let d = order_desk(True)
  let known =
    recommend(
      w,
      d,
      "order-130",
      order([
        #("reply", Reply("thanks")),
        #("ops/notify", IssueInvoice(1200)),
      ]),
    )
  assert occurrence.outstanding(known) == [#("ops/notify", "invoice-review")]
  // The key escapes the slash, so no other bundle's hand-over shares it.
  let key = "order-130/ops%2Fnotify/1"
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(w, review_desk(True), key, vocabulary.Approve)
  let back = world.read(w, d, proposing.key_of("order-130"))
  assert occurrence.outstanding(back) == []
  let assert [returned] =
    list.filter_map(back.entries, fn(e) {
      case e.event {
        entry.Returned(item:, result:, ..) -> Ok(#(item, result))
        _ -> Error(Nil)
      }
    })
  assert returned == #(named("ops/notify"), entry.DelegateApproved)
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-130"),
    ))
  assert world.all(w.db, "sent") == ["reply=thanks,ops/notify=invoice 1200"]
  world.invariants_hold(w, [
    testing.audit_record(d),
    testing.audit_record(review_desk(True)),
  ])
}

/// A judgment holds what the operator did and the showing it answers: it is
/// refused with any other card, and what it is applied to comes from the
/// record, never from the caller.
pub fn a_judgment_answers_the_card_it_was_started_from_test() {
  let w = world.new()
  let always_ask =
    policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("ops"))
  let d = itemised_desk(always_ask)
  let _ =
    recommend(
      w,
      d,
      "order-135",
      order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(400))]),
    )
  let first = card(w, d, "order-135", ana)
  // Another operator's card is another showing.
  let second = card(w, d, "order-135", cy)
  let judgment =
    decisions.judging(first) |> bundle.keep(named("invoice"), reason: None)
  assert world.in_tx(w, decisions.preview(d, _, second, judgment))
    == Error(decisions.OutputChanged)
  assert world.in_tx(w, decisions.decide_bundle(d, _, second, judgment))
    == Error(decisions.OutputChanged)
  // Applied to a list of the caller's making, it shows what it would do
  // there and decides nothing.
  let elsewhere = order([#("invoice", IssueInvoice(9000))])
  let applied =
    bundle.apply(judgment, to: elsewhere, set_aside: [], out: [], delegates: [])
  assert bundle.outcome(applied) == Ok(elsewhere)
  assert bundle.faults(applied) == []
  let assert Ok(decisions.VerdictStands(released)) =
    world.in_tx(w, decisions.decide_bundle(d, _, first, judgment))
  let assert occurrence.Released(final:, ..) = released.status
  assert final
    == order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(400))])
}

// -- A return only records ------------------------------------------------------------

fn credit_ok() -> Key(Bool) {
  fact.flag("credit_ok")
}

/// The delegate point, returning to the bundle desk `target` builds.
fn review_desk_to(
  target: fn() -> Desk(Bundle(Command), Bundled, Tx),
) -> Desk(Command, Ordinary, Tx) {
  decisions.desk(
    review_point(),
    drives: invoicer,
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
    decisions.returned(target(), tx, sent)
    |> result.map(fn(_) { Nil })
    |> result.map_error(decisions.DeskRefused)
  })
}

/// A bundle desk whose policy `read` reads, handing invoices of 1000 or
/// more to `invoice-review` at admission. Its policy may consult
/// `credit.check`, which answers `credit_ok`.
fn order_desk_under(
  read: fn(Tx) -> Result(Policy, String),
) -> Desk(Bundle(Command), Bundled, Tx) {
  let finance = fn() { review_desk_to(fn() { order_desk_under(read) }) }
  decisions.desk(
    itemised()
      |> decisions.hands_to("invoice-review")
      |> decisions.answer(credit_ok(), from: "credit.check")
      |> decisions.valid_for(duration.hours(72)),
    drives: sender,
    under: read,
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(handing_rules(True)) })
  |> decisions.consulting(fn(_, _) { Ok(Nil) })
  |> decisions.handing_over(
    hand: fn(tx, h) {
      decisions.take(finance(), tx, h)
      |> result.map(fn(_) { Nil })
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, r) {
      decisions.recall(finance(), tx, r)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

fn reply_and_invoice() -> Bundle(Command) {
  order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(1200))])
}

/// The delegate's verdict never fails for the bundle's policy: `returned`
/// reads none. The bundle's own wake-up fails while the policy cannot be
/// read, is delivered again, and releases once it can.
pub fn a_bundle_policy_that_cannot_be_read_does_not_fail_the_delegate_test() {
  let w = world.new()
  let working = order_desk_under(fn(_) { Ok(bundle_rules()) })
  let down = order_desk_under(fn(_) { Error("policy store down") })
  let known = recommend(w, working, "order-131", reply_and_invoice())
  assert occurrence.outstanding(known) == [#("invoice", "invoice-review")]
  // Finance approves while the bundle's policy cannot be read.
  let assert Ok(decisions.VerdictStands(judged)) =
    review_by_bo(
      w,
      review_desk_to(fn() { down }),
      "order-131/invoice/1",
      vocabulary.Approve,
    )
  let assert occurrence.Released(..) = judged.status
  let recorded = world.read(w, working, proposing.key_of("order-131"))
  assert kinds(recorded)
    == ["expected", "recommended", "policy_applied", "returned"]
  // The bundle's wake-up is the one that fails, and it writes nothing.
  assert world.in_tx(w, decisions.wake(
      down,
      _,
      occurrence: proposing.key_of("order-131"),
    ))
    == Error(decisions.NoPolicy("policy store down"))
  assert world.read(w, working, proposing.key_of("order-131")).entries
    == recorded.entries
  assert world.all(w.db, "sent") == []
  // Delivered again once the policy can be read, it releases the list.
  wake_bundle(w, working, "order-131")
  assert world.all(w.db, "sent") == ["reply=thanks,invoice=invoice 1200"]
  world.invariants_hold(w, [testing.audit_record(working)])
}

/// A bundle policy that could not be published does not fail the delegate
/// either: the wake-up refuses it.
pub fn an_unpublishable_bundle_policy_does_not_fail_the_delegate_test() {
  let w = world.new()
  let working = order_desk_under(fn(_) { Ok(bundle_rules()) })
  let undeclared =
    policies.checked(
      version: 3,
      rules: [When(policy.is(fact.text("region"), "eu"), Proceed(Never, None))],
      otherwise: AnyoneHolding("ops"),
    )
  let unpublishable = order_desk_under(fn(_) { Ok(undeclared) })
  let _ = recommend(w, working, "order-132", reply_and_invoice())
  let assert Ok(decisions.VerdictStands(judged)) =
    review_by_bo(
      w,
      review_desk_to(fn() { unpublishable }),
      "order-132/invoice/1",
      vocabulary.Approve,
    )
  let assert occurrence.Released(..) = judged.status
  let assert Error(decisions.Unpublishable(_)) =
    world.in_tx(w, decisions.wake(
      unpublishable,
      _,
      occurrence: proposing.key_of("order-132"),
    ))
  wake_bundle(w, working, "order-132")
  let assert occurrence.Released(..) =
    world.read(w, working, proposing.key_of("order-132")).status
}

/// A return to a bundle that waits for a consulted point is recorded and
/// asks nothing: the consulted point's answer asks the policy, on the list
/// as it then stands.
pub fn a_return_while_the_bundle_waits_for_a_consulted_point_test() {
  let w = world.new()
  let consults =
    policies.checked(
      version: 1,
      rules: [
        When(
          policy.Not(policy.known(credit_ok())),
          policy.Consult("credit.check"),
        ),
        When(policy.is(credit_ok(), True), Proceed(Never, None)),
      ],
      otherwise: AnyoneHolding("ops"),
    )
  let d = order_desk_under(fn(_) { Ok(consults) })
  let known = recommend(w, d, "order-133", reply_and_invoice())
  assert known.status
    == occurrence.Recommended(consulting: Some("credit.check"))
  assert occurrence.outstanding(known) == [#("invoice", "invoice-review")]
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk_to(fn() { d }),
      "order-133/invoice/1",
      vocabulary.Approve,
    )
  let returned = world.read(w, d, proposing.key_of("order-133"))
  assert kinds(returned)
    == ["expected", "recommended", "policy_applied", "returned"]
  assert returned.status
    == occurrence.Recommended(consulting: Some("credit.check"))
  // The return made nothing due: the bundle still waits for the answer.
  assert occurrence.returned_at(returned) == None
  let assert Ok(decisions.NotDue(_)) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("order-133"),
    ))
  assert world.all(w.db, "sent") == []
  // The credit check answers: the policy is asked and the list released.
  let assert Ok(informed) =
    world.in_tx(
      w,
      decisions.inform(
        d,
        _,
        occurrence: proposing.key_of("order-133"),
        from: "credit.check",
        facts: [fact.set(credit_ok(), True)],
      ),
    )
  let assert occurrence.Released(..) = informed.status
  assert world.all(w.db, "sent") == ["reply=thanks,invoice=invoice 1200"]
  world.invariants_hold(w, [testing.audit_record(d)])
}

const cy = Validator(subject: "cy", holds: ["ops"])

/// Under `Several`, an approval given before a return does not count after
/// it: the policy asked again at the wake-up counts approvals afresh.
pub fn several_approvals_are_counted_afresh_after_a_return_test() {
  let w = world.new()
  let two_operators =
    policies.checked(
      version: 1,
      rules: [],
      otherwise: Several(2, AnyoneHolding("ops")),
    )
  let d = order_desk_under(fn(_) { Ok(two_operators) })
  let _ = recommend(w, d, "order-134", order_77())
  let keep_followup = fn(by: Validator) {
    let c = card(w, d, "order-134", by)
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
  }
  // Ana judges the follow-up while the invoice is out: one approval.
  let assert Ok(decisions.VerdictStands(first)) = keep_followup(ana)
  assert first.status == occurrence.WaitingForReturns
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk_to(fn() { d }),
      "order-134/invoice/1",
      vocabulary.Approve,
    )
  wake_bundle(w, d, "order-134")
  let back = world.read(w, d, proposing.key_of("order-134"))
  assert back.status == occurrence.Awaiting(Several(2, AnyoneHolding("ops")))
  // Her approval was of the list before the return: nobody has approved
  // the list that stands.
  assert occurrence.standing(back).1 == []
  let assert Ok(decisions.VerdictStands(again)) = keep_followup(ana)
  assert again.status == occurrence.Awaiting(Several(2, AnyoneHolding("ops")))
  assert world.all(w.db, "sent") == []
  let assert Ok(decisions.VerdictStands(released)) = keep_followup(cy)
  let assert occurrence.Released(..) = released.status
  assert world.all(w.db, "sent")
    == ["reply=thanks,invoice=invoice 1200,followup=followup 7"]
  world.invariants_hold(w, [testing.audit_record(d)])
}

// -- Overrides ----------------------------------------------------------------------

/// `overridden` counts what `learning.policy_tally` counts against the
/// item policy: a pre-approved item a person changed is overridden, as one
/// they removed is, and it stays so when the next person keeps it.
pub fn a_pre_approved_item_a_person_changed_is_overridden_test() {
  let w = world.new()
  let two_operators =
    policies.checked(
      version: 1,
      rules: [],
      otherwise: Several(2, AnyoneHolding("ops")),
    )
  let d = itemised_desk(two_operators)
  let _ =
    recommend(
      w,
      d,
      "order-141",
      order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(400))]),
    )
  // The reply was pre-approved; Ana rewrites it.
  let c = card(w, d, "order-141", ana)
  let assert Ok(decisions.VerdictStands(changed)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.change(
          named("reply"),
          to: Reply("thank you"),
          reason: Reason("too curt", None),
        )
        |> bundle.keep(named("invoice"), reason: None),
    ))
  let assert [decided] =
    list.filter_map(changed.entries, fn(e) {
      case e.event {
        entry.Decided(judged:, ..) -> Ok(judged)
        _ -> Error(Nil)
      }
    })
  assert decided
    == [
      entry.JudgedItem("reply", entry.Changed),
      entry.JudgedItem("invoice", entry.Kept),
    ]
  assert occurrence.judgment_counts(changed).overridden == 1
  // Cy keeps both as Ana left them: the reply still stands changed.
  let c2 = card(w, d, "order-141", cy)
  let assert Ok(decisions.VerdictStands(released)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c2,
      decisions.judging(c2)
        |> bundle.keep(named("reply"), reason: None)
        |> bundle.keep(named("invoice"), reason: None),
    ))
  let assert occurrence.Released(..) = released.status
  let counts = occurrence.judgment_counts(released)
  assert counts.overridden == 1
  assert counts.approved_by_person == 2
  // The policy tally reads the same record the same way.
  assert learning.policy_tally([released])
    == [
      #(
        7,
        learning.PolicyTally(
          pre_approved: 1,
          pre_denied: 0,
          upheld: 0,
          too_permissive: 1,
          too_strict: 0,
          unchecked: 0,
        ),
      ),
    ]
}

pub fn overridden_counts_each_judgment_against_a_pre_judgment_test() {
  let judged = fn(how, pre) {
    occurrence.counts_of([
      #("a", occurrence.JudgedByPerson(by: "ana", how:, pre:)),
    ]).overridden
  }
  assert judged(entry.Kept, item_policy.PreApprove) == 0
  assert judged(entry.Changed, item_policy.PreApprove) == 1
  assert judged(entry.Removed, item_policy.PreApprove) == 1
  assert judged(entry.Kept, item_policy.PreDeny(refund_rule)) == 1
  assert judged(entry.Removed, item_policy.PreDeny(refund_rule)) == 0
  assert judged(entry.Changed, item_policy.NeedsOperator) == 0
}

// -- The library owns the delegate ----------------------------------------------------

/// A bundle desk that hands invoices of 1000 or more to `invoice-review`
/// through `hand`.
fn order_desk_handing(
  hand: fn(Tx, decisions.HandOver(Command)) ->
    Result(Nil, decisions.HandlerFailure),
) -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    itemised()
      |> decisions.hands_to("invoice-review")
      |> decisions.valid_for(duration.hours(72)),
    drives: sender,
    under: fn(_) { Ok(bundle_rules()) },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) { Ok(handing_rules(True)) })
  |> decisions.handing_over(hand:, recall: fn(_, _) { Ok(Nil) })
}

/// A proposal of one command, as an application recommends one directly.
fn direct(key: String, command: Command) -> proposing.Proposed(Command) {
  proposing.proposal(
    trigger: Trigger(kind: "message", id: key),
    about: world.ana,
    context: Manifest(refs: [], renderer: "invoice-1"),
    recommending: Recommendation(
      output: command,
      by: Rules("order-model", "1"),
      explanation: RuleFired("order"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

/// The delegate desk drives a real tool, and a handed-over command still
/// reaches the world once: the delegate's release runs no tool, and the
/// bundle's tool runs the list.
pub fn a_handed_over_command_is_released_once_by_the_bundle_test() {
  let w = world.new()
  let d = order_desk(True)
  let finance = review_desk(True)
  let _ = recommend(w, d, "order-139", order_77())
  let c = card(w, d, "order-139", ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
  let assert Ok(decisions.VerdictStands(judged)) =
    review_by_bo(w, finance, "order-139/invoice/1", vocabulary.Approve)
  let assert occurrence.Released(..) = judged.status
  // Its release names the return in place of a tool, and ran none.
  let assert Ok(entry.Entry(event: entry.Released(tool:, relied:, ..), ..)) =
    list.last(judged.entries)
  assert tool == decisions.return_tool
  assert relied == []
  assert world.all(w.db, "invoiced") == []
  wake_bundle(w, d, "order-139")
  assert world.all(w.db, "sent")
    == ["reply=thanks,invoice=invoice 1200,followup=followup 7"]
  assert world.all(w.db, "invoiced") == []
  // An invoice recommended at the point directly is an ordinary
  // occurrence: its release runs the point's tool.
  let assert Ok(_) =
    world.in_tx(w, proposing.recommend_once(
      finance,
      _,
      key: "invoice-9",
      proposal: direct("invoice-9", IssueInvoice(30)),
    ))
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(w, finance, "invoice-9", vocabulary.Approve)
  assert world.all(w.db, "invoiced") == ["invoice 30"]
}

/// The delegate occurrence is the library's: its id is the hand-over's
/// key, and a hand-over taken again makes no second one.
pub fn a_hand_over_taken_again_makes_no_second_delegate_test() {
  let w = world.new()
  let finance = review_desk(True)
  let d =
    order_desk_handing(fn(tx, h) {
      let first = decisions.take(finance, tx, h)
      let again = decisions.take(finance, tx, h)
      world.push(tx, "taken", case first, again {
        Ok(a), Ok(b) if a == b -> decisions.key_to_string(a.id)
        _, _ -> "the second differs"
      })
      Ok(Nil)
    })
  let _ = recommend(w, d, "order-136", reply_and_invoice())
  assert world.all(w.db, "taken") == ["order-136/invoice/1"]
  let taken = world.read(w, finance, proposing.key_of("order-136/invoice/1"))
  assert kinds(taken) == ["expected", "recommended", "policy_applied"]
  assert taken.parent
    == Some(vocabulary.ParentBundle(proposing.key_of("order-136")))
  assert taken.recommendation.output == IssueInvoice(1200)
}

/// A hand-over is taken only at the point it names, and only under a key
/// that holds nothing else.
pub fn a_hand_over_is_taken_only_at_its_point_and_key_test() {
  let w = world.new()
  let refunds =
    decisions.desk(
      decisions.point("refund-review", command_codec()),
      drives: invoicer,
      under: fn(_) { Ok(deny_policy()) },
      over: memory.port(),
    )
  let misrouted =
    order_desk_handing(fn(tx, h) {
      decisions.take(refunds, tx, h)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    })
  assert world.in_tx(w, proposing.recommend_once(
      misrouted,
      _,
      key: "order-137",
      proposal: proposal("order-137", reply_and_invoice()),
    ))
    == Error(decisions.HandOverFailed(
      point: "invoice-review",
      reason: "the hand-over was given to the desk of refund-review",
    ))
  // An occurrence already under the delegate key is not this hand-over's.
  let finance = review_desk(True)
  let assert Ok(_) =
    world.in_tx(w, proposing.recommend_once(
      finance,
      _,
      key: "order-138/invoice/1",
      proposal: direct("order-138/invoice/1", IssueInvoice(30)),
    ))
  let routed =
    order_desk_handing(fn(tx, h) {
      assert decisions.hand_over_point(h) == "invoice-review"
      decisions.take(finance, tx, h)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    })
  assert world.in_tx(w, proposing.recommend_once(
      routed,
      _,
      key: "order-138",
      proposal: proposal("order-138", reply_and_invoice()),
    ))
    == Error(decisions.HandOverFailed(
      point: "invoice-review",
      reason: "the key is taken by a record of invoice-review",
    ))
}

/// A refusal of the desk the recall calls is about the delegate's record,
/// and the verb's own refusal speaks about the bundle: only one that says to
/// try again soon passes through as it is.
pub fn a_nested_refusal_is_the_handler_s_failure_test() {
  let refused_with = fn(refusal) {
    let w = world.new()
    let d =
      order_desk(True)
      |> decisions.handing_over(
        hand: fn(tx, h) {
          decisions.take(review_desk(True), tx, h)
          |> result.replace(Nil)
          |> result.map_error(decisions.DeskRefused)
        },
        recall: fn(_, _) { Error(decisions.DeskRefused(refusal)) },
      )
    let _ = recommend(w, d, "order-150", order_77())
    let c = card(w, d, "order-150", ana)
    let assert Error(answer) =
      world.in_tx(
        w,
        decisions.reject_bundle(
          d,
          _,
          c,
          reason: Reason("no", None),
          reasons: [],
        ),
      )
    answer
  }
  list.each(
    [
      decisions.NotAwaiting,
      decisions.UnknownOccurrence,
      decisions.Unreadable("entry recommended at 1"),
      decisions.StoreFailed(store.Conflict("two writers")),
      decisions.ReturnFailed("closed"),
    ],
    fn(refusal) {
      assert refused_with(refusal)
        == decisions.RecallFailed(
          point: "invoice-review",
          reason: decisions.describe(refusal),
        )
    },
  )
  list.each(
    [
      decisions.StoreFailed(store.Contended("lock timeout")),
      decisions.StoreFailed(store.Unavailable("closed")),
    ],
    fn(refusal) {
      assert refused_with(refusal) == refusal
    },
  )
}

/// What makes an occurrence a delegate is its parent, `ParentBundle`,
/// which only `take` records. An application's own occurrence is never
/// one, whatever its trigger kind and whatever occurrence it hangs from:
/// a record an earlier release wrote with the trigger kind `hand_over`
/// still runs its tool and returns nothing.
pub fn an_occurrence_of_the_applications_own_is_never_a_delegate_test() {
  let w = world.new()
  let finance = review_desk(True)
  let own =
    proposing.proposal(
      trigger: Trigger(kind: "hand_over", id: "shift-change-7"),
      about: world.ana,
      context: Manifest(refs: [], renderer: "invoice-1"),
      recommending: Recommendation(
        output: IssueInvoice(30),
        by: Rules("order-model", "1"),
        explanation: RuleFired("order"),
        signals: [],
        reads: vocabulary.no_reads,
      ),
    )
    |> proposing.hanging_from(
      vocabulary.FromOccurrence(proposing.key_of("order-1")),
    )
  let assert Ok(_) =
    world.in_tx(w, proposing.recommend_once(
      finance,
      _,
      key: "shift-change-7",
      proposal: own,
    ))
  let assert Ok(decisions.VerdictStands(judged)) =
    review_by_bo(w, finance, "shift-change-7", vocabulary.Approve)
  let assert Ok(entry.Entry(event: entry.Released(tool:, ..), ..)) =
    list.last(judged.entries)
  assert tool == "invoicer"
  assert world.all(w.db, "invoiced") == ["invoice 30"]
  assert decisions.return_of(judged) == None
  // And an application cannot make a delegate: a proposal cannot hang
  // from a bundle (`HangsFrom` has no bundle; the fixture
  // a_proposal_hanging_from_a_bundle does not compile).
}

/// An item goes only to a delegate point the bundle point declares: an
/// item policy that names another is not publishable, and a judgment that
/// names another is refused.
pub fn an_item_is_handed_only_to_a_declared_delegate_point_test() {
  assert decisions.item_publishable(itemised(), handing_rules(True))
    == Error([policy.UndeclaredDelegate("invoice-review")])
  let declaring = itemised() |> decisions.hands_to("invoice-review")
  assert decisions.item_publishable(declaring, handing_rules(True)) == Ok(Nil)
  assert decisions.delegates(declaring) == ["invoice-review"]
  let w = world.new()
  let d = order_desk(False)
  let _ = recommend(w, d, "order-140", order_77())
  let c = card(w, d, "order-140", ana)
  let judgment =
    decisions.judging(c)
    |> bundle.keep(named("followup"), reason: None)
    |> bundle.hand_over(named("invoice"), to: "legal-review")
  assert world.in_tx(w, decisions.preview(d, _, c, judgment))
    == Error(decisions.BadJudgment(bundle.NotADelegate("legal-review")))
  assert world.in_tx(w, decisions.decide_bundle(d, _, c, judgment))
    == Error(decisions.BadJudgment(bundle.NotADelegate("legal-review")))
  // Nothing was written, and no delegate occurrence exists.
  assert kinds(world.read(w, d, proposing.key_of("order-140")))
    == ["expected", "recommended", "policy_applied", "opened"]
}

/// A recall expires only the delegate of the bundle that recalls. A bundle
/// the policy denies at admission never took its hand-over, and whatever
/// occurrence of the application's own holds that key at the delegate
/// point is left alone.
pub fn a_recall_leaves_an_occurrence_that_is_not_its_delegate_test() {
  let w = world.new()
  let denies_all =
    policies.checked(
      version: 4,
      rules: [When(Always, Deny(Reason("frozen", None)))],
      otherwise: AnyoneHolding("ops"),
    )
  let d = order_desk_under(fn(_) { Ok(denies_all) })
  let finance = review_desk_to(fn() { d })
  // An invoice of the application's own, under the key the hand-over of
  // `order-150` would have had.
  let assert Ok(own) =
    world.in_tx(w, proposing.recommend_once(
      finance,
      _,
      key: "order-150/invoice/1",
      proposal: direct("order-150/invoice/1", IssueInvoice(30)),
    ))
  let assert occurrence.Awaiting(_) = own.status
  let denied = recommend(w, d, "order-150", reply_and_invoice())
  let assert occurrence.Rejected(by: occurrence.ByPolicy(4), ..) = denied.status
  let after = world.read(w, finance, proposing.key_of("order-150/invoice/1"))
  assert after.entries == own.entries
  let assert occurrence.Awaiting(_) = after.status
}

/// A bundle desk whose hand-overs are taken at `invoice-review` and whose
/// delegates return to it; each delegate's id is noted under `taken`.
fn noting_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  order_desk_handing(fn(tx, h) {
    decisions.take(review_desk_to(noting_desk), tx, h)
    |> result.map(fn(taken) {
      world.push(tx, "taken", decisions.key_to_string(taken.id))
    })
    |> result.map_error(decisions.DeskRefused)
  })
}

/// A delegate's key is an occurrence id, and a store bounds an id (255
/// bytes in PostgreSQL). A bundle key near that bound, or a long item
/// name, still hands over: the key is then a digest of what it names, and
/// the return finds its item by it all the same.
pub fn a_delegate_key_is_bounded_whatever_it_names_test() {
  let w = world.new()
  let d = noting_desk()
  let long = string.repeat("o", 250)
  let other = string.repeat("o", 249) <> "x"
  let _ = recommend(w, d, long, reply_and_invoice())
  let _ = recommend(w, d, other, reply_and_invoice())
  let assert [first, second] = world.all(w.db, "taken")
  assert bit_array.byte_size(bit_array.from_string(first)) <= 255
  assert string.starts_with(first, "hand-over:")
  // Two hand-overs never share a key.
  assert first != second
  // A key that fits is kept readable.
  let _ = recommend(w, d, "order-151", reply_and_invoice())
  let assert [_, _, short] = world.all(w.db, "taken")
  assert short == "order-151/invoice/1"
  // The return is matched by the bounded key.
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(w, review_desk_to(noting_desk), first, vocabulary.Approve)
  let back = world.read(w, d, proposing.key_of(long))
  assert kinds(back)
    == ["expected", "recommended", "policy_applied", "returned"]
  wake_bundle(w, d, long)
  assert world.all(w.db, "sent") == ["reply=thanks,invoice=invoice 1200"]
}

/// A bundle desk with no item policy, whose policy denies a total under
/// 500 and otherwise asks the operators.
fn unitemised_strict_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    itemised()
      |> decisions.hands_to("invoice-review")
      |> decisions.valid_for(duration.hours(72)),
    drives: sender,
    under: fn(_) {
      Ok(policies.checked(
        version: 5,
        rules: [
          When(policy.below(total(), 500.0), Deny(Reason("too small", None))),
        ],
        otherwise: AnyoneHolding("ops"),
      ))
    },
    over: memory.port(),
  )
  |> decisions.handing_over(
    hand: fn(tx, h) {
      decisions.take(review_desk_to(unitemised_strict_desk), tx, h)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(_, _) { Ok(Nil) },
  )
}

/// A deny that answered a return sent the bundle back to the operators.
/// Their act on that list is refused until it changes the list or rejects
/// it, on a bundle with no item policy as on any other: an approval of the
/// denied list does not release it.
pub fn an_approval_of_a_list_a_return_left_denied_is_refused_test() {
  let w = world.new()
  let d = unitemised_strict_desk()
  let _ = recommend(w, d, "order-152", order_77())
  let c = card(w, d, "order-152", ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  // Finance cuts the invoice to 100: the total falls under 500.
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk_to(unitemised_strict_desk),
      "order-152/invoice/1",
      Correct(IssueInvoice(100), Reason("goodwill", None)),
    )
  wake_bundle(w, d, "order-152")
  let back = world.read(w, d, proposing.key_of("order-152"))
  assert back.status == occurrence.Awaiting(AnyoneHolding("ops"))
  // Approving the list as it stands would release what the policy denies.
  let again = card(w, d, "order-152", ana)
  assert world.in_tx(w, decisions.preview(d, _, again, decisions.judging(again)))
    == Ok(decisions.WouldBeDenied(Reason("too small", None)))
  let assert Ok(decisions.VerdictRefused(
    refusal: decisions.PolicyDenies(reason: Reason("too small", None)),
    ..,
  )) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      again,
      decisions.judging(again),
    ))
  assert world.all(w.db, "sent") == []
  // Changing the list lifts the deny.
  let fresh = card(w, d, "order-152", ana)
  let assert Ok(decisions.VerdictStands(released)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      fresh,
      decisions.judging(fresh)
        |> bundle.change(
          named("invoice"),
          to: IssueInvoice(600),
          reason: Reason("agreed minimum", None),
        ),
    ))
  let assert occurrence.Released(..) = released.status
  assert world.all(w.db, "sent")
    == ["reply=thanks,invoice=invoice 600,followup=followup 7"]
}

/// A policy that proceeds after five minutes and denies after ten, over a
/// bundle with an item nobody judged. The step that proceeds cannot
/// proceed, so it decides nothing, and the deny after it applies: one
/// wake-up delivered late reaches what two delivered on time reach.
pub fn a_late_wake_up_does_not_stop_at_a_step_that_cannot_proceed_test() {
  let timed =
    policies.checked(
      version: 6,
      rules: [
        When(policy.waited(10), Deny(Reason("too late", None))),
        When(policy.waited(5), Proceed(Never, None)),
      ],
      otherwise: AnyoneHolding("ops"),
    )
  let d = itemised_desk(timed)
  let list =
    order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(400))])
  // Two wake-ups, each on time.
  let on_time = world.new()
  let _ = recommend(on_time, d, "order-153", list)
  world.at(on_time, duration.minutes(5))
  wake_bundle(on_time, d, "order-153")
  let assert occurrence.Awaiting(_) =
    world.read(on_time, d, proposing.key_of("order-153")).status
  world.at(on_time, duration.minutes(10))
  wake_bundle(on_time, d, "order-153")
  let assert occurrence.Rejected(by: occurrence.ByPolicy(6), ..) =
    world.read(on_time, d, proposing.key_of("order-153")).status
  // One wake-up, late.
  let late = world.new()
  let _ = recommend(late, d, "order-153", list)
  world.at(late, duration.minutes(10))
  wake_bundle(late, d, "order-153")
  let assert occurrence.Rejected(by: occurrence.ByPolicy(6), ..) =
    world.read(late, d, proposing.key_of("order-153")).status
  // With nothing pending, the step that proceeds still wins over the deny
  // after it: a late wake-up releases, as one on time would have.
  let routine = world.new()
  let replies = order([#("reply", Reply("thanks"))])
  let waits =
    policies.checked(
      version: 6,
      rules: [
        When(policy.waited(10), Deny(Reason("too late", None))),
        When(policy.waited(5), Proceed(Never, None)),
      ],
      otherwise: AnyoneHolding("ops"),
    )
  let _ = recommend(routine, itemised_desk(waits), "order-154", replies)
  world.at(routine, duration.minutes(10))
  wake_bundle(routine, itemised_desk(waits), "order-154")
  let assert occurrence.Released(..) =
    world.read(routine, itemised_desk(waits), proposing.key_of("order-154")).status
}

/// An ordinary point that issues one invoice: its policy reads the amount
/// and the answer of a credit check it consults after an hour.
fn invoice_desk() -> Desk(Command, Ordinary, Tx) {
  decisions.desk(
    decisions.point("invoice.issue", command_codec())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect)
      |> decisions.fact(amount(), fn(command) {
        case command {
          IssueInvoice(amount) -> int.to_float(amount)
          _ -> 0.0
        }
      })
      |> decisions.answer(credit_ok(), from: "credit.check"),
    drives: invoicer,
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [
          When(
            policy.All([
              policy.known(credit_ok()),
              policy.at_least(amount(), 100.0),
            ]),
            policy.Ask(AnyoneHolding("finance")),
          ),
          When(policy.known(credit_ok()), policy.Ask(AnyoneHolding("audit"))),
          When(policy.waited(60), policy.Consult("credit.check")),
        ],
        otherwise: Several(2, AnyoneHolding("ops")),
      ))
    },
    over: memory.port(),
  )
  |> decisions.consulting(fn(tx, consultation: decisions.Consultation(_)) {
    Ok(world.push(tx, "consulted", show(consultation.recommendation.output)))
  })
}

/// On an ordinary point the policy keeps judging the recommendation as it
/// came, whatever a correction that still waits has made of the output.
/// The consulted point is sent that recommendation, and its answer is read
/// with the facts of the same output, not of the corrected one.
pub fn an_answer_is_read_with_the_output_the_consulted_point_was_sent_test() {
  let w = world.new()
  let d = invoice_desk()
  let assert Ok(_) =
    world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key: "invoice-50",
      proposal: direct("invoice-50", IssueInvoice(50)),
    ))
  // Ana corrects it to 150; a second approval is still needed.
  let assert Ok(c) =
    world.in_tx(w, decisions.open(
      d,
      _,
      occurrence: proposing.key_of("invoice-50"),
      by: ana,
      latest: world.unchanged,
    ))
  let assert Ok(decisions.VerdictStands(corrected)) =
    world.in_tx(w, decisions.decide(
      d,
      _,
      c,
      Correct(IssueInvoice(150), Reason("typo", None)),
    ))
  let assert occurrence.Awaiting(_) = corrected.status
  // After an hour the credit check is consulted, about the invoice of 50.
  world.at(w, duration.hours(1))
  let assert Ok(decisions.Woken(_)) =
    world.in_tx(w, decisions.wake(
      d,
      _,
      occurrence: proposing.key_of("invoice-50"),
    ))
  assert world.all(w.db, "consulted") == ["invoice 50"]
  // Its answer is about that invoice: the rule for 100 or more does not
  // hold for it.
  let assert Ok(answered) =
    world.in_tx(
      w,
      decisions.inform(
        d,
        _,
        occurrence: proposing.key_of("invoice-50"),
        from: "credit.check",
        facts: [fact.set(credit_ok(), True)],
      ),
    )
  assert answered.status == occurrence.Awaiting(AnyoneHolding("audit"))
}

/// A bundle of one item waits for a consulted point while that item is
/// out, and the delegate rejects it. The list keeps the item, since a
/// bundle is never empty, but nothing is left to release: when the
/// consulted point answers, the bundle is rejected whatever the policy
/// says, and the rejected command never reaches the tool.
pub fn a_consulted_answer_does_not_release_what_the_delegates_rejected_test() {
  let w = world.new()
  let consults =
    policies.checked(
      version: 1,
      rules: [
        When(
          policy.Not(policy.known(credit_ok())),
          policy.Consult("credit.check"),
        ),
        When(policy.is(credit_ok(), True), Proceed(Never, None)),
      ],
      otherwise: AnyoneHolding("ops"),
    )
  let d = order_desk_under(fn(_) { Ok(consults) })
  let known =
    recommend(w, d, "order-155", order([#("invoice", IssueInvoice(1200))]))
  assert known.status
    == occurrence.Recommended(consulting: Some("credit.check"))
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk_to(fn() { d }),
      "order-155/invoice/1",
      vocabulary.Reject(Reason("billed already", None)),
    )
  let assert Ok(answered) =
    world.in_tx(
      w,
      decisions.inform(
        d,
        _,
        occurrence: proposing.key_of("order-155"),
        from: "credit.check",
        facts: [fact.set(credit_ok(), True)],
      ),
    )
  let assert occurrence.Rejected(reason:, by: occurrence.ByPolicy(1)) =
    answered.status
  assert reason.category == decisions.every_item_denied
  assert world.all(w.db, "sent") == []
  world.invariants_hold(w, [testing.audit_record(d)])
}

/// The fold accepts no bundle while an item is out, whatever the policy
/// answers. An answer that asks for what the approvals already meet leaves
/// the bundle waiting for its returns, as an answer that proceeds does.
pub fn the_fold_accepts_nothing_while_an_item_is_out_test() {
  let w = world.new()
  let d = order_desk(True)
  let _ = recommend(w, d, "order-156", order_77())
  let c = card(w, d, "order-156", ana)
  // Ana judges the rest while the invoice is out: her approval stands.
  let assert Ok(decisions.VerdictStands(waiting)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c) |> bundle.keep(named("followup"), reason: None),
    ))
  assert waiting.status == occurrence.WaitingForReturns
  assert occurrence.outstanding(waiting) == [#("invoice", "invoice-review")]
  let answer = fn(outcome) {
    occurrence.apply(
      waiting,
      entry.Entry(
        seq: list.length(waiting.entries) + 1,
        at: world.t0(),
        event: entry.PolicyApplied(
          version: 1,
          outcome:,
          sampled: False,
          later: [],
          items: [],
          item_version: None,
          standing: None,
          deny_asks: None,
        ),
      ),
    ).status
  }
  assert answer(Proceed(Never, None)) == occurrence.WaitingForReturns
  // Her approval meets what this answer asks, and the invoice is still out.
  assert answer(policy.Ask(AnyoneHolding("ops")))
    == occurrence.WaitingForReturns
}

/// `handed_over` counts the items ever handed to a delegate point. An item
/// that came back unjudged and that an operator then judged was still
/// handed over.
pub fn an_item_handed_over_stays_counted_after_an_operator_judges_it_test() {
  let w = world.new()
  let d = order_desk(True)
  let known = recommend(w, d, "order-157", order_77())
  assert occurrence.judgment_counts(known).handed_over == 1
  // Nobody judges the invoice at finance: it comes back unjudged.
  world.at(w, duration.hours(25))
  let assert Ok(_) =
    world.in_tx(w, decisions.wake(
      review_desk(True),
      _,
      occurrence: proposing.key_of("order-157/invoice/1"),
    ))
  wake_bundle(w, d, "order-157")
  assert occurrence.judgment_counts(world.read(
      w,
      d,
      proposing.key_of("order-157"),
    )).handed_over
    == 1
  // An operator judges it on the bundle.
  let c = card(w, d, "order-157", ana)
  let assert Ok(decisions.VerdictStands(released)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("invoice"), reason: None)
        |> bundle.keep(named("followup"), reason: None),
    ))
  let assert occurrence.Released(..) = released.status
  let counts = occurrence.judgment_counts(released)
  assert counts.handed_over == 1
  assert counts.approved_by_person == 2
  assert counts.pending == 0
}

pub fn a_delegate_keeps_what_the_bundles_model_received_test() {
  // The reads and the explanation are what the model had when it proposed
  // the item, so the delegate occurrence carries them whole (ADR 0079).
  let w = world.new()
  let d = order_desk(False)
  let reads = [
    vocabulary.Ref("contract", "ana", "3"),
    vocabulary.Ref("ledger", "ana", "7"),
  ]
  let explanation =
    vocabulary.Cascaded(
      first: vocabulary.Abstention(
        reads: held.reads([vocabulary.Ref("price_list", "2026", "1")]),
        reason: "no rule for an invoice",
      ),
      rest: [],
      answer: RuleFired("order"),
    )
  let assert Ok(_) =
    world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key: "order-150",
      proposal: proposing.proposal(
        trigger: Trigger(kind: "message", id: "order-150"),
        about: world.ana,
        context: Manifest(refs: [], renderer: "order-1"),
        recommending: Recommendation(
          output: order_77(),
          by: Rules("order-model", "1"),
          explanation:,
          signals: [],
          reads: held.reads(reads),
        ),
      ),
    ))
  let c = card(w, d, "order-150", ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let handed =
    world.read(w, review_desk(False), proposing.key_of("order-150/invoice/1"))
  assert handed.recommendation.output == IssueInvoice(1200)
  assert handed.recommendation.reads == held.reads(reads)
  assert handed.recommendation.explanation == explanation
  assert handed.recommendation.signals == []

  // The bundle's model made those reads once: the bundle point's tally
  // counts each once, and the delegate point's counts none, so the two
  // added together count each read once.
  let bundle_example =
    exported(w, world.read(w, d, proposing.key_of("order-150")))
  let assert Ok(delegate_example) =
    learning.example(handed, as_of: memory.now(w.db), from: archive())
  assert list.map(learning.read_tally([bundle_example]), fn(pair) {
      #(pair.0, learning.times(pair.1), { pair.1 }.examples)
    })
    == [#("price_list", 1, 1), #("contract", 1, 1), #("ledger", 1, 1)]
  assert learning.read_tally([delegate_example]) == []

  // What the delegate's validator opened beyond the card is not tallied
  // either: a widened delegate example counts nothing (ADR 0086).
  let assert Ok(_) =
    world.in_tx(w, fn(tx) {
      use c <- result.try(decisions.open(
        review_desk(False),
        tx,
        occurrence: proposing.key_of("order-150/invoice/1"),
        by: bo,
        latest: world.unchanged,
      ))
      decisions.expand(
        review_desk(False),
        tx,
        c,
        read: "tax_table",
        result: vocabulary.Ref("tax_table", "2026", "1"),
      )
    })
  let reread =
    world.read(w, review_desk(False), proposing.key_of("order-150/invoice/1"))
  let assert Ok(widened) =
    learning.example(reread, as_of: memory.now(w.db), from: archive())
    |> result.map(learning.widened)
  assert list.any(learning.reads(widened), fn(pair) {
    { pair.0 }.kind == "tax_table"
  })
  assert learning.read_tally([widened]) == []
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
        Ok(Recommendation(
          output:,
          by: Rules("candidate", "2"),
          explanation: RuleFired("candidate"),
          signals: [],
          reads: vocabulary.no_reads,
        ))
      Error(Nil) ->
        Error(model.failure(model.Declined("no list for " <> ref.id)))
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
  let assert Ok(decisions.VerdictStands(judged)) =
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
  let assert Ok(decisions.VerdictStands(kept)) =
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
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk(False),
      "order-133/invoice/1",
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    )
  wake_bundle(w, d, "order-133")
  let escalated = world.read(w, d, proposing.key_of("order-133"))
  let assert occurrence.Released(..) = escalated.status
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
  // Nor does the list: nobody judged it, so it is neither as proposed nor
  // modified, for the recommendation and for the candidate alike.
  let list_counts = fn(tally: learning.BundleTally) {
    #(tally.as_proposed, tally.modified, tally.unchecked)
  }
  assert list_counts(recorded) == #(0, 0, 1)
  assert list_counts(replayed.tally) == #(0, 0, 1)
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
  let assert Ok(decisions.VerdictStands(kept)) =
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

/// A bundle desk whose policy releases every list and samples it for the
/// auditors' review.
fn sampled_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    point() |> decisions.reviewed_by("auditors"),
    drives: silent_sender,
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [When(Always, Proceed(policy.PerCent(100), None))],
        otherwise: AnyoneHolding("nobody"),
      ))
    },
    over: memory.port(),
  )
}

/// A list the policy released and sampled, and a reviewer corrected
/// afterwards, taking the follow-up out.
fn reviewed_order(w: World) -> Occurrence(Bundle(Command)) {
  let sampled = sampled_desk()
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
  let assert Ok(decisions.VerdictStands(_)) =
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
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk(True),
      "order-136/invoice/1",
      Correct(IssueInvoice(1150), Reason("contract discount", None)),
    )
  let text =
    document(exported(w, world.read(w, d, proposing.key_of("order-136"))))
  let string_at = fn(path) { decode.at(path, decode.string) }
  assert json.parse(text, string_at(["format"])) == Ok("decision-example.v2")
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
  // The reasons people gave on the bundle. Finance's reason is written
  // once, with its return.
  assert list_at(text, "item_reasons", {
      use who <- decode.then(string_at(["by"]))
      use item <- decode.then(string_at(["item"]))
      use category <- decode.then(string_at(["reason", "category"]))
      decode.success(#(who, item, category))
    })
    == [#("ana", "followup", "already booked")]
  // The item policy's hand-over is its pre-judgment, written once: no
  // person handed an item over.
  assert list_at(text, "hand_overs", decode.dynamic) == []
  // How the item came back, and from whom.
  assert list_at(text, "returns", {
      use item <- decode.then(string_at(["item"]))
      use point <- decode.then(string_at(["point"]))
      use who <- decode.then(string_at(["by", "t"]))
      use subject <- decode.then(string_at(["by", "subject"]))
      use result <- decode.then(string_at(["result", "t"]))
      use category <- decode.then(string_at(["result", "reason", "category"]))
      decode.success(#(item, point, who, subject, result, category))
    })
    == [
      #(
        "invoice",
        "invoice-review",
        "person",
        "bo",
        "corrected",
        "contract discount",
      ),
    ]
  // What finance corrected the invoice to, as the point's codec writes a
  // command: the supervision a pipeline learns the correction from.
  assert list_at(
      text,
      "returns",
      decode.at(["result", "command"], {
        use raw <- decode.then(value.decoder())
        case codec.decode(wire.blueprint(command_codec()), raw) {
          Ok(command) -> decode.success(command)
          Error(_) -> decode.failure(IssueInvoice(0), "a command")
        }
      }),
    )
    == [IssueInvoice(1150)]
}

/// The members of every `decision-example.v2` document.
const members = [
  "format", "occurrence", "point", "as_of", "renderer", "prompt", "context",
  "reads", "recommendation", "policy_version", "expansions", "notes", "verdicts",
  "assessments", "final", "item_policy_version", "pre_judgments", "items",
  "item_reasons", "hand_overs", "returns",
]

fn member_names(text: String) -> List(String) {
  let assert Ok(object) =
    json.parse(text, decode.dict(decode.string, decode.dynamic))
  list.sort(dict.keys(object), string.compare)
}

pub fn a_list_judged_whole_has_every_member_and_says_no_item_policy_test() {
  let w = world.new()
  let asks =
    desk_under(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ = recommend(w, asks, "order-137", order([#("reply", Reply("thanks"))]))
  let c = card(w, asks, "order-137", ana)
  let assert Ok(decisions.VerdictStands(approved)) =
    world.in_tx(w, decisions.decide_bundle(asks, _, c, decisions.judging(c)))
  let text = document(exported(w, approved))
  assert member_names(text) == list.sort(members, string.compare)
  // No item policy pre-judged the list, and there is nothing to say about
  // an item: the version is null and the lists are empty, not missing.
  assert json.parse(
      text,
      decode.at(["item_policy_version"], decode.optional(decode.int)),
    )
    == Ok(None)
  assert list.map(
      ["pre_judgments", "items", "item_reasons", "hand_overs", "returns"],
      fn(name) { list_at(text, name, decode.dynamic) },
    )
    == [[], [], [], [], []]
  // A verdict that names an item: its reason is written, and the item
  // states hold that item only, since the verdict judged the others with
  // the whole list.
  let text = document(exported(w, corrected_order(w)))
  assert member_names(text) == list.sort(members, string.compare)
  assert list_at(text, "items", decode.at(["item"], decode.string))
    == ["followup"]
  assert list_at(text, "item_reasons", decode.at(["item"], decode.string))
    == ["followup"]
  // An item policy that pre-judged the list says so, whatever it answered.
  let routine =
    recommend(
      w,
      itemised_desk(bundle_rules()),
      "order-142",
      order([#("reply", Reply("thanks"))]),
    )
  let text = document(exported(w, routine))
  assert json.parse(text, decode.at(["item_policy_version"], decode.int))
    == Ok(7)
}

// -- Review of item-level learning ------------------------------------------------------

/// Who judges at the delegate point of `plain_order_desk`.
type Finance {
  /// The people of finance.
  Asked
  /// The point's own policy, which approves with no person.
  Approving
  /// The point's own policy, which denies with no person.
  Denying
}

const no_invoices = Reason(category: "no invoices today", note: None)

/// A bundle point with no item policy that hands invoices to
/// `invoice-review` and proceeds once an item was handed over.
fn plain_order_desk(finance: Finance) -> Desk(Bundle(Command), Bundled, Tx) {
  plain_order_desk_after(finance, 1.0)
}

/// The same point, proceeding once `hand_overs` items were handed over.
fn plain_order_desk_after(
  finance: Finance,
  hand_overs: Float,
) -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    point()
      |> decisions.hands_to("invoice-review")
      |> decisions.valid_for(duration.hours(72)),
    drives: silent_sender,
    under: fn(_) {
      Ok(policies.checked(
        version: 3,
        rules: [
          When(
            policy.at_least(fact.handed_over(), hand_overs),
            Proceed(Never, None),
          ),
        ],
        otherwise: AnyoneHolding("ops"),
      ))
    },
    over: memory.port(),
  )
  |> decisions.handing_over(
    hand: fn(tx, h) {
      decisions.take(plain_review_desk_after(finance, hand_overs), tx, h)
      |> result.map(fn(_) { Nil })
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, r) {
      decisions.recall(plain_review_desk_after(finance, hand_overs), tx, r)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

fn plain_review_desk(finance: Finance) -> Desk(Command, Ordinary, Tx) {
  plain_review_desk_after(finance, 1.0)
}

fn plain_review_desk_after(
  finance: Finance,
  hand_overs: Float,
) -> Desk(Command, Ordinary, Tx) {
  decisions.desk(
    review_point(),
    drives: invoicer,
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: case finance {
          Asked -> []
          Approving -> [When(Always, Proceed(Never, None))]
          Denying -> [When(Always, Deny(no_invoices))]
        },
        otherwise: AnyoneHolding("finance"),
      ))
    },
    over: memory.port(),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(plain_order_desk_after(finance, hand_overs), tx, sent)
    |> result.map(fn(_) { Nil })
    |> result.map_error(decisions.DeskRefused)
  })
}

/// An operator hands the invoice of `key` to finance and judges what
/// `judge` names, on a bundle with no item policy; the bundle is released
/// at the wake-up the return makes due, with no verdict on the list.
fn handed_plain_order(
  w: World,
  finance: Finance,
  key: String,
  judge: fn(bundle.Judgment(Command)) -> bundle.Judgment(Command),
) -> Occurrence(Bundle(Command)) {
  let d = plain_order_desk(finance)
  let _ = recommend(w, d, key, order_77())
  let c = card(w, d, key, ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> judge
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  case finance {
    Approving | Denying -> Nil
    Asked -> {
      let assert Ok(decisions.VerdictStands(_)) =
        review_by_bo(
          w,
          plain_review_desk(finance),
          key <> "/invoice/1",
          vocabulary.Approve,
        )
      Nil
    }
  }
  wake_bundle(w, d, key)
  let released = world.read(w, d, proposing.key_of(key))
  let assert occurrence.Released(..) = released.status
  assert occurrence.verdicts(released) == []
  released
}

pub fn an_act_that_only_hands_over_judges_the_items_it_names_test() {
  let w = world.new()
  let released =
    handed_plain_order(w, Asked, "order-140", bundle.keep(
      _,
      named("followup"),
      reason: None,
    ))
  let assert [#(_, tally)] = learning.bundle_tally([released])
  // The follow-up the operator kept and the invoice finance approved are
  // judged; the reply nobody named is not. A person judged part of the
  // list, so it counts as proposed.
  assert #(tally.items_proposed, tally.kept, tally.unverified) == #(2, 2, 1)
  assert #(tally.as_proposed, tally.modified, tally.unchecked) == #(1, 0, 0)
}

pub fn a_list_only_policies_let_through_is_unchecked_test() {
  let w = world.new()
  // The operator hands the invoice over and names nothing else, and the
  // delegate point's own policy approves it: no person judged an item.
  let released =
    handed_plain_order(w, Approving, "order-141", fn(judgment) { judgment })
  let assert [#(_, tally)] = learning.bundle_tally([released])
  assert #(tally.as_proposed, tally.modified, tally.unchecked) == #(0, 0, 1)
  assert #(tally.items_proposed, tally.unverified) == #(0, 3)
}

pub fn a_delegate_points_own_policy_is_not_exported_as_a_person_test() {
  let w = world.new()
  // The operator hands the invoice over, and the delegate point's own
  // policy denies it with no person.
  let released =
    handed_plain_order(w, Denying, "order-143", fn(judgment) { judgment })
  let text = document(exported(w, released))
  let string_at = fn(path) { decode.at(path, decode.string) }
  // The hand-over is the operator's.
  assert list_at(text, "hand_overs", {
      use item <- decode.then(string_at(["item"]))
      use point <- decode.then(string_at(["point"]))
      use who <- decode.then(string_at(["by"]))
      decode.success(#(item, point, who))
    })
    == [#("invoice", "invoice-review", "ana")]
  // The return is the point's: no person is named, and the policy's
  // reason is written once, here and not among the reasons people gave.
  assert list_at(text, "returns", {
      use item <- decode.then(string_at(["item"]))
      use who <- decode.then(string_at(["by", "t"]))
      use point <- decode.then(string_at(["by", "point"]))
      use result <- decode.then(string_at(["result", "t"]))
      use category <- decode.then(string_at(["result", "reason", "category"]))
      decode.success(#(item, who, point, result, category))
    })
    == [
      #("invoice", "point", "invoice-review", "rejected", "no invoices today"),
    ]
  assert list_at(text, "item_reasons", decode.dynamic) == []
  assert list_at(text, "items", {
      use item <- decode.then(string_at(["item"]))
      use state <- decode.then(string_at(["state", "t"]))
      use who <- decode.then(string_at(["state", "by", "t"]))
      decode.success(#(item, state, who))
    })
    == [#("invoice", "by_delegate", "point")]
}

pub fn a_bundle_with_only_a_hand_over_exports_the_same_members_test() {
  let w = world.new()
  // Nothing but a hand-over is on the record: no item policy, no reason,
  // no verdict, and the item still out.
  let d = plain_order_desk(Asked)
  let _ = recommend(w, d, "order-144", order_77())
  let c = card(w, d, "order-144", ana)
  let assert Ok(decisions.VerdictStands(handed)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  assert handed.status == occurrence.WaitingForReturns
  let text = document(exported(w, handed))
  assert member_names(text) == list.sort(members, string.compare)
  assert list_at(text, "hand_overs", decode.at(["item"], decode.string))
    == ["invoice"]
  assert list_at(text, "items", decode.at(["state", "t"], decode.string))
    == ["out"]
  assert list.map(["pre_judgments", "item_reasons", "returns"], fn(name) {
      list_at(text, name, decode.dynamic)
    })
    == [[], [], []]
  // Once the item returns, the document has the same members.
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      plain_review_desk(Asked),
      "order-144/invoice/1",
      vocabulary.Approve,
    )
  assert member_names(
      document(exported(w, world.read(w, d, proposing.key_of("order-144")))),
    )
    == list.sort(members, string.compare)
}

pub fn an_item_a_person_added_stays_added_when_a_policy_judged_it_since_test() {
  let w = world.new()
  // The operator adds a credit note and hands the invoice over; then hands
  // the credit note over too. The delegate point's own policy approves
  // both, so where the credit note stands no longer names a person.
  let d = plain_order_desk_after(Approving, 2.0)
  let _ = recommend(w, d, "order-146", order_77())
  let c = card(w, d, "order-146", ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.add(
          named("credit"),
          IssueInvoice(-50),
          after: Some(named("invoice")),
          reason: Reason("owed from May", None),
        )
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  wake_bundle(w, d, "order-146")
  let c = card(w, d, "order-146", ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.hand_over(named("credit"), to: "invoice-review"),
    ))
  wake_bundle(w, d, "order-146")
  let released = world.read(w, d, proposing.key_of("order-146"))
  let assert occurrence.Released(..) = released.status
  assert occurrence.verdicts(released) == []
  let assert Ok(occurrence.ByDelegate(by: None, ..)) =
    list.key_find(occurrence.item_states(released), "credit")
  // The recommendation lacked the credit note and a person added it: it
  // counts as added, and its list as one a person judged.
  let assert [#(_, tally)] = learning.bundle_tally([released])
  assert tally.added == 1
  assert #(tally.as_proposed, tally.modified, tally.unchecked) == #(0, 1, 0)
  // The one item a person judged is one the recommender did not propose.
  assert learning.bundle_recall(tally) == Ok(0.0)
}

pub fn an_extra_item_counts_against_a_candidate_where_the_whole_list_was_judged_test() {
  let w = world.new()
  let extra = fn(known: Occurrence(Bundle(Command)), list) {
    let assert [ref, ..] = known.context.refs
    learning.bundle_replay([exported(w, known)], answering([#(ref.id, list)])).tally
  }
  // No item policy: the operator's verdict judged the list whole, and left
  // the reply and the invoice. A refund nobody saw is not in the list a
  // person judged complete, so it counts against the candidate.
  let whole =
    extra(
      corrected_order(w),
      order([
        #("reply", Reply("thanks")),
        #("invoice", IssueInvoice(10)),
        #("refund", Refund(80)),
      ]),
    )
  assert #(whole.items_proposed, whole.kept, whole.removed, whole.unverified)
    == #(3, 2, 1, 0)
  assert learning.bundle_precision(whole) == Ok(2.0 /. 3.0)
  // An item policy pre-judged the list and the operator judged the refund
  // alone: nobody judged the list whole, so a follow-up nobody saw is
  // unverified, like the reply nobody judged.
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
      "order-147",
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  let c = card(w, asks, "order-147", ana)
  let assert Ok(decisions.VerdictStands(kept)) =
    world.in_tx(w, decisions.decide_bundle(
      asks,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("refund"), reason: Some(Reason("ticket", None))),
    ))
  let named_only =
    extra(
      kept,
      order([
        #("reply", Reply("thanks")),
        #("refund", Refund(80)),
        #("followup", ScheduleFollowup(7)),
      ]),
    )
  assert #(
      named_only.items_proposed,
      named_only.kept,
      named_only.removed,
      named_only.unverified,
    )
    == #(1, 1, 0, 2)
  assert learning.bundle_precision(named_only) == Ok(1.0)
  // A review judges the list whole, pre-judged or not.
  let reviewed =
    extra(
      reviewed_order(w),
      order([#("reply", Reply("thanks")), #("refund", Refund(80))]),
    )
  assert #(reviewed.items_proposed, reviewed.kept, reviewed.removed)
    == #(2, 1, 1)
}

pub fn a_candidate_item_in_another_place_is_moved_test() {
  let w = world.new()
  let asks =
    desk_under(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ = recommend(w, asks, "order-148", order_77())
  let c = card(w, asks, "order-148", ana)
  let assert Ok(decisions.VerdictStands(approved)) =
    world.in_tx(w, decisions.decide_bundle(asks, _, c, decisions.judging(c)))
  // The candidate puts the follow-up first and proposes another invoice
  // amount: every item's slot is right, one command is not, and one item
  // is out of place.
  let replayed =
    learning.bundle_replay(
      [exported(w, approved)],
      answering([
        #(
          "order-148",
          order([
            #("followup", ScheduleFollowup(7)),
            #("reply", Reply("thanks")),
            #("invoice", IssueInvoice(1000)),
          ]),
        ),
      ]),
    ).tally
  assert #(replayed.items_proposed, replayed.kept, replayed.corrected)
    == #(3, 2, 1)
  assert #(replayed.moved, replayed.removed, replayed.added) == #(1, 0, 0)
  assert #(replayed.as_proposed, replayed.modified) == #(0, 1)
  assert learning.bundle_precision(replayed) == Ok(2.0 /. 3.0)
  assert learning.bundle_recall(replayed) == Ok(1.0)
  // The same order of items on a list nobody judged moves nothing.
  let routine =
    recommend(
      w,
      itemised_desk(bundle_rules()),
      "order-149",
      order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))]),
    )
  let unjudged =
    learning.bundle_replay(
      [exported(w, routine)],
      answering([
        #(
          "order-149",
          order([
            #("followup", ScheduleFollowup(7)),
            #("reply", Reply("thanks")),
          ]),
        ),
      ]),
    ).tally
  assert #(unjudged.moved, unjudged.unverified, unjudged.unchecked)
    == #(0, 2, 1)
}

// -- The surface an act came through (ADR 0081) -----------------------------------------

const agent = "mcp:claude-desktop"

/// The surface of each entry of `kind`, by name, in record order.
fn surfaces(known: Occurrence(o), kind: String) -> List(option.Option(String)) {
  list.filter_map(known.entries, fn(e) {
    case entry.kind(e.event) == kind, e.event {
      True, entry.Decided(surface:, ..)
      | True, entry.Reviewed(surface:, ..)
      | True, entry.VerdictRefused(surface:, ..)
      | True, entry.HandedOver(surface:, ..)
      -> Ok(option.map(surface, vocabulary.surface_name))
      _, _ -> Error(Nil)
    }
  })
}

/// A bundle verdict keeps the card's surface on its `decided` entry, and a
/// preview through that card writes nothing.
pub fn a_bundle_verdict_keeps_its_surface_test() {
  let w = world.new()
  let asks =
    desk_under(policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("ops"),
    ))
  let _ = recommend(w, asks, "order-160", order([#("reply", Reply("thanks"))]))
  let c = card(w, asks, "order-160", ana) |> decisions.through(agent)
  let before = world.read(w, asks, proposing.key_of("order-160"))
  let assert Ok(decisions.WouldRelease(..)) =
    world.in_tx(w, decisions.preview(asks, _, c, decisions.judging(c)))
  assert world.read(w, asks, proposing.key_of("order-160")) == before
  let assert Ok(decisions.VerdictStands(approved)) =
    world.in_tx(w, decisions.decide_bundle(asks, _, c, decisions.judging(c)))
  assert surfaces(approved, "decided") == [Some(agent)]
}

/// A verdict the policy denies keeps its surface on the `verdict_refused`
/// entry, beside the version that denied it. The same refusal recorded
/// again through another surface appends nothing.
pub fn a_denied_verdict_keeps_its_surface_test() {
  let w = world.new()
  let d = desk_under(deny_policy())
  let shown =
    order([#("reply", Reply("thanks")), #("invoice", IssueInvoice(1200))])
  let _ = recommend(w, d, "order-161", shown)
  let c = card(w, d, "order-161", ana)
  let with_refund = fn(c) {
    bundle.whole(
      decisions.judging(c),
      final: order([
        #("reply", Reply("thanks")),
        #("invoice", IssueInvoice(1200)),
        #("refund", Refund(80)),
      ]),
      reasons: [#(named("refund"), Reason("customer overpaid", None))],
    )
  }
  let refuse = fn(c) {
    let assert Ok(decisions.VerdictRefused(occurrence: kept, ..)) =
      world.in_tx(w, decisions.decide_bundle(d, _, c, with_refund(c)))
    kept
  }
  let kept = refuse(decisions.through(c, agent))
  assert surfaces(kept, "verdict_refused") == [Some(agent)]
  let assert [Some(1)] =
    list.filter_map(kept.entries, fn(e) {
      case e.event {
        entry.VerdictRefused(denied_by:, ..) -> Ok(denied_by)
        _ -> Error(Nil)
      }
    })
  // The same verdict, refused again for the same reason: one refusal, with
  // the surface it was first given through.
  let again = refuse(decisions.through(c, "desk"))
  assert surfaces(again, "verdict_refused") == [Some(agent)]
}

/// An approval of a list a return left denied is refused by the re-ask
/// (`occurrence.sent_back_to`), and that refusal keeps the surface too.
pub fn an_approval_a_return_left_denied_keeps_its_surface_test() {
  let w = world.new()
  let d = unitemised_strict_desk()
  let _ = recommend(w, d, "order-162", order_77())
  let c = card(w, d, "order-162", ana)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let assert Ok(decisions.VerdictStands(_)) =
    review_by_bo(
      w,
      review_desk_to(unitemised_strict_desk),
      "order-162/invoice/1",
      Correct(IssueInvoice(100), Reason("goodwill", None)),
    )
  wake_bundle(w, d, "order-162")
  let again = card(w, d, "order-162", ana) |> decisions.through(agent)
  let assert Ok(decisions.VerdictRefused(occurrence: kept, ..)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      again,
      decisions.judging(again),
    ))
  assert surfaces(kept, "verdict_refused") == [Some(agent)]
}

/// An operator's agent hands an item over through a card: the `handed_over`
/// entry keeps the surface. The delegate's verdict keeps its own, on the
/// delegate occurrence, and the same act sent again through another
/// surface stands with the first.
pub fn a_hand_over_and_the_delegates_verdict_keep_their_surfaces_test() {
  let w = world.new()
  let d = order_desk(False)
  let _ = recommend(w, d, "order-163", order_77())
  let c = card(w, d, "order-163", ana)
  let judgment = fn(c) {
    decisions.judging(c)
    |> bundle.keep(named("followup"), reason: None)
    |> bundle.hand_over(named("invoice"), to: "invoice-review")
  }
  let through_agent = decisions.through(c, agent)
  let before = world.read(w, d, proposing.key_of("order-163"))
  let assert Ok(decisions.WouldWaitForReturns) =
    world.in_tx(w, decisions.preview(
      d,
      _,
      through_agent,
      judgment(through_agent),
    ))
  assert world.read(w, d, proposing.key_of("order-163")) == before
  let assert Ok(decisions.VerdictStands(handed)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      through_agent,
      judgment(through_agent),
    ))
  assert surfaces(handed, "handed_over") == [Some(agent)]
  // Sent again from the desk screen: the same act, which stands.
  let at_desk = decisions.through(c, "desk")
  let assert Ok(decisions.VerdictStands(again)) =
    world.in_tx(w, decisions.decide_bundle(d, _, at_desk, judgment(at_desk)))
  assert again.entries == handed.entries
  // Finance judges at its own desk screen.
  let review =
    open_review(w, False, "order-163/invoice/1") |> decisions.through("desk")
  let assert Ok(decisions.VerdictStands(judged)) =
    world.in_tx(w, decisions.decide(review_desk(False), _, review, Approve))
  assert surfaces(judged, "decided") == [Some("desk")]
  // The bundle's `returned` entry names who judged and repeats no surface.
  let returned = world.read(w, d, proposing.key_of("order-163"))
  assert surfaces(returned, "handed_over") == [Some(agent)]
  assert kinds(returned)
    == [
      "expected",
      "recommended",
      "policy_applied",
      "opened",
      "handed_over",
      "returned",
    ]
}

/// A bundle review keeps the card's surface on its `reviewed` entry.
pub fn a_bundle_review_keeps_its_surface_test() {
  let w = world.new()
  let sampled = sampled_desk()
  let _ =
    recommend(
      w,
      sampled,
      "order-164",
      order([#("reply", Reply("thanks")), #("followup", ScheduleFollowup(7))]),
    )
  let assert Ok(reviewed) =
    world.in_tx(
      w,
      decisions.review_bundle(
        sampled,
        _,
        card(w, sampled, "order-164", rhea) |> decisions.through(agent),
        final: order([#("reply", Reply("thanks"))]),
        reasons: [#(named("followup"), Reason("already booked", None))],
      ),
    )
  assert surfaces(reviewed, "reviewed") == [Some(agent)]
}

/// The member names of each element of the export's list `name`.
fn element_members(text: String, name: String) -> List(List(String)) {
  list_at(text, name, decode.dict(decode.string, decode.dynamic))
  |> list.map(fn(object) { list.sort(dict.keys(object), string.compare) })
}

fn surfaces_at(text: String, name: String) -> List(option.Option(String)) {
  list_at(text, name, decode.at(["surface"], decode.optional(decode.string)))
}

/// Every exported verdict, review and person hand-over has a `surface`
/// member: the surface the act came through, or null. A member that is
/// always there needs no reader to tell "none" from "not written".
pub fn the_export_always_names_the_surface_test() {
  let w = world.new()
  let d = order_desk(False)
  // Ana's agent hands the invoice over and keeps the follow-up; finance
  // approves at a card that names no surface.
  let _ = recommend(w, d, "order-165", order_77())
  let c = card(w, d, "order-165", ana) |> decisions.through(agent)
  let assert Ok(decisions.VerdictStands(_)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      c,
      decisions.judging(c)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  let assert Ok(decisions.VerdictStands(judged)) =
    review_by_bo(w, review_desk(False), "order-165/invoice/1", Approve)
  let text =
    document(exported(w, world.read(w, d, proposing.key_of("order-165"))))
  assert member_names(text) == list.sort(members, string.compare)
  assert element_members(text, "hand_overs")
    == [["by", "item", "point", "surface"]]
  assert surfaces_at(text, "hand_overs") == [Some(agent)]
  // The delegate's verdict, on the delegate occurrence, given with none.
  let assert Ok(example) =
    learning.example(judged, as_of: memory.now(w.db), from: archive())
  let assert Ok(finance) = learning.example_to_json(example, command_codec())
  assert element_members(finance, "verdicts") == [["by", "surface", "verdict"]]
  assert surfaces_at(finance, "verdicts") == [None]
  // A hand-over given with none, and a review through the agent.
  let _ = recommend(w, d, "order-166", order_77())
  let plain = card(w, d, "order-166", ana)
  let assert Ok(decisions.VerdictStands(handed)) =
    world.in_tx(w, decisions.decide_bundle(
      d,
      _,
      plain,
      decisions.judging(plain)
        |> bundle.keep(named("followup"), reason: None)
        |> bundle.hand_over(named("invoice"), to: "invoice-review"),
    ))
  assert surfaces_at(document(exported(w, handed)), "hand_overs") == [None]
  let sampled = sampled_desk()
  let _ =
    recommend(w, sampled, "order-167", order([#("reply", Reply("thanks"))]))
  let assert Ok(reviewed) =
    world.in_tx(
      w,
      decisions.review_bundle(
        sampled,
        _,
        card(w, sampled, "order-167", rhea) |> decisions.through(agent),
        final: order([#("reply", Reply("thanks"))]),
        reasons: [],
      ),
    )
  let text = document(exported(w, reviewed))
  assert element_members(text, "verdicts") == [["by", "surface", "verdict"]]
  assert surfaces_at(text, "verdicts") == [Some(agent)]
}

// -- What people let through, when a policy changed the list -----------------------

/// An order whose model read the balance, on a desk that releases every
/// list and samples it for review, with the item policy of `item_rules`.
fn reviewed_after_release(
  w: World,
  key: String,
  list: Bundle(Command),
  review: Bool,
) -> learning.Example(Bundle(Command)) {
  let d =
    itemised_desk(policies.checked(
      version: 1,
      rules: [When(Always, Proceed(policy.PerCent(100), None))],
      otherwise: AnyoneHolding("ops"),
    ))
  let assert Ok(released) =
    world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key:,
      proposal: proposing.proposal(
        trigger: Trigger(kind: "message", id: key),
        about: world.ana,
        context: Manifest(refs: [], renderer: "order-1"),
        recommending: Recommendation(
          output: list,
          by: Rules("order-model", "1"),
          explanation: RuleFired("order"),
          signals: [],
          reads: held.reads([vocabulary.Ref("balance", key, "1")]),
        ),
      ),
    ))
  let assert occurrence.Released(final:, ..) = released.status
  let known = case review {
    False -> released
    True -> {
      // The reviewer gives back the list as released: an approval.
      let assert Ok(reviewed) =
        world.in_tx(
          w,
          decisions.review_bundle(
            d,
            _,
            card(w, d, key, rhea),
            final:,
            reasons: [],
          ),
        )
      reviewed
    }
  }
  exported(w, known)
}

/// The item policy took the refund out of the recommended list, and a
/// reviewer approved the list as released. What people let through is the
/// list without the refund, which is not what the model recommended, so the
/// model's read counts as made for a corrected recommendation. An approval of
/// a list no policy changed still agrees, and a list no person judged is
/// still unjudged.
pub fn an_approval_of_a_list_a_policy_changed_is_not_agreement_test() {
  let w = world.new()
  let tally = fn(example) {
    let assert [#("balance", tally)] = learning.read_tally([example])
    #(tally.agreed, tally.corrected, tally.unjudged)
  }
  let with_refund =
    order([#("reply", Reply("thanks")), #("refund", Refund(80))])
  let plain = order([#("reply", Reply("thanks"))])
  assert tally(reviewed_after_release(w, "order-170", with_refund, True))
    == #(0, 1, 0)
  assert tally(reviewed_after_release(w, "order-171", plain, True))
    == #(1, 0, 0)
  assert tally(reviewed_after_release(w, "order-172", with_refund, False))
    == #(0, 0, 1)
}

/// A hand-over's key belongs to the library: the expectation verbs refuse
/// the key of a delegate occurrence (`ReservedParent`), and a hand-over
/// whose key an application expected first is refused (`KeyTaken`), so
/// no delegate begins on an expectation that could end without returning
/// to its bundle.
pub fn a_hand_over_key_is_not_the_application_s_to_expect_test() {
  let w = world.new()
  let finance = review_desk(True)
  let d =
    order_desk_handing(fn(tx, h) {
      decisions.take(finance, tx, h)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    })
  let _ = recommend(w, d, "order-136", reply_and_invoice())
  let key = "order-136/invoice/1"
  let reserved =
    Error(decisions.ReservedParent(bundle: proposing.key_of("order-136")))
  let expectation =
    decisions.expectation(
      trigger: vocabulary.Trigger("app", key),
      about: world.clinica,
      recommend_by: decisions.Within(duration.hours(1)),
      tries: proposing.tries(20),
    )
  assert world.in_tx(w, decisions.expect(
      finance,
      _,
      key: proposing.key_of(key),
      expectation:,
    ))
    == reserved
  assert world.in_tx(w, decisions.attempt(
      finance,
      _,
      key: proposing.key_of(key),
    ))
    == reserved
  assert world.in_tx(w, decisions.abandon(
      finance,
      _,
      key: proposing.key_of(key),
      reason: "mine",
    ))
    == reserved
  // Expected before its hand-over, the key is refused to the hand-over.
  let early = "order-140/invoice/1"
  let assert Ok(_) =
    world.in_tx(w, decisions.expect(
      finance,
      _,
      key: proposing.key_of(early),
      expectation: decisions.expectation(
        trigger: vocabulary.Trigger("app", early),
        about: world.clinica,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: proposing.tries(20),
      ),
    ))
  assert world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key: "order-140",
      proposal: proposal("order-140", reply_and_invoice()),
    ))
    == Error(decisions.HandOverFailed(
      point: "invoice-review",
      reason: "the key is taken by a record of invoice-review",
    ))
  // Expected at another point and not begun, the key is refused to the
  // hand-over too, naming the point that holds it (S17).
  let elsewhere = "order-141/invoice/1"
  let assert Ok(_) =
    world.in_tx(w, decisions.expect(
      d,
      _,
      key: proposing.key_of(elsewhere),
      expectation: decisions.expectation(
        trigger: vocabulary.Trigger("app", elsewhere),
        about: world.clinica,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: proposing.tries(20),
      ),
    ))
  assert world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key: "order-141",
      proposal: proposal("order-141", reply_and_invoice()),
    ))
    == Error(decisions.HandOverFailed(
      point: "invoice-review",
      reason: "the key is taken by a record of order.reply",
    ))
}
