// Must not compile: a correction that carries another point's output.
import decisions
import decisions/vocabulary.{Correct, Reason}
import decisions_usage/first_point
import gleam/option.{None}

pub type Invoice {
  Invoice(taker: String, cents: Int)
}

pub fn wrong_shape(tx, card) {
  let invoice = Invoice("clinica-x", 80_000)
  let verdict = Correct(output: invoice, reason: Reason("amount", None))
  decisions.give(
    first_point.desk(),
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_verdict(card, verdict)) },
  )
}
