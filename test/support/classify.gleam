//// Test support: `finance.classify`, its cascade and its gated tool.

import decisions.{type Desk, type Gated, type Ordinary, type Point, Gated}
import decisions/fact.{type Key}
import decisions/memory.{type Tx}
import decisions/model.{type Model, type Sources, Sources}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{type Policy, AnyoneHolding, PerCent, Proceed, When}
import decisions/vocabulary.{
  type Manifest, type Recommendation, type Ref, ApproveRejectOrCorrect,
  Classifier, Manifest, ModelCall, Receipt, Recommendation, Ref, RuleFired,
  Rules, Trigger,
}
import decisions/wire
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import support/policies
import support/proposing
import support/world.{type World}

pub fn score() -> Key(Float) {
  fact.number("score")
}

pub fn point() -> Point(String, Ordinary) {
  decisions.point("finance.classify", wire.text())
  |> decisions.allowing(ApproveRejectOrCorrect)
  |> decisions.signal(score())
}

/// Storing a class is this point's gated tool: no other code path writes one.
pub fn store_class() -> Gated(String, Tx) {
  Gated(
    name: "store_class",
    guard: fn(_, _) { Ok([]) },
    execute: fn(tx, released) {
      Ok(world.push(
        tx,
        "classes",
        decisions.key_to_string(decisions.occurrence_of(released))
          <> "="
          <> decisions.output(released),
      ))
    },
  )
}

/// Proceed at a score of 0.9 or above and sample 5 %; below, ask.
pub fn production() -> Policy {
  policies.checked(
    version: 1,
    rules: [When(policy.at_least(score(), 0.9), Proceed(PerCent(5), None))],
    otherwise: AnyoneHolding("finance"),
  )
}

pub fn always_ask() -> Policy {
  policies.checked(version: 0, rules: [], otherwise: AnyoneHolding("finance"))
}

pub fn desk(policy: Policy) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    point(),
    drives: fn(_) { store_class() },
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

pub fn context(n: Int) -> Manifest {
  Manifest(
    refs: [Ref("transaction", int.to_string(n), "1")],
    renderer: "classify-1",
  )
}

/// The books: the immutable content of a transaction reference. A
/// transaction's content here is its number.
pub fn books(ref: Ref) -> Result(String, String) {
  case ref.kind {
    "transaction" -> Ok(ref.id)
    _ -> Error("not a transaction: " <> ref.id)
  }
}

/// The books as a resolver, for the export and the card.
pub fn resolver(ref: Ref) -> Result(String, model.Failure) {
  books(ref)
  |> result.map_error(model.ReadFailed(ref.kind, ref.id, _))
  |> result.map_error(model.failure)
}

pub fn sources() -> Sources {
  Sources(
    resolve: fn(ref: Ref) {
      books(ref)
      |> result.map_error(model.ReadFailed(ref.kind, ref.id, _))
      |> result.map_error(model.failure)
    },
    read: fn(name, argument) {
      Error(
        model.failure(model.ReadFailed(
          name,
          argument,
          "the cascade makes no read",
        )),
      )
    },
  )
}

fn number(context: Manifest, sources: Sources) -> Result(Int, model.Failure) {
  case context.refs {
    [ref, ..] ->
      sources.resolve(ref)
      |> result.try(fn(content) {
        int.parse(content)
        |> result.replace_error(
          model.failure(model.Undecodable("not a number: " <> content)),
        )
      })
    [] ->
      Error(model.failure(model.Declined("the context names no transaction")))
  }
}

/// A cascade stage over the transaction's number: it answers, or
/// declines so that the next stage runs.
fn stage(answer: fn(Int) -> Option(Recommendation(String))) -> Model(String) {
  model.over(number, fn(n) {
    answer(n)
    |> option.to_result(model.failure(model.Declined("not this stage's")))
  })
}

/// Rules, then a classifier, then one model call.
pub fn cascade() -> Model(String) {
  model.cascade([
    stage(fn(n) {
      case n % 5 {
        0 ->
          Some(Recommendation(
            "bank_fee",
            Rules("fee-rules", "v1"),
            RuleFired("pix-tarifa"),
            [fact.set(score(), 1.0)],
            vocabulary.no_reads,
          ))
        _ -> None
      }
    }),
    stage(fn(n) {
      case n % 5 {
        1 | 2 | 3 ->
          Some(Recommendation(
            "supplier",
            Classifier("tx-classifier", "v3"),
            Receipt(Ref("receipt", "classifier-" <> int.to_string(n), "1")),
            [fact.set(score(), 0.97)],
            vocabulary.no_reads,
          ))
        _ -> None
      }
    }),
    stage(fn(n) {
      let score_value = case n % 20 {
        19 -> 0.7
        _ -> 0.93
      }
      Some(Recommendation(
        "tax",
        ModelCall("classify-llm", "v2"),
        Receipt(Ref("receipt", "llm-" <> int.to_string(n), "1")),
        [fact.set(score(), score_value)],
        vocabulary.no_reads,
      ))
    }),
  ])
}

/// Classify transactions `from` to `to` in one transaction, as a batch job
/// would.
pub fn batch(
  world: World,
  from from: Int,
  to to: Int,
  under policy: Policy,
) -> List(Occurrence(String)) {
  let assert Ok(classified) =
    world.in_tx(world, fn(tx) {
      list.try_map(world.numbers(from, to), fn(n) {
        let assert Ok(recommendation) =
          model.run(cascade(), context(n), sources())
        proposing.recommend(
          desk(policy),
          tx,
          proposing.proposal(
            trigger: Trigger(kind: "transaction", id: int.to_string(n)),
            about: world.clinica,
            context: context(n),
            recommending: recommendation,
          ),
        )
      })
    })
  classified
}

pub fn classes(world: World) -> List(String) {
  world.all(world.db, "classes")
}
