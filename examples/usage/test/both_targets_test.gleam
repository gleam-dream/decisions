//// What must hold the same on Erlang and JavaScript and no topic shows:
//// the core's foreign code for reads, exceptions and the memory store.
//// `scripts/test.sh` runs this package on both targets.

import decisions
import decisions/bundle
import decisions/conformance
import decisions/item_policy
import decisions/memory
import decisions/model
import decisions/policy
import decisions/testing
import decisions/view
import decisions/vocabulary.{Manifest, Recommendation, RuleFired, Rules}
import decisions/wire
import decisions_usage/clinic
import decisions_usage/first_point
import gleam/int
import gleam/json
import gleam/result
import gleam/string

fn no_refs() -> vocabulary.Manifest {
  Manifest(refs: [], renderer: "r")
}

fn balances() -> model.Sources {
  model.Sources(resolve: fn(_) { Ok("") }, read: fn(_, _) { Ok("balance") })
}

pub fn the_memory_store_passes_the_conformance_suite_test() {
  assert conformance.run(fn() {
      let store = memory.new()
      Ok(
        conformance.Adapter(
          port: memory.port(),
          inspect: memory.inspection(),
          transaction: fn(body) { memory.transaction(store, body) },
          cleanup: fn() { Nil },
        ),
      )
    })
    == Ok(Nil)
}

pub fn a_released_record_passes_the_invariant_check_test() {
  let store = memory.new()
  let assert Ok(waiting) = first_point.recommend(store)
  let assert Ok(card) =
    memory.transaction(store, fn(tx) {
      decisions.open(
        first_point.desk(),
        tx,
        occurrence: waiting.id,
        by: clinic.bia,
        latest: fn(ref) { ref.revision },
      )
    })
  let assert Ok(document) =
    view.of(card, content: fn(_) { Ok("olá") })
    |> view.to_json(decisions.codec(clinic.refund_point()))
  assert string.contains(json.to_string(document), "\"output_schema\":{")
  let assert Ok(decisions.VerdictStands(_)) =
    first_point.approve(store, waiting.id)
  let assert Ok(_) =
    memory.transaction(
      store,
      testing.check(_, memory.inspection(), [
        testing.audit_record(first_point.desk()),
      ]),
    )
}

pub fn a_model_that_raises_keeps_the_read_it_received_test() {
  let raising =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("balance", "before")
      panic as "raised on purpose"
    })
  let assert Error(raised) = model.run(raising, no_refs(), balances())
  let assert model.Raised(_) = raised.cause
  let assert [vocabulary.Ref(kind: "balance", id: "before", ..)] =
    vocabulary.received(raised.reads)
}

pub fn a_read_after_the_model_returned_is_answered_and_not_recorded_test() {
  let leaking =
    model.new(fn(_, sources: model.Sources) {
      Ok(Recommendation(
        output: sources.read,
        by: Rules("leak", "1"),
        explanation: RuleFired("r"),
        signals: [],
        reads: vocabulary.no_reads,
      ))
    })
  let assert Ok(leaked) = model.run(leaking, no_refs(), balances())
  assert vocabulary.received(leaked.reads) == []
  assert leaked.output("balance", "late") == Ok("balance")
}

/// Two cascade stages read the rate from a source that moves on every
/// call; both receive its first content.
pub fn the_stages_of_a_cascade_read_one_snapshot_test() {
  let store = memory.new()
  let next = fn() {
    memory.transaction(store, fn(tx) {
      let count =
        memory.get(tx, "calls") |> result.try(int.parse) |> result.unwrap(0)
      memory.put(tx, "calls", int.to_string(count + 1))
      Ok(count + 1)
    })
    |> result.unwrap(0)
  }
  let moving =
    model.Sources(resolve: fn(_) { Ok("") }, read: fn(_, _) {
      Ok("rate " <> int.to_string(next()))
    })
  let abstaining =
    model.new(fn(_, sources: model.Sources) {
      use rate <- result.try(sources.read("rate", "brl"))
      Error(model.failure(model.Declined(rate)))
    })
  let answering =
    model.new(fn(_, sources: model.Sources) {
      use rate <- result.map(sources.read("rate", "brl"))
      Recommendation(
        output: rate,
        by: Rules("rate", "1"),
        explanation: RuleFired("r"),
        signals: [],
        reads: vocabulary.no_reads,
      )
    })
  let assert Ok(cascaded) =
    model.run(model.cascade([abstaining, answering]), no_refs(), moving)
  assert cascaded.output == "rate 1"
  let assert [vocabulary.Abstention(reason: "rate 1", ..)] =
    vocabulary.abstained(cascaded.explanation)
  // The source does move: a run of its own reads the next content.
  let assert Ok(later) = model.run(answering, no_refs(), moving)
  assert later.output == "rate 2"
}

pub fn a_bundle_round_trips_through_its_codec_test() {
  let assert Ok(build) = vocabulary.item(name: "build")
  let assert Ok(smoke) = vocabulary.item(name: "smoke")
  let assert Ok(plan) = bundle.new([#(build, "construção"), #(smoke, "smoke")])
  let plans =
    decisions.codec(decisions.bundle_point("check.plan", of: wire.text()))
  assert wire.encode(plans, plan) |> result.try(wire.decode(plans, _))
    == Ok(plan)
}

pub fn a_bundle_of_no_items_is_refused_test() {
  assert bundle.new([]) == Error(bundle.Empty)
}

/// The first rule that holds decides; with none, `otherwise` does.
pub fn an_item_policy_judges_a_command_test() {
  let judging = fn(rules) {
    let assert Ok(items) =
      item_policy.new(version: 1, rules:, otherwise: item_policy.NeedsOperator)
    item_policy.evaluate(items, Rules("planner", "1"), [])
  }
  assert judging([]) == item_policy.NeedsOperator
  assert judging([item_policy.When(policy.Always, item_policy.PreApprove)])
    == item_policy.PreApprove
}
