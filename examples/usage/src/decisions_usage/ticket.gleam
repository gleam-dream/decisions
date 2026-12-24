//// A card opened in one request and decided in another. A page keeps the
//// card's `Ticket` and nothing else; the verdict names the showing it was
//// given on.

import gleam/list

// snips-start: ticket
import decisions.{
  type Ticket, type VerdictAnswer, PolicyDenies, ToolRefused, VerdictRefused,
  VerdictStands,
}
import decisions/memory.{type Memory}
import decisions/occurrence
import decisions/vocabulary.{type Validator, Approve}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point
import gleam/option.{None, Some}
import gleam/result

/// First request: show the card, and give the page its ticket.
pub fn show(
  store: Memory,
  id: decisions.Key,
  to validator: Validator,
) -> Result(Ticket, decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    decisions.open(
      first_point.desk(),
      tx,
      occurrence: id,
      by: validator,
      latest: fn(ref) { ref.revision },
    )
    |> result.map(decisions.ticket)
  })
}

/// A later request: the page sends the ticket back with the verdict.
/// Resuming records nothing; a ticket that names no showing to this
/// validator is refused.
pub fn approve(
  store: Memory,
  ticket: Ticket,
  by validator: Validator,
) -> Result(VerdictAnswer(Refund), decisions.Refusal) {
  memory.transaction(store, fn(tx) {
    use card <- result.try(decisions.resume(
      first_point.desk(),
      tx,
      ticket,
      by: validator,
    ))
    decisions.decide(first_point.desk(), tx, card, Approve)
  })
}

/// What the page tells the validator. A refused verdict is on the record, and
/// the refund still waits for one.
pub fn says(
  answer: Result(VerdictAnswer(Refund), decisions.Refusal),
) -> String {
  case answer {
    Ok(VerdictStands(refund)) ->
      "the refund is " <> occurrence.status_name(refund.status)
    Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) ->
      "not refunded: " <> reason
    Ok(VerdictRefused(refusal: PolicyDenies(reason:), ..)) ->
      "not allowed: "
      <> reason.category
      <> case reason.note {
        Some(note) -> " (" <> note <> ")"
        None -> ""
      }
    Error(refusal) -> decisions.describe(refusal)
  }
}

// snips-end: ticket

/// The fee was refunded elsewhere meanwhile, so the tool refuses. The page
/// says so, and the record holds who tried and why it was refused.
pub fn refunded_elsewhere() -> #(String, List(#(String, String))) {
  let store = memory.new()
  let assert Ok(waiting) = first_point.recommend(store)
  let assert Ok(ticket) = show(store, waiting.id, to: clinic.bia)
  let assert Ok(Nil) =
    memory.transaction(store, fn(tx) {
      Ok(memory.put(tx, "refunded:late-fee-2026-10", "8000"))
    })
  let page = says(approve(store, ticket, by: clinic.bia))
  let assert Ok(known) =
    memory.transaction(store, decisions.read(first_point.desk(), _, waiting.id))
  #(
    page,
    list.map(occurrence.refusals(known), fn(refused) { #(refused.0, refused.2) }),
  )
}

/// The whole topic: Felipe cannot use Bia's ticket; Bia's verdict names
/// the showing.
pub fn run() -> #(
  Result(VerdictAnswer(Refund), decisions.Refusal),
  List(#(String, Int)),
  Int,
) {
  let store = memory.new()
  let assert Ok(waiting) = first_point.recommend(store)
  let assert Ok(ticket) = show(store, waiting.id, to: clinic.bia)
  let felipe = approve(store, ticket, by: clinic.felipe)
  let assert Ok(VerdictStands(decided)) = approve(store, ticket, by: clinic.bia)
  #(felipe, occurrence.seen(decided), ticket.seen)
}
