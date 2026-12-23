// Control for decide_without_a_card and a_card_of_another_output_type.
import decisions.{type Card}
import decisions/memory.{type Tx}
import decisions/vocabulary.{Approve}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point

pub fn approve(tx: Tx, card: Card(Refund)) {
  decisions.decide(first_point.desk(), tx, card, Approve)
}
