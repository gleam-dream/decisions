//// The item policy as a value: its answers, what is unknown, the check
//// against declared item facts, and its JSON round trip (ADR 0078).

import decisions/fact
import decisions/item_policy.{
  DenyWithoutReason, HandTo, HandToNobody, NeedsOperator, PreApprove, PreDeny,
  When,
}
import decisions/policy
import decisions/vocabulary.{Number, Reason, Rules, Text}
import gleam/json
import gleam/option.{None, Some}

fn kind() {
  fact.text("kind")
}

fn amount() {
  fact.number("amount")
}

fn items() -> item_policy.ItemPolicy {
  let assert Ok(made) =
    item_policy.new(
      version: 4,
      rules: [
        When(policy.is(kind(), "reply"), PreApprove),
        When(
          policy.All([
            policy.is(kind(), "invoice"),
            policy.at_least(amount(), 1000.0),
          ]),
          HandTo("invoice-review"),
        ),
        When(
          policy.is(kind(), "refund"),
          PreDeny(Reason("refunds need a ticket", None)),
        ),
      ],
      otherwise: NeedsOperator,
    )
  made
}

const model = Rules("order-model", "1")

pub fn each_command_is_pre_judged_from_its_own_facts_test() {
  assert item_policy.evaluate(items(), model, [#("kind", Text("reply"))])
    == PreApprove
  assert item_policy.evaluate(items(), model, [
      #("kind", Text("invoice")),
      #("amount", Number(1200.0)),
    ])
    == HandTo("invoice-review")
  assert item_policy.evaluate(items(), model, [
      #("kind", Text("invoice")),
      #("amount", Number(400.0)),
    ])
    == NeedsOperator
  assert item_policy.evaluate(items(), model, [#("kind", Text("refund"))])
    == PreDeny(Reason("refunds need a ticket", None))
  assert item_policy.version(items()) == 4
  assert item_policy.delegates(items()) == ["invoice-review"]
}

pub fn what_is_unknown_is_never_pre_approved_test() {
  // The kind is absent: the first rule cannot be told, so a person judges.
  assert item_policy.evaluate(items(), model, []) == NeedsOperator
  // The kind is a number: the comparison cannot be told either.
  assert item_policy.evaluate(items(), model, [#("kind", Number(1.0))])
    == NeedsOperator
}

pub fn an_item_policy_reads_only_declared_item_facts_test() {
  assert item_policy.check(
      items(),
      declared: [#("kind", fact.TextFact), #("amount", fact.NumberFact)],
      delegates: ["invoice-review"],
    )
    == Ok(Nil)
  assert item_policy.check(
      items(),
      declared: [#("kind", fact.TextFact)],
      delegates: ["invoice-review"],
    )
    == Error([policy.UndeclaredFact("amount")])
  // It hands a command only to a point the bundle point declares.
  assert item_policy.check(
      items(),
      declared: [#("kind", fact.TextFact)],
      delegates: ["refund-review"],
    )
    == Error([
      policy.UndeclaredFact("amount"),
      policy.UndeclaredDelegate("invoice-review"),
    ])
  assert item_policy.reads(items()) == ["kind", "amount"]
}

pub fn a_malformed_item_policy_is_refused_test() {
  assert item_policy.new(
      version: 1,
      rules: [When(policy.Always, PreDeny(Reason("", None)))],
      otherwise: HandTo(" "),
    )
    == Error([HandToNobody, DenyWithoutReason])
}

pub fn an_item_policy_round_trips_as_json_test() {
  let text = item_policy.to_json(items()) |> json.to_string
  let assert Ok(back) = json.parse(text, item_policy.decoder())
  assert back == items()
  let with_note = PreDeny(Reason("closed", Some("account closed")))
  let assert Ok(answer) =
    json.parse(
      item_policy.answer_to_json(with_note) |> json.to_string,
      item_policy.answer_decoder(),
    )
  assert answer == with_note
}
