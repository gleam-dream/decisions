//// A verdict that says what it came through. The same validator approves
//// from a desk screen or through their AI agent over MCP; the application
//// names the surface on the card, and the record keeps it on the verdict.

// snips-start: surface
import decisions.{type Ticket}
import decisions/memory.{type Memory}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{type Validator, Approve}
import decisions_usage/clinic.{type Refund}
import decisions_usage/first_point
import gleam/list
import gleam/option.{type Option}
import gleam/result

/// The validator's agent approves over MCP. Only the application knows
/// which client carried the verdict, so it says so on the card; the
/// library keeps the name and never reads it.
pub fn approve_through_agent(
  store: Memory,
  ticket: Ticket,
  by validator: Validator,
  client client: String,
) -> Result(Occurrence(Refund), decisions.Refusal) {
  decisions.give(
    first_point.desk(),
    in: memory.transaction(store, _),
    lift: fn(refusal) { refusal },
    act: fn(tx) {
      use card <- result.map(decisions.resume(
        first_point.desk(),
        tx,
        ticket,
        by: validator,
      ))
      decisions.with_verdict(decisions.through(card, "mcp:" <> client), Approve)
    },
  )
}

/// Who gave each verdict, and through what: `None` for a verdict given on
/// a card that named no surface.
pub fn came_through(known: Occurrence(o)) -> List(#(String, Option(String))) {
  list.map(occurrence.verdicts(known), fn(given) {
    #(given.by, option.map(given.surface, vocabulary.surface_name))
  })
}

// snips-end: surface

/// The whole topic: Bia's agent approves the refund, and the record says
/// so.
pub fn run() -> List(#(String, Option(String))) {
  let store = memory.new()
  let assert Ok(waiting) = first_point.recommend(store)
  let assert Ok(ticket) =
    memory.transaction(store, fn(tx) {
      decisions.open(
        first_point.desk(),
        tx,
        occurrence: waiting.id,
        by: clinic.bia,
        latest: fn(ref) { ref.revision },
      )
      |> result.map(decisions.ticket)
    })
  let assert Ok(decided) =
    approve_through_agent(
      store,
      ticket,
      by: clinic.bia,
      client: "claude-desktop",
    )
  came_through(decided)
}
