//// Policies at two levels, and handing one item over. An order's reply,
//// invoice and follow-up are commands of one bundle. The item policy
//// pre-approves the reply and leaves the rest to the operators; the bundle
//// policy proceeds once nothing needs a person. The operator keeps the
//// follow-up and hands the invoice to finance, who corrects it alone, with
//// the order's context; the return asks the policy again, which releases
//// the list. The measurement tells what was automated from what a person
//// judged, and what finance did with the item it was handed.

// snips-start: bundle-policies
import decisions
import decisions/bundle.{type Bundle}
import decisions/fact
import decisions/item_policy.{NeedsOperator, PreApprove}
import decisions/learning
import decisions/memory.{type Tx}
import decisions/policy.{AnyoneHolding, Never, Proceed, When}
import decisions/vocabulary.{
  Correct, Manifest, Reason, Recommendation, RuleFired, Rules, Subject, Trigger,
  Validator,
}
import decisions/wire
import decisions_usage/clinic
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec

/// What the order desk can be told to do.
pub type Command {
  Reply(text: String)
  IssueInvoice(amount: Int)
  ScheduleFollowup(days: Int)
}

fn command() -> wire.Codec(Command) {
  wire.codec(
    codec.union({
      use reply <- codec.variant("reply", of: codec.string(), construct: Reply)
      use invoice <- codec.variant(
        "invoice",
        of: codec.int(),
        construct: IssueInvoice,
      )
      use followup <- codec.variant(
        "followup",
        of: codec.int(),
        construct: ScheduleFollowup,
      )
      codec.match(fn(command) {
        case command {
          Reply(text) -> reply(text)
          IssueInvoice(amount) -> invoice(amount)
          ScheduleFollowup(days) -> followup(days)
        }
      })
    }),
  )
}

/// A fact of one command, which the item policy reads.
fn kind() -> fact.Key(String) {
  fact.text("kind")
}

/// The order point: replies are pre-approved, everything else is the
/// operators'; the list proceeds once nothing needs a person, and an
/// operator may hand an item to `invoice-review`.
pub fn orders() -> decisions.Desk(Bundle(Command), decisions.Bundled, Tx) {
  decisions.desk(
    decisions.bundle_point("order.reply", of: command())
      |> decisions.hands_to("invoice-review")
      |> decisions.item_fact(kind(), fn(command) {
        case command {
          Reply(_) -> "reply"
          IssueInvoice(_) -> "invoice"
          ScheduleFollowup(_) -> "followup"
        }
      }),
    drives: fn(_) {
      decisions.Gated(
        name: "sender",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          let sent =
            list.map(bundle.items(decisions.output(released)), fn(item) {
              vocabulary.item_name(item.0)
            })
          memory.put(tx, "sent", string.join(sent, ","))
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      Ok(
        clinic.well_formed(policy.new(
          1,
          [When(policy.below(fact.pending(), 1.0), Proceed(Never, None))],
          AnyoneHolding("operators"),
        )),
      )
    },
    over: memory.port(),
  )
  |> decisions.item_policy(under: fn(_) {
    item_policy.new(
      version: 1,
      rules: [item_policy.When(policy.is(kind(), "reply"), PreApprove)],
      otherwise: NeedsOperator,
    )
    |> result.replace_error("malformed item policy")
  })
  |> decisions.handing_over(
    hand: fn(tx, hand_over) {
      decisions.take(invoice_review(), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, recall) {
      decisions.recall(invoice_review(), tx, recall)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

/// The delegate point: finance judges one command, and its result returns
/// to the order in the same transaction.
pub fn invoice_review() -> decisions.Desk(Command, decisions.Ordinary, Tx) {
  decisions.desk(
    decisions.point("invoice-review", command())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    // The tool of an invoice recommended at this point directly. The
    // release of a handed-over item is its return to the order, and runs
    // no tool here: the order's tool runs the command, once.
    drives: fn(_) {
      decisions.Gated(
        name: "invoicer",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          memory.put(
            tx,
            "invoiced",
            decisions.key_to_string(decisions.occurrence_of(released)),
          )
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("finance"))))
    },
    over: memory.port(),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(orders(), tx, sent)
    |> result.replace(Nil)
    |> result.map_error(decisions.DeskRefused)
  })
}

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

/// The model proposes a reply, an invoice of 1200 and a follow-up; the
/// operator keeps the follow-up and hands the invoice to finance, who
/// corrects it to 1150. It returns what was sent, the bundle tally and
/// what finance did.
pub fn run() -> #(String, learning.BundleTally, learning.Escalations) {
  let store = memory.new()
  let assert Ok(proposed) =
    bundle.new([
      #(named("reply"), Reply("Thanks, invoice attached")),
      #(named("invoice"), IssueInvoice(1200)),
      #(named("followup"), ScheduleFollowup(7)),
    ])
  let assert Ok(_) =
    memory.transaction(store, decisions.recommend_once(
      orders(),
      _,
      key: clinic.key("order-77"),
      expectation: decisions.expectation(
        trigger: Trigger("message", "m-77"),
        about: Subject("customer", "c-4411"),
        recommend_by: decisions.Within(duration.hours(24)),
        tries: clinic.tries(3),
      ),
      proposal: decisions.proposal(
        context: Manifest(
          refs: [vocabulary.Ref("message", "m-77", "1")],
          renderer: "order-1",
        ),
        recommending: Recommendation(
          output: proposed,
          by: Rules("order-model", "1"),
          explanation: RuleFired("order"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  let latest = fn(ref: vocabulary.Ref) { ref.revision }
  // The operator judges every item that needs them in one act: the reply
  // was pre-approved, the follow-up is kept, the invoice goes to finance.
  let assert Ok(_) =
    decisions.give(
      orders(),
      in: memory.transaction(store, _),
      lift: fn(refusal) { refusal },
      act: fn(tx) {
        use card <- result.map(decisions.open(
          orders(),
          tx,
          occurrence: clinic.key("order-77"),
          by: Validator("ana", ["operators"]),
          latest:,
        ))
        decisions.with_judgment(
          card,
          decisions.judging(card)
            |> bundle.keep(named("followup"), reason: None)
            |> bundle.hand_over(named("invoice"), to: "invoice-review"),
        )
      },
    )
  // Finance judges the invoice alone; the order is released in the same
  // transaction.
  let assert Ok(_) =
    decisions.give(
      invoice_review(),
      in: memory.transaction(store, _),
      lift: fn(refusal) { refusal },
      act: fn(tx) {
        use card <- result.map(decisions.open(
          invoice_review(),
          tx,
          occurrence: clinic.key("order-77/invoice/1"),
          by: Validator("bo", ["finance"]),
          latest:,
        ))
        decisions.with_verdict(
          card,
          Correct(IssueInvoice(1150), Reason("contract discount", None)),
        )
      },
    )
  // The return only recorded finance's answer. The order is due at once:
  // its next wake-up asks the policy again and releases it, outside
  // finance's transaction.
  let assert Ok(_) =
    memory.transaction(store, decisions.wake(
      orders(),
      _,
      occurrence: clinic.key("order-77"),
    ))
  let assert Ok(order) =
    memory.transaction(store, decisions.read(
      orders(),
      _,
      clinic.key("order-77"),
    ))
  let assert Ok(sent) =
    memory.transaction(store, fn(tx) { Ok(memory.get(tx, "sent")) })
  let assert [#(_, tally)] = learning.bundle_tally([order])
  let assert [#(_, finance)] = learning.escalations([order])
  #(result.unwrap(sent, ""), tally, finance)
}
// snips-end: bundle-policies
