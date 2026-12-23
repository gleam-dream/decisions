// Control for decide_without_a_card and a_card_of_another_output_type.
import decisions.{type Card}
import decisions/memory.{type Tx}
import decisions/vocabulary.{Approve}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point

pub fn approve(tx: Tx, card: Card(Refund)) {
  decisions.give(
    first_point.desk(),
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_verdict(card, Approve)) },
  )
}
