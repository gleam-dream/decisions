//// A verdict given on a card the test already holds, in the transaction the
//// test runs. When the test ends that transaction in the error, nothing
//// stays, the refusal included; `kept` commits it.

import decisions.{
  type Answer, type Bundled, type Card, type Desk, type Ordinary, type Refusal,
}
import decisions/bundle.{type Bundle}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{type Item, type Reason, type Verdict}
import gleam/result

pub fn decide(
  desk: Desk(o, Ordinary, tx),
  tx: tx,
  card: Card(o),
  verdict: Verdict(o),
) -> Result(Occurrence(o), Refusal) {
  answer(desk, tx, decisions.with_verdict(card, verdict))
}

pub fn judge(
  desk: Desk(Bundle(o), Bundled, tx),
  tx: tx,
  card: Card(Bundle(o)),
  judgment: bundle.Judgment(o),
) -> Result(Occurrence(Bundle(o)), Refusal) {
  answer(desk, tx, decisions.with_judgment(card, judgment))
}

pub fn reject(
  desk: Desk(Bundle(o), Bundled, tx),
  tx: tx,
  card: Card(Bundle(o)),
  reason reason: Reason,
  reasons reasons: List(#(Item, Reason)),
) -> Result(Occurrence(Bundle(o)), Refusal) {
  answer(desk, tx, decisions.with_rejection(card, reason:, reasons:))
}

/// Give `answer` in `tx`.
pub fn answer(
  desk: Desk(o, k, tx),
  tx: tx,
  answer: Answer(o, k),
) -> Result(Occurrence(o), Refusal) {
  decisions.give(
    desk,
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(answer) },
  )
}

/// Run `verb` in the transaction `run` opens and commit it, also when it
/// answers with a refusal.
pub fn kept(
  run: fn(fn(tx) -> Result(Result(a, Refusal), Refusal)) ->
    Result(Result(a, Refusal), Refusal),
  verb: fn(tx) -> Result(a, Refusal),
) -> Result(a, Refusal) {
  run(fn(tx) { Ok(verb(tx)) }) |> result.flatten
}
