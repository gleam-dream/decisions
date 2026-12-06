//// A desk both sides build alike: an ordinary text point that asks
//// finance, over the core's in-memory store.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/memory
import decisions/policy
import decisions/vocabulary.{ApproveRejectOrCorrect}
import decisions/wire

pub fn desk() -> Desk(String, Ordinary, memory.Tx) {
  let point =
    decisions.point("replies", wire.text())
    |> decisions.allowing(ApproveRejectOrCorrect)
    |> decisions.superseded_by("superseded")
  let assert Ok(asking) =
    policy.new(
      version: 1,
      rules: [],
      otherwise: policy.AnyoneHolding("finance"),
    )
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(asking) },
    over: memory.port(),
  )
}
