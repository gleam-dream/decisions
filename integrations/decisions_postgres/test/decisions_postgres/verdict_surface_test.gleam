//// A verdict's surface lives in its entry's stored text, so the schema
//// does not change for it: a verdict given through a surface is written
//// by the PostgreSQL store as it stands and read back with the surface,
//// and a verdict given without one has no `surface` member in its row.
////
//// This file once showed that the released core 0.3.0 read a row with a
//// `surface` member. The integration now builds against the core of this
//// repository, with which it is released as one version, so no older core
//// reads these rows in this suite; what is left to show is the round trip.

import decisions
import decisions/occurrence
import decisions/vocabulary.{Approve, Reason, Reject}
import gleam/dynamic/decode
import gleam/option.{None}
import gleam/string
import kit
import pog

const agent = "mcp:claude-desktop"

pub fn a_verdict_keeps_its_surface_through_the_store_test() {
  let #(name, s) = kit.store()
  let spec = kit.spec("verdict_surface")
  let desk = kit.desk(s, spec)
  use env <- kit.run(name, s, kit.options(), [], [])
  let open = fn(tx, id) {
    decisions.open(
      desk,
      tx,
      occurrence: id,
      by: kit.finance("bia"),
      latest: fn(ref) { ref.revision },
    )
  }
  let stored = fn(id: String) -> String {
    let assert Ok(pog.Returned(rows: [event], ..)) =
      pog.query(
        "SELECT event FROM decisions_entries
         WHERE occurrence_id = $1 AND kind = 'decided'",
      )
      |> pog.parameter(pog.text(id))
      |> pog.returning(decode.at([0], decode.string))
      |> pog.execute(env.db)
    event
  }
  // Through the agent: the row holds the member, and it reads back.
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(card) = kit.tx(env, open(_, waiting.id))
  let assert Ok(_) =
    kit.tx(env, decisions.decide(
      desk,
      _,
      decisions.through(card, agent),
      Reject(Reason("wrong", None)),
    ))
  assert string.contains(
    stored(decisions.key_to_string(waiting.id)),
    "\"surface\":\"" <> agent <> "\"",
  )
  let assert Ok(read) =
    kit.tx(env, decisions.read(desk, _, occurrence: waiting.id))
  assert occurrence.verdicts(read)
    == [
      occurrence.Given(
        by: "bia",
        verdict: Reject(Reason("wrong", None)),
        surface: vocabulary.surface(agent),
      ),
    ]
  // With no surface: the row has no such member, as before surfaces.
  let assert Ok(plain) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(card) = kit.tx(env, open(_, plain.id))
  let assert Ok(_) = kit.tx(env, decisions.decide(desk, _, card, Approve))
  assert !string.contains(stored(decisions.key_to_string(plain.id)), "surface")
  let assert Ok(read) =
    kit.tx(env, decisions.read(desk, _, occurrence: plain.id))
  assert occurrence.verdicts(read)
    == [occurrence.Given(by: "bia", verdict: Approve, surface: None)]
}
