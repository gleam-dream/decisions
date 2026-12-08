//// Hex decisions 0.5.0 writes records with its own verbs on its in-memory
//// store; their stored rows and heads go to stdout as the fixture the
//// core's tests read (`test/support/legacy.gleam`): every shape 0.5.0
//// left before a recommendation, and after one.
////
//// Run: `cd fixtures/legacy_050/writer && nix develop -c gleam run -m write
//// > ../hex-written.json`.

import common
import decisions
import decisions/memory
import decisions/model
import decisions/vocabulary.{
  Manifest, Recommendation, RuleFired, Rules, Subject, Trigger,
}
import fixture.{Record}
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp

fn run(mem: memory.Memory, body: fn(memory.Tx) -> Result(a, e)) -> a {
  case memory.transaction(mem, body) {
    Ok(value) -> value
    Error(refusal) -> panic as string.inspect(refusal)
  }
}

pub fn main() -> Nil {
  let mem = memory.new()
  let t0 = fixture.from_ms(1_800_000_000_000)
  memory.set_clock(mem, t0)
  let desk = common.desk()
  let trigger = fn(key) { Trigger("mixed", key) }
  let about = fn(key) { Subject("person", key) }
  let in15 = timestamp.add(t0, duration.minutes(15))
  let until = fn(key) {
    run(mem, decisions.expect_until(
      desk,
      _,
      key:,
      trigger: trigger(key),
      about: about(key),
      valid_until: in15,
    ))
  }
  let fail_with = fn(key, cause) {
    let _ =
      run(mem, decisions.record_failure(
        desk,
        _,
        key:,
        trigger: trigger(key),
        about: about(key),
        failure: model.failure(cause),
      ))
    Nil
  }
  let fail = fn(key) { fail_with(key, model.Raised("provider down")) }
  let unbounded = fn(key) {
    run(mem, decisions.expect(
      desk,
      _,
      key:,
      trigger: trigger(key),
      about: about(key),
    ))
  }
  let recommend = fn(key) {
    let _ =
      run(mem, decisions.recommend_once(
        desk,
        _,
        key:,
        proposal: decisions.proposal(
          trigger: trigger(key),
          about: about(key),
          context: Manifest(refs: [], renderer: "mixed-1"),
          recommending: Recommendation(
            output: "hello " <> key,
            by: Rules("mixed", "1"),
            explanation: RuleFired("mixed"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        ),
      ))
    Nil
  }
  run(mem, decisions.expect(
    desk,
    _,
    key: "legacy-unbounded",
    trigger: trigger("legacy-unbounded"),
    about: about("legacy-unbounded"),
  ))
  until("legacy-until")
  fail("legacy-attempts")
  until("legacy-until-failed")
  fail("legacy-until-failed")
  until("legacy-lapsed")
  until("legacy-lapsed-late")
  until("legacy-recommended")
  run(mem, decisions.expect(
    desk,
    _,
    key: "legacy-superseded",
    trigger: trigger("legacy-superseded"),
    about: about("legacy-superseded"),
  ))
  let _ =
    run(mem, decisions.happened(
      desk,
      _,
      "superseded",
      about: about("legacy-superseded"),
    ))
  unbounded("legacy-unbounded-failed")
  fail_with("legacy-unbounded-failed", model.Raised("provider down"))
  fail_with(
    "legacy-unbounded-failed",
    model.ProviderFailed("llm", "timed out"),
  )
  fail_with("legacy-attempts-twice", model.Undecodable("not json"))
  fail_with("legacy-attempts-twice", model.Declined("no answer"))
  unbounded("legacy-unbounded-recommended")
  recommend("legacy-unbounded-recommended")
  memory.advance(mem, duration.minutes(14))
  recommend("legacy-recommended")
  memory.advance(mem, duration.minutes(2))
  let _ = run(mem, decisions.wake(desk, _, occurrence: "legacy-lapsed"))
  let _ = run(mem, decisions.wake(desk, _, occurrence: "legacy-lapsed-late"))
  memory.advance(mem, duration.minutes(1))
  recommend("legacy-lapsed-late")
  let keys = [
    "legacy-unbounded", "legacy-until", "legacy-attempts", "legacy-until-failed",
    "legacy-lapsed", "legacy-lapsed-late", "legacy-recommended",
    "legacy-superseded", "legacy-unbounded-failed", "legacy-attempts-twice",
    "legacy-unbounded-recommended",
  ]
  let heads = memory.heads(mem)
  let records =
    list.map(keys, fn(key) {
      let assert Ok(head) = list.key_find(heads, key)
      Record(name: key, id: key, head:, entries: memory.entries(mem, key))
    })
  io.println(fixture.encode(records))
}
