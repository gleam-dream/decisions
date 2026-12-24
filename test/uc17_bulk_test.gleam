//// Use case 17: a bulk verdict. The library has no bulk verb. The caller
//// chooses the transaction, and with it the answer to "what if one fails".

import decisions.{type Desk, type Ordinary, Gated}
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/vocabulary.{
  type Subject, Approve, Manifest, Recommendation, RuleFired, Rules, Trigger,
}
import gleam/int
import gleam/list
import gleam/result
import support/classify
import support/proposing
import support/world.{type World}

/// The same tool with a guard: a company whose books are closed takes no
/// new class.
fn desk() -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    classify.point(),
    drives: fn(_) {
      Gated(..classify.store_class(), guard: fn(tx, subject: Subject) {
        case memory.get(tx, "closed:" <> subject.id) {
          Ok(_) ->
            Error(vocabulary.Refuse(
              "the books of " <> subject.id <> " are closed",
            ))
          Error(Nil) -> Ok([])
        }
      })
    },
    under: fn(_) { Ok(classify.always_ask()) },
    over: memory.port(),
  )
}

/// 200 classifications wait. Number 77 is about Clínica Y.
fn waiting(w: World) -> List(String) {
  let assert Ok(ids) =
    world.in_tx(w, fn(tx) {
      list.try_map(world.numbers(1, 200), fn(n) {
        proposing.recommend(
          desk(),
          tx,
          proposing.proposal(
            trigger: Trigger(kind: "transaction", id: int.to_string(n)),
            about: case n {
              77 -> world.clinica_y
              _ -> world.clinica
            },
            context: Manifest(refs: [], renderer: "classify-1"),
            recommending: Recommendation(
              output: "supplier",
              by: Rules("fee-rules", "v1"),
              explanation: RuleFired("n/a"),
              signals: [],
              reads: vocabulary.no_reads,
            ),
          ),
        )
        |> result.map(fn(o) { o.id })
      })
    })
  list.map(ids, decisions.key_to_string)
}

/// A host that wants all the verdicts or none makes `VerdictRefused` an error of
/// its transaction. The refusal then rolls back with the other verdicts.
pub fn in_one_transaction_a_host_makes_a_bulk_verdict_all_or_nothing_test() {
  let w = world.new()
  let ids = waiting(w)
  world.commit(w.db, memory.put(_, "closed:clinica-y", "yes"))

  let all_at_once =
    world.in_tx(w, fn(tx) {
      list.try_map(ids, fn(id) {
        case
          world.open_and_decide(
            desk(),
            tx,
            proposing.key_of(id),
            world.caio,
            Approve,
          )
        {
          Ok(decisions.VerdictStands(..)) -> Ok(Nil)
          Ok(decisions.VerdictRefused(refusal:, ..)) -> Error(refusal)
          Error(refusal) -> panic as decisions.describe(refusal)
        }
      })
    })
  assert all_at_once
    == Error(decisions.ToolRefused("the books of clinica-y are closed"))
  // Nothing was decided and nothing was stored. Every record is whole.
  assert classify.classes(w) == []
  assert list.length(memory.queue(w.db, "finance")) == 200
}

pub fn one_transaction_each_decides_199_and_refuses_one_test() {
  let w = world.new()
  let ids = waiting(w)
  world.commit(w.db, memory.put(_, "closed:clinica-y", "yes"))

  let outcomes =
    list.map(ids, fn(id) {
      world.in_tx(w, world.open_and_decide(
        desk(),
        _,
        proposing.key_of(id),
        world.caio,
        Approve,
      ))
    })
  let refused =
    list.filter_map(outcomes, fn(outcome) {
      case outcome {
        Ok(decisions.VerdictRefused(refusal:, ..)) -> Ok(refusal)
        _ -> Error(Nil)
      }
    })
  assert refused == [decisions.ToolRefused("the books of clinica-y are closed")]
  assert list.length(classify.classes(w)) == 199
  // The one that was refused still waits, with no verdict on it.
  let assert [left] = memory.queue(w.db, "finance")
  let still = world.read(w, desk(), left)
  assert still.subject == world.clinica_y
  assert occurrence.verdicts(still) == []
}
