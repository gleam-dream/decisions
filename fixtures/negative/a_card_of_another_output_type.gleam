// Must not compile: a card of a point whose output is a text, decided at
// the refund point. This proves only that another output type is refused.
// Two points with one output type are told apart at run time: a desk
// refuses another point's occurrence with `UnknownOccurrence`.
import decisions.{type Card, type Desk, type Ordinary}
import decisions/memory.{type Tx}
import decisions/vocabulary.{Approve}
import decisions_usage/clinic.{type Refund}

pub fn elsewhere(desk: Desk(Refund, Ordinary, Tx), tx: Tx, card: Card(String)) {
  decisions.give(
    desk,
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_verdict(card, Approve)) },
  )
}
