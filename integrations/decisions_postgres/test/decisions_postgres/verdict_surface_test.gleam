//// A verdict's surface lives in its entry's stored text, so the schema
//// does not change for it, and a release of the core that knows no
//// surface reads a record whose verdict has one: the member is left out
//// of what it decodes, and the verdict reads as it was given.

import decisions
import decisions/occurrence
import decisions/vocabulary.{Reason, Reject}
import gleam/int
import gleam/option.{None}
import kit
import pog

pub fn a_verdict_with_a_surface_reads_in_any_release_test() {
  let #(name, s) = kit.store()
  let spec = kit.spec("verdict_surface")
  let desk = kit.desk(s, spec)
  use env <- kit.run(name, s, kit.options(), [], [])
  let assert Ok(waiting) =
    kit.tx(env, decisions.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(card) =
    kit.tx(
      env,
      decisions.open(
        desk,
        _,
        occurrence: waiting.id,
        by: kit.finance("bia"),
        latest: fn(ref) { ref.revision },
      ),
    )
  let seen = decisions.ticket(card).seen
  // The `decided` entry as a release that records surfaces writes it.
  let event =
    "{\"by\":\"bia\",\"verdict\":{\"t\":\"reject\",\"reason\":{\"category\":\"wrong\",\"note\":null}},\"seen\":"
    <> int.to_string(seen)
    <> ",\"holds\":[\"finance\"],\"surface\":\"mcp:claude-desktop\"}"
  let assert Ok(_) =
    pog.query(
      "INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event)
       VALUES ($1, $2, clock_timestamp(), 'decided', $3)",
    )
    |> pog.parameter(pog.text(waiting.id))
    |> pog.parameter(pog.int(seen + 1))
    |> pog.parameter(pog.text(event))
    |> pog.execute(env.db)
  let assert Ok(read) =
    kit.tx(env, decisions.read(desk, _, occurrence: waiting.id))
  assert occurrence.verdicts(read)
    == [
      occurrence.Given(
        by: "bia",
        verdict: Reject(Reason("wrong", None)),
        surface: vocabulary.surface("mcp:claude-desktop"),
      ),
    ]
  assert occurrence.is_undecided(read.status) == False
}
