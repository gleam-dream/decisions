//// What writing the design layer showed: repeating a refused verdict, an
//// assessment before settlement, and one rule for what is judged.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/key.{type Key}
import decisions/learning.{Archive}
import decisions/memory.{type Memory, type Tx}
import decisions/model
import decisions/occurrence.{type Occurrence}
import decisions/policy.{AnyoneHolding, Never, OwnAct, Proceed, When}
import decisions/vocabulary.{
  type Manifest, type Ref, Approve, ApproveRejectOrCorrect, Assessment, Correct,
  Manifest, Person, Reason, Recommendation, Ref, Reject, Right, RuleFired, Rules,
  Subject, Trigger, Validator,
}
import decisions/wire
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import support/policies
import support/proposing
import support/world

const bia = Validator("bia", ["finance"])

fn desk(execute) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("design.point", wire.text())
      |> decisions.allowing(ApproveRejectOrCorrect)
      |> decisions.valid_for(duration.hours(1)),
    drives: fn(_) { Gated(name: "t", guard: fn(_, _) { Ok([]) }, execute:) },
    under: fn(_) {
      Ok(policies.checked(
        1,
        [When(OwnAct, Proceed(Never, None))],
        AnyoneHolding("finance"),
      ))
    },
    over: memory.port(),
  )
}

fn ok_tool(_, _) {
  Ok(Nil)
}

/// The candidate and the recorded recommender: both propose the context's
/// one reference id.
fn echoing() -> model.Model(String) {
  model.new(fn(context: Manifest, _) {
    case context.refs {
      [ref] ->
        Ok(Recommendation(
          ref.id,
          Rules("echo", "1"),
          RuleFired("r"),
          [],
          vocabulary.no_reads,
        ))
      _ -> Error(model.failure(model.Declined("no ref")))
    }
  })
}

fn propose(db: Memory, desk, output: String, by) -> Occurrence(String) {
  let assert Ok(w) =
    memory.transaction(db, proposing.recommend(
      desk,
      _,
      proposing.proposal(
        trigger: Trigger("t", output),
        about: Subject("company", "x"),
        context: Manifest([Ref("line", output, "1")], "r"),
        recommending: Recommendation(
          output,
          by,
          RuleFired("r"),
          [],
          vocabulary.no_reads,
        ),
      ),
    ))
  w
}

fn decide(db: Memory, desk, id: Key, verdict) {
  memory.transaction(db, world.open_and_decide(desk, _, id, bia, verdict))
}

/// The same verdict refused again on the same showing for the same reason
/// appends nothing.
pub fn a_verdict_refused_again_is_recorded_once_test() {
  let db = world.new().db
  let refusing = desk(fn(_, _) { Error(vocabulary.Refuse("closed")) })
  let w = propose(db, refusing, "a", Rules("echo", "1"))
  let assert Ok(card) =
    memory.transaction(db, world.open(refusing, _, w.id, bia))
  let give = fn() {
    memory.transaction(db, decisions.decide(refusing, _, card, Approve))
  }
  let assert Ok(decisions.VerdictRefused(occurrence: once, ..)) = give()
  let assert Ok(decisions.VerdictRefused(refusal:, occurrence: twice)) = give()
  assert refusal == decisions.ToolRefused("closed")
  assert list.length(occurrence.refusals(twice)) == 1
  assert twice.entries == once.entries
}

/// A failed try, settled again with the same attempt, is recorded once.
pub fn a_failed_try_settled_again_is_recorded_once_test() {
  let db = world.new().db
  let refusing = desk(ok_tool)
  let assert Ok(decisions.Open(try)) =
    memory.transaction(db, decisions.expect(
      refusing,
      _,
      key: proposing.key_of("design-k"),
      expectation: decisions.expectation(
        trigger: Trigger("t", "k"),
        about: Subject("company", "x"),
        recommend_by: decisions.Within(duration.hours(1)),
        tries: proposing.tries(20),
      ),
    ))
  let settle = fn() {
    memory.transaction(db, decisions.settle(
      refusing,
      _,
      attempt: try,
      with: decisions.Failed(model.failure(model.Raised("crashed"))),
    ))
  }
  let assert Ok(decisions.Open(next)) = settle()
  assert decisions.attempt_number(next) == 2
  let assert Ok(decisions.Open(again)) = settle()
  assert decisions.attempt_number(again) == 2
  let assert Ok(decisions.NotBegun(pending)) =
    memory.transaction(db, decisions.read_record(
      refusing,
      _,
      key: proposing.key_of("design-k"),
    ))
  let assert [_] = pending.attempts
}

/// Only a settled occurrence is assessed; rejected and expired ones are.
pub fn assess_needs_a_settled_occurrence_test() {
  let db = world.new().db
  let d = desk(ok_tool)
  let finding = fn() {
    Assessment(Right, Ref("audit", "a", "1"), "audit", memory.now(db))
  }
  let assess = fn(id) {
    memory.transaction(db, decisions.assess(
      d,
      _,
      occurrence: id,
      finding: finding(),
    ))
    |> result.replace(Nil)
  }
  let waiting = propose(db, d, "a", Rules("echo", "1"))
  assert assess(waiting.id) == Error(decisions.NotSettled)
  assert decisions.disposition(decisions.NotSettled) == decisions.Drop
  let rejected = propose(db, d, "b", Rules("echo", "1"))
  let assert Ok(decisions.VerdictStands(_)) =
    decide(db, d, rejected.id, Reject(Reason("no", None)))
  assert assess(rejected.id) == Ok(Nil)
  memory.set_clock(db, timestamp.add(memory.now(db), duration.hours(2)))
  let assert Ok(decisions.Woken(_)) =
    memory.transaction(db, decisions.wake(d, _, occurrence: waiting.id))
  assert assess(waiting.id) == Ok(Nil)
}

/// The recorded tally and the replay judge the same occurrences, so their
/// agreement figures have one denominator.
pub fn tally_and_replay_judge_alike_test() {
  let db = world.new().db
  let d = desk(ok_tool)
  let sampled =
    decisions.desk(
      decisions.point("design.point", wire.text())
        |> decisions.allowing(ApproveRejectOrCorrect),
      drives: fn(_) {
        Gated(name: "t", guard: fn(_, _) { Ok([]) }, execute: ok_tool)
      },
      under: fn(_) {
        Ok(policies.checked(
          1,
          [policy.When(policy.Always, Proceed(policy.PerCent(100), None))],
          policy.AnyoneHolding("nobody"),
        ))
      },
      over: memory.port(),
    )
  let echo_by = Rules("echo", "1")
  let approved = propose(db, d, "a", echo_by)
  let assert Ok(decisions.VerdictStands(approved)) =
    decide(db, d, approved.id, Approve)
  let corrected = propose(db, d, "b", echo_by)
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide(db, d, corrected.id, Correct("z", Reason("x", None)))
  let rejected = propose(db, d, "c", echo_by)
  let assert Ok(decisions.VerdictStands(rejected)) =
    decide(db, d, rejected.id, Reject(Reason("no", None)))
  let own = propose(db, d, "d", Person("caio"))
  let reviewed = propose(db, sampled, "e", echo_by)
  let assert Ok(reviewed) =
    memory.transaction(db, fn(tx) {
      use card <- result.try(
        decisions.open(sampled, tx, reviewed.id, by: bia, latest: fn(r: Ref) {
          r.revision
        }),
      )
      decisions.review(sampled, tx, card, Reject(Reason("wrong", None)))
    })
  let recorded = [approved, corrected, rejected, own, reviewed]

  let tally = learning.total(learning.tally(recorded))
  let archive =
    Archive(
      render: fn(_) { Ok("r") },
      reads: fn(_) { [] },
      content: fn(ref: Ref) { Ok(ref.id) },
    )
  let far = timestamp.add(world.t0(), duration.hours(10))
  let assert Ok(examples) =
    list.try_map(recorded, learning.example(_, as_of: far, from: archive))
  let replay = learning.replay(examples, echoing(), same: fn(a, b) { a == b })
  // Judged: the approval, the correction and the own act. The rejection
  // and the rejecting review let nothing through.
  assert #(tally.agreed, tally.judged, tally.rejected) == #(2, 3, 2)
  assert #(replay.tally.agreed, replay.tally.judged, replay.tally.rejected)
    == #(tally.agreed, tally.judged, tally.rejected)
}
