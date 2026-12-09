#!/usr/bin/env bash
# Checks that the core builds for JavaScript. A throwaway package under
# build/javascript-check depends on the root by path, imports every public
# module of decisions, and is built with `--target javascript` and warnings
# treated as errors. When Node.js is on PATH, it also runs a scenario on the
# JavaScript target: a json_blueprint codec, recommend_once, open, decide and
# release, the card document with its schema, a model that raises, a read
# made after the model returned, a cascade whose stages read one snapshot,
# replay, the invariant checker, the whole
# conformance suite (which includes a savepoint whose body raises), and a
# bundle: bundle.new, its codec, decide_bundle with item reasons and diff,
# and an item policy.
#
# Every public module of decisions is target-independent; `decisions/model`
# and `decisions/memory` carry a small .mjs beside their .erl.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$ROOT/build/javascript-check"

rm -rf "$CHECK"
mkdir -p "$CHECK/src"

cat >"$CHECK/gleam.toml" <<TOML
name = "decisions_javascript_check"
version = "0.0.0"
target = "javascript"

[dependencies]
gleam_stdlib = ">= 0.70.0 and < 2.0.0"
gleam_json = ">= 3.0.0 and < 4.0.0"
gleam_time = ">= 1.11.0 and < 2.0.0"
json_blueprint = ">= 3.0.0 and < 4.0.0"
decisions = { path = "$ROOT" }
TOML

cat >"$CHECK/src/decisions_javascript_check.gleam" <<'GLEAM'
import decisions
import decisions/bundle
import decisions/item_policy
import decisions/conformance
import decisions/entry
import decisions/fact
import decisions/learning
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/policy
import decisions/store
import decisions/testing
import decisions/view
import decisions/vocabulary
import decisions/wire
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec

@external(javascript, "./check_counter.mjs", "next")
fn next() -> Int

pub type Reply {
  Reply(text: String, urgent: Bool)
}

fn three_tries() -> decisions.Tries {
  let assert Ok(tries) = decisions.tries(3)
  tries
}

fn reply_codec() -> wire.Codec(Reply) {
  wire.codec({
    use text <- codec.field("text", codec.string(), get: fn(r: Reply) { r.text })
    use urgent <- codec.field("urgent", codec.bool(), get: fn(r: Reply) { r.urgent })
    codec.success(Reply(text:, urgent:))
  })
}

pub fn main() -> Nil {
  let store = memory.new()
  let point =
    decisions.point("check.reply", reply_codec())
    |> decisions.signal(fact.number("score"))
  let desk =
    decisions.desk(
      point,
      drives: fn(_) {
        decisions.Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
          let reply: Reply = decisions.output(released)
          memory.put(tx, "sent", reply.text)
          Ok(Nil)
        })
      },
      under: fn(_) {
        policy.new(version: 1, rules: [], otherwise: policy.AnyoneHolding("ops"))
        |> result.replace_error("the policy is malformed")
      },
      over: memory.port(),
    )
  let context = vocabulary.Manifest(refs: [vocabulary.Ref("message", "m1", "1")], renderer: "r")
  let sources =
    model.Sources(
      resolve: fn(_) { Ok("olá") },
      read: fn(_, _) { Ok("balance") },
    )
  let echo_model =
    model.new(fn(context: vocabulary.Manifest, sources: model.Sources) {
      let assert [ref] = context.refs
      use text <- result.map(sources.resolve(ref))
      vocabulary.Recommendation(Reply(text, False), vocabulary.Rules("echo", "1"), vocabulary.RuleFired("echo"), [fact.set(fact.number("score"), 1.0)], vocabulary.no_reads)
    })
  let assert Ok(recommendation) = model.run(echo_model, context, sources)
  // A model that raises after a read keeps the read on its failure.
  let assert Error(raised) =
    model.run(
      model.new(fn(_, sources: model.Sources) {
        let _ = sources.read("balance", "before")
        panic as "raised on purpose"
      }),
      context,
      sources,
    )
  let assert model.Raised(_) = raised.cause
  let assert [vocabulary.Ref(kind: "balance", id: "before", ..)] = vocabulary.received(raised.reads)
  // A model that hands its read function out; reading after it returned
  // answers and is not recorded.
  let assert Ok(leaked) =
    model.run(
      model.new(fn(_, sources: model.Sources) {
        Ok(vocabulary.Recommendation(sources.read, vocabulary.Rules("leak", "1"), vocabulary.RuleFired("r"), [], vocabulary.no_reads))
      }),
      context,
      sources,
    )
  let assert [] = vocabulary.received(leaked.reads)
  let assert Ok("balance") = leaked.output("balance", "late")
  // A run reads a snapshot: two cascade stages that read the rate from a
  // source that moves on every call both receive its first content.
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
      vocabulary.Recommendation(rate, vocabulary.Rules("rate", "1"), vocabulary.RuleFired("r"), [], vocabulary.no_reads)
    })
  let assert Ok(cascaded) = model.run(model.cascade([abstaining, answering]), context, moving)
  let assert "rate 1" = cascaded.output
  let assert [vocabulary.Abstention(reason: "rate 1", ..)] = vocabulary.abstained(cascaded.explanation)
  let assert Ok(decisions.OnceRecommended(waiting)) =
    memory.transaction(store, fn(tx) {
      use key <- result.try(decisions.new_key(desk, tx))
      decisions.recommend_once(
        desk,
        tx,
        key:,
        expectation: decisions.expectation(trigger: vocabulary.Trigger("message", "m1"), about: vocabulary.Subject("person", "ana"), recommend_by: decisions.Within(duration.hours(1)), tries: three_tries()),
        proposal: decisions.proposal(context:, recommending: recommendation),
      )
    })
  let assert Ok(released) =
    memory.transaction(store, fn(tx) {
      use card <- result.try(decisions.open(desk, tx, occurrence: waiting.id, by: vocabulary.Validator("bia", ["ops"]), latest: fn(r) { r.revision }))
      let assert Ok(document) = view.of(card, content: fn(_) { Ok("olá") }) |> view.to_json(reply_codec())
      let assert True = string.contains(json.to_string(document), "\"output_schema\":{")
      decisions.decide(desk, tx, card, vocabulary.Approve)
    })
  let assert occurrence.Released(final: Reply("olá", False), ..) = released.status
  let assert Ok("olá") = memory.transaction(store, memory.get(_, "sent"))
  let assert Ok(example) =
    learning.example(released, as_of: memory.now(store), from: learning.Archive(render: fn(_) { Ok("r") }, reads: fn(_) { [] }, content: fn(_) { Ok("olá") }))
  let assert learning.Replay(tally: learning.Tally(agreed: 1, judged: 1, ..), unanswered: []) =
    learning.replay([example], echo_model, same: fn(a, b) { a == b })
  let assert Ok(_) = memory.transaction(store, testing.check(_, memory.inspection(), [testing.audit_record(desk)]))
  let assert Ok(Nil) =
    conformance.run(fn() {
      let db = memory.new()
      Ok(conformance.Adapter(port: memory.port(), inspect: memory.inspection(), transaction: fn(body) { memory.transaction(db, body) }, cleanup: fn() { Nil }))
    })
  // A bundle: built, round-tripped through its codec, corrected with a
  // reason per change by decide_bundle, released, and diffed.
  let assert Ok(build) = vocabulary.item(name: "build")
  let assert Ok(smoke) = vocabulary.item(name: "smoke")
  let assert Ok(proposed) = bundle.new([#(build, "build")])
  let assert Ok(final) = bundle.new([#(build, "build --release"), #(smoke, "smoke")])
  let assert Error(bundle.Empty) = bundle.new([])
  let plan_point = decisions.bundle_point("check.plan", of: wire.text())
  let plans = decisions.codec(plan_point)
  let assert Ok(encoded) = wire.encode(plans, final)
  let assert Ok(decoded) = wire.decode(plans, encoded)
  let assert True = decoded == final
  let plan_desk =
    decisions.desk(
      plan_point,
      drives: fn(_) {
        decisions.Gated(name: "deploy", guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
          let received = list.map(bundle.items(decisions.output(released)), fn(item) { vocabulary.item_name(item.0) <> "=" <> item.1 })
          memory.put(tx, "deployed", string.join(received, ","))
          Ok(Nil)
        })
      },
      under: fn(_) {
        policy.new(version: 1, rules: [], otherwise: policy.AnyoneHolding("ops"))
        |> result.replace_error("the policy is malformed")
      },
      over: memory.port(),
    )
  let assert Ok(decisions.OnceRecommended(planned)) =
    memory.transaction(store, fn(tx) {
      use key <- result.try(decisions.new_key(plan_desk, tx))
      decisions.recommend_once(
        plan_desk,
        tx,
        key:,
        expectation: decisions.expectation(trigger: vocabulary.Trigger("build", "b1"), about: vocabulary.Subject("service", "api"), recommend_by: decisions.Within(duration.hours(1)), tries: three_tries()),
        proposal: decisions.proposal(context:, recommending: vocabulary.Recommendation(proposed, vocabulary.Rules("planner", "1"), vocabulary.RuleFired("plan"), [], vocabulary.no_reads)),
      )
    })
  let assert Ok(deployed) =
    memory.transaction(store, fn(tx) {
      use card <- result.try(decisions.open(plan_desk, tx, occurrence: planned.id, by: vocabulary.Validator("bia", ["ops"]), latest: fn(r) { r.revision }))
      decisions.decide_bundle(plan_desk, tx, card, bundle.whole(decisions.judging(card), final:, reasons: [
        #(build, vocabulary.Reason("release flag", option.None)),
        #(smoke, vocabulary.Reason("missed", option.None)),
      ]))
    })
  let assert occurrence.Released(..) = deployed.status
  let assert Ok(items) =
    item_policy.new(version: 1, rules: [], otherwise: item_policy.NeedsOperator)
  let assert item_policy.NeedsOperator =
    item_policy.evaluate(items, vocabulary.Rules("planner", "1"), [])
  let assert [_, _] = bundle.diff(proposed, final)
  let assert Ok("build=build --release,smoke=smoke") = memory.transaction(store, memory.get(_, "deployed"))
  let _ = entry.kinds
  let _ = store.describe(store.Unavailable("x"))
  let _ = view.ticket_decoder()
  io.println("javascript scenario passed: " <> string.inspect(occurrence.status_name(released.status)))
}
GLEAM

cd "$CHECK"
cat >"$CHECK/src/check_counter.mjs" <<'MJS'
let count = 0;
export function next() {
  count += 1;
  return count;
}
MJS

gleam build --target javascript --warnings-as-errors
if command -v node >/dev/null 2>&1; then
  gleam run --target javascript
else
  echo "SKIP: node is not on PATH; the JavaScript build passed and was not run"
fi
