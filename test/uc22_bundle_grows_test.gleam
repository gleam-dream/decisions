//// Use case 22: a bundle grows. A model proposes an ordered plan of
//// commands, `deploy-9`, as one bundle: one occurrence per command and
//// one composition, the ordered list itself. A person judges each command
//// and can add one the model missed; closing the bundle is the person's
//// verdict on the composition, an approval when nothing was added and a
//// correction to the grown list when something was. The bundle is
//// complete once its composition and every member have settled.

import decisions.{type Composition, type Desk, Gated}
import decisions/entry
import decisions/learning
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, SomeoneElseHolding}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Item, Approve, Correct, Manifest, OwnAct, Person, Reason, Recommendation,
  Reject, RuleFired, Rules, Trigger,
}
import decisions/wire
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import support/policies
import support/world.{type World}

fn command_desk() -> Desk(String, Tx) {
  decisions.desk(
    decisions.point("deploy.command", wire.text())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    drives: fn(_) { tool("commands_run") },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [],
        otherwise: SomeoneElseHolding("operators"),
      ))
    },
    over: memory.port(),
  )
}

fn plan_desk() -> Desk(Composition, Tx) {
  decisions.desk(
    decisions.composition_point("deploy.plan"),
    drives: fn(_) {
      Gated(name: "plans", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [],
        otherwise: AnyoneHolding("operators"),
      ))
    },
    over: memory.port(),
  )
}

fn run_desk() -> Desk(String, Tx) {
  decisions.desk(
    decisions.point("deploy.run", wire.text()),
    drives: fn(_) { tool("runs") },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [policy.When(policy.Always, policy.Proceed(policy.Never, None))],
        otherwise: AnyoneHolding("nobody"),
      ))
    },
    over: memory.port(),
  )
}

fn tool(table: String) -> decisions.Gated(String, Tx) {
  Gated(name: table, guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
    Ok(world.push(tx, table, decisions.output(released)))
  })
}

fn named(name: String) -> Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn names(composition: Composition) -> List(String) {
  list.map(decisions.composition_items(composition), vocabulary.item_name)
}

fn proposal(output: String) -> decisions.Proposal(String) {
  decisions.proposal(
    trigger: Trigger(kind: "change", id: "change-9"),
    about: world.clinica,
    context: Manifest(refs: [], renderer: "plan-1"),
    recommending: Recommendation(
      output:,
      by: Rules("planner", "1"),
      explanation: RuleFired("plan"),
      signals: [],
      reads: [],
    ),
  )
}

/// The model's plan: three commands, in the order they must run.
fn admit_plan(w: World) -> Nil {
  let assert Ok(_) =
    world.in_tx(
      w,
      decisions.recommend_bundle(
        command_desk(),
        _,
        bundle: "deploy-9",
        composed_at: plan_desk(),
        items: [
          #(named("migrate"), proposal("migrate db")),
          #(named("build"), proposal("build app")),
          #(named("deploy"), proposal("deploy app")),
        ],
      ),
    )
  Nil
}

const plan = "deploy-9/"

/// What the follower of both points does with each settlement notice.
fn follow(tx: Tx) -> Result(Nil, decisions.Refusal) {
  use found <- result.try(decisions.members(
    command_desk(),
    tx,
    bundle: "deploy-9",
  ))
  case decisions.is_complete(found) {
    False -> Ok(Nil)
    True ->
      decisions.recommend_once(
        run_desk(),
        tx,
        key: "run:deploy-9",
        proposal: proposal("run deploy-9"),
      )
      |> result.replace(Nil)
  }
}

fn decide(w: World, id: String, by, verdict) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, fn(tx) {
      use _ <- result.try(world.open_and_decide(
        command_desk(),
        tx,
        id,
        by,
        verdict,
      ))
      follow(tx)
    })
  Nil
}

fn add(w: World, by, item: String, output: String) {
  world.in_tx(w, fn(tx) {
    use card <- result.try(world.open(plan_desk(), tx, plan, by))
    decisions.add_member(
      command_desk(),
      tx,
      to: card,
      composed_at: plan_desk(),
      item: named(item),
      output:,
      signals: [],
    )
  })
}

fn close(w: World, by) {
  world.in_tx(w, fn(tx) {
    use card <- result.try(world.open(plan_desk(), tx, plan, by))
    use closed <- result.try(decisions.close_bundle(plan_desk(), tx, card))
    use Nil <- result.try(follow(tx))
    Ok(closed)
  })
}

fn complete(w: World) -> Bool {
  let assert Ok(found) =
    world.in_tx(w, decisions.members(command_desk(), _, bundle: "deploy-9"))
  decisions.is_complete(found)
}

fn audits() -> List(testing.Audit(Tx)) {
  [
    testing.audit(command_desk(), effects: world.effects("commands_run")),
    testing.audit(run_desk(), effects: world.effects("runs")),
  ]
}

pub fn the_composition_is_an_occurrence_of_the_ordered_plan_test() {
  let w = world.new()
  admit_plan(w)
  assert decisions.composition_key("deploy-9") == plan
  let composed = world.read(w, plan_desk(), plan)
  assert names(composed.recommendation.output) == ["migrate", "build", "deploy"]
  assert composed.recommendation.by == Rules("planner", "1")
  let assert occurrence.Awaiting(_) = composed.status
  let assert Ok(found) =
    world.in_tx(w, decisions.members(command_desk(), _, bundle: "deploy-9"))
  let assert Some(composition) = found.composition
  assert composition.occurrence == plan
  assert composition.size == 3
  assert list.map(found.members, fn(m) { #(m.occurrence, m.added) })
    == [
      #("deploy-9/build", False),
      #("deploy-9/deploy", False),
      #("deploy-9/migrate", False),
    ]
  world.invariants_hold(w, audits())
}

pub fn a_plan_approved_whole_closes_with_an_approval_test() {
  let w = world.new()
  admit_plan(w)
  decide(w, "deploy-9/migrate", world.bia, Approve)
  decide(w, "deploy-9/build", world.bia, Approve)
  decide(w, "deploy-9/deploy", world.bia, Approve)
  // Every command approved, and nobody said the plan is whole yet.
  assert !complete(w)
  assert world.all(w.db, "runs") == []
  let assert Ok(closed) = close(w, world.bia)
  let assert occurrence.Released(..) = closed.status
  assert list.any(closed.entries, fn(e) {
    case e.event {
      entry.Decided(by:, verdict: Approve, ..) -> by == "bia"
      _ -> False
    }
  })
  assert complete(w)
  assert world.all(w.db, "runs") == ["run deploy-9"]
  // The planner agreed on the plan.
  let assert [#(_, tally)] = learning.tally([closed])
  assert tally.judged == 1
  assert tally.agreed == 1
  world.invariants_hold(w, audits())
}

pub fn a_validator_adds_a_command_the_model_missed_test() {
  let w = world.new()
  admit_plan(w)
  decide(w, "deploy-9/migrate", world.bia, Approve)
  decide(w, "deploy-9/build", world.bia, Approve)
  decide(w, "deploy-9/deploy", world.bia, Approve)
  let assert Ok(added) = add(w, world.bia, "smoke", "smoke test")
  assert added.id == "deploy-9/smoke"
  // The added command is the validator's own act, in the same bundle,
  // with the bundle grown by one.
  assert added.recommendation.by == Person("bia")
  assert added.recommendation.explanation == OwnAct
  assert added.requester == Some("bia")
  let assert Ok(grown) = vocabulary.bundle(key: "deploy-9", size: 4)
  assert added.bundle == Some(grown)
  let assert occurrence.Awaiting(_) = added.status
  let assert Ok(found) =
    world.in_tx(w, decisions.members(command_desk(), _, bundle: "deploy-9"))
  assert list.filter(found.members, fn(m) { m.added })
    |> list.map(fn(m) { m.occurrence })
    == ["deploy-9/smoke"]
  assert !decisions.is_complete(found)
  // Its author may not approve it alone.
  let assert Error(decisions.NotEligible) =
    world.in_tx(w, world.open_and_decide(
      command_desk(),
      _,
      "deploy-9/smoke",
      world.bia,
      Approve,
    ))
  decide(w, "deploy-9/smoke", world.caio, Approve)
  assert !complete(w)
  // The plan's record shows the addition and who made it, and closing
  // approves the plan as it grew: the model's list and the addition, at
  // its end.
  let grown = world.read(w, plan_desk(), plan)
  assert list.filter_map(grown.entries, fn(e) {
      case e.event {
        entry.Grown(by:, output:) -> Ok(#(by, names(output)))
        _ -> Error(Nil)
      }
    })
    == [#("bia", ["migrate", "build", "deploy", "smoke"])]
  let assert Ok(closed) = close(w, world.bia)
  assert names(occurrence.standing(closed).0)
    == ["migrate", "build", "deploy", "smoke"]
  assert list.any(closed.entries, fn(e) {
    case e.event {
      entry.Decided(by:, verdict: Approve, ..) -> by == "bia"
      _ -> False
    }
  })
  assert complete(w)
  assert world.all(w.db, "runs") == ["run deploy-9"]
  assert world.all(w.db, "commands_run")
    == ["migrate db", "build app", "deploy app", "smoke test"]
  // The planner did not agree on the plan, though every command it
  // proposed was approved.
  let assert [#(_, tally)] = learning.tally([closed])
  assert tally.judged == 1
  assert tally.agreed == 0
  world.invariants_hold(w, audits())
}

pub fn additions_keep_their_order_and_an_addition_again_is_found_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(first) = add(w, world.bia, "smoke", "smoke test")
  let assert Ok(second) = add(w, world.caio, "notify", "notify team")
  let assert Ok(again) = add(w, world.bia, "smoke", "smoke test")
  assert again.id == first.id
  let assert Ok(five) = vocabulary.bundle(key: "deploy-9", size: 5)
  assert second.bundle == Some(five)
  let assert Ok(closed) = close(w, world.felipe)
  assert names(occurrence.standing(closed).0)
    == ["migrate", "build", "deploy", "smoke", "notify"]
  world.invariants_hold(w, audits())
}

pub fn a_plan_closed_before_its_commands_settle_waits_for_them_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(_) = close(w, world.bia)
  assert !complete(w)
  decide(w, "deploy-9/migrate", world.bia, Approve)
  decide(w, "deploy-9/build", world.bia, Reject(Reason("not_needed", None)))
  assert world.all(w.db, "runs") == []
  decide(w, "deploy-9/deploy", world.bia, Approve)
  assert complete(w)
  assert world.all(w.db, "runs") == ["run deploy-9"]
  world.invariants_hold(w, audits())
}

pub fn an_addition_after_the_close_is_refused_test() {
  let w = world.new()
  admit_plan(w)
  // The card was opened before the close.
  let assert Ok(card) =
    world.in_tx(w, world.open(plan_desk(), _, plan, world.caio))
  let assert Ok(_) = close(w, world.bia)
  assert world.in_tx(
      w,
      decisions.add_member(
        command_desk(),
        _,
        to: card,
        composed_at: plan_desk(),
        item: named("smoke"),
        output: "smoke test",
        signals: [],
      ),
    )
    == Error(decisions.BadBundle("deploy-9", decisions.Closed))
  assert decisions.disposition(decisions.BadBundle("deploy-9", decisions.Closed))
    == decisions.Final
}

pub fn an_addition_of_a_listed_item_is_refused_test() {
  let w = world.new()
  admit_plan(w)
  assert add(w, world.bia, "build", "build app again")
    == Error(decisions.BadBundle("deploy-9", decisions.Listed("build")))
}

pub fn the_composition_takes_no_verdict_but_its_close_test() {
  let w = world.new()
  admit_plan(w)
  assert world.in_tx(w, world.open_and_decide(
      plan_desk(),
      _,
      plan,
      world.bia,
      Approve,
    ))
    == Error(decisions.BundleComposition)
}

pub fn a_member_needs_its_bundles_composition_test() {
  let w = world.new()
  let assert Ok(report) = vocabulary.bundle(key: "deploy-10", size: 1)
  let member = fn() {
    world.in_tx(w, decisions.recommend_member(
      command_desk(),
      _,
      of: report,
      item: named("a"),
      proposal: proposal("a"),
    ))
    |> result.map(fn(known) { known.id })
  }
  assert member()
    == Error(decisions.BadBundle("deploy-10", decisions.NoComposition))
  let assert Ok(composed) = decisions.compose([named("a")])
  let assert Ok(_) =
    world.in_tx(w, decisions.recommend_composition(
      plan_desk(),
      _,
      bundle: "deploy-10",
      proposal: decisions.proposal(
        trigger: Trigger(kind: "change", id: "change-10"),
        about: world.clinica,
        context: Manifest(refs: [], renderer: "plan-1"),
        recommending: Recommendation(
          output: composed,
          by: Rules("planner", "1"),
          explanation: RuleFired("plan"),
          signals: [],
          reads: [],
        ),
      ),
    ))
  assert member() == Ok("deploy-10/a")
  assert world.in_tx(w, decisions.recommend_member(
      command_desk(),
      _,
      of: report,
      item: named("b"),
      proposal: proposal("b"),
    ))
    |> result.map(fn(known) { known.id })
    == Error(decisions.BadBundle("deploy-10", decisions.NotListed("b")))
  let assert Ok(two) = vocabulary.bundle(key: "deploy-10", size: 2)
  assert world.in_tx(w, decisions.recommend_member(
      command_desk(),
      _,
      of: two,
      item: named("a"),
      proposal: proposal("a"),
    ))
    |> result.map(fn(known) { known.id })
    == Error(decisions.BadBundle("deploy-10", decisions.SizeDiffers(1)))
}

pub fn a_composition_lists_each_item_once_test() {
  assert decisions.compose([])
    == Error(decisions.Malformed(vocabulary.EmptyBundle))
  assert decisions.compose([named("a"), named("a")])
    == Error(decisions.RepeatedItem("a"))
}

/// A close sent again on the same card, after it corrected the list,
/// gives back the closed composition instead of a refusal.
pub fn a_close_sent_again_after_a_correction_stands_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(_) = add(w, world.bia, "smoke", "smoke test")
  let assert Ok(card) =
    world.in_tx(w, world.open(plan_desk(), _, plan, world.bia))
  let assert Ok(closed) =
    world.in_tx(w, decisions.close_bundle(plan_desk(), _, card))
  let assert Ok(again) =
    world.in_tx(w, decisions.close_bundle(plan_desk(), _, card))
  assert again.entries == closed.entries
}

/// An addition sent again by its validator is found; another validator
/// adding the same item finds it listed.
pub fn an_item_added_by_someone_else_is_listed_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(_) = add(w, world.bia, "smoke", "smoke test")
  assert add(w, world.caio, "smoke", "smoke test")
    == Error(decisions.BadBundle("deploy-9", decisions.Listed("smoke")))
}

/// Only a composition point's desk can hold a bundle's composition, so
/// the verdict on a composition is always the one its members support.
pub fn a_composition_needs_a_composition_point_test() {
  let w = world.new()
  let plain =
    decisions.desk(
      decisions.point(
        "deploy.loose",
        decisions.codec(decisions.composition_point("x")),
      ),
      drives: fn(_) {
        Gated(name: "loose", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
          Ok(Nil)
        })
      },
      under: fn(_) {
        Ok(policies.checked(
          version: 1,
          rules: [],
          otherwise: AnyoneHolding("operators"),
        ))
      },
      over: memory.port(),
    )
  assert world.in_tx(
      w,
      decisions.recommend_bundle(
        command_desk(),
        _,
        bundle: "deploy-11",
        composed_at: plain,
        items: [#(named("a"), proposal("a"))],
      ),
    )
    == Error(decisions.BadBundle(
      "deploy-11",
      decisions.NotAComposition("deploy.loose"),
    ))
  // Nor does a composition desk admit anything but a composition.
  let assert Ok(composed) = decisions.compose([named("a")])
  assert world.in_tx(w, decisions.recommend_once(
      plan_desk(),
      _,
      key: "deploy-12/",
      proposal: decisions.proposal(
        trigger: Trigger(kind: "change", id: "change-12"),
        about: world.clinica,
        context: Manifest(refs: [], renderer: "plan-1"),
        recommending: Recommendation(
          output: composed,
          by: Rules("planner", "1"),
          explanation: RuleFired("plan"),
          signals: [],
          reads: [],
        ),
      ),
    ))
    |> result.map(fn(known) { known.id })
    == Error(decisions.BundleComposition)
}

fn diff(w: World) -> List(#(String, decisions.Origin, decisions.Outcome)) {
  let assert Ok(changes) =
    world.in_tx(w, decisions.diff(
      command_desk(),
      _,
      bundle: "deploy-9",
      composed_at: plan_desk(),
    ))
  list.map(changes, fn(change) {
    #(vocabulary.item_name(change.item), change.origin, change.outcome)
  })
}

/// The diff tells a plan approved as proposed from one that grew, though
/// every command of both was approved.
pub fn the_diff_shows_what_the_plan_became_test() {
  let w = world.new()
  admit_plan(w)
  assert diff(w)
    == [
      #("migrate", decisions.Proposed, decisions.Open),
      #("build", decisions.Proposed, decisions.Open),
      #("deploy", decisions.Proposed, decisions.Open),
    ]
  decide(w, "deploy-9/migrate", world.bia, Approve)
  decide(
    w,
    "deploy-9/build",
    world.bia,
    Correct("build app --release", Reason("flags", None)),
  )
  decide(w, "deploy-9/deploy", world.bia, Reject(Reason("not_now", None)))
  let assert Ok(_) = add(w, world.bia, "smoke", "smoke test")
  // Added and not yet listed: it comes after the plan, still open.
  assert diff(w)
    == [
      #("migrate", decisions.Proposed, decisions.Kept),
      #("build", decisions.Proposed, decisions.Corrected),
      #("deploy", decisions.Proposed, decisions.Removed),
      #("smoke", decisions.Added("bia"), decisions.Open),
    ]
  decide(w, "deploy-9/smoke", world.caio, Approve)
  let assert Ok(_) = close(w, world.bia)
  assert list.map(diff(w), fn(change) { change.2 })
    == [decisions.Kept, decisions.Corrected, decisions.Removed, decisions.Kept]
}

pub fn the_diff_shows_an_item_still_to_arrive_test() {
  let w = world.new()
  let assert Ok(composed) = decisions.compose([named("a"), named("b")])
  let assert Ok(_) =
    world.in_tx(w, decisions.recommend_composition(
      plan_desk(),
      _,
      bundle: "deploy-9",
      proposal: decisions.proposal(
        trigger: Trigger(kind: "change", id: "change-9"),
        about: world.clinica,
        context: Manifest(refs: [], renderer: "plan-1"),
        recommending: Recommendation(
          output: composed,
          by: Rules("planner", "1"),
          explanation: RuleFired("plan"),
          signals: [],
          reads: [],
        ),
      ),
    ))
  let assert Ok(two) = vocabulary.bundle(key: "deploy-9", size: 2)
  let assert Ok(_) =
    world.in_tx(w, decisions.recommend_member(
      command_desk(),
      _,
      of: two,
      item: named("a"),
      proposal: proposal("a"),
    ))
  assert diff(w)
    == [
      #("a", decisions.Proposed, decisions.Open),
      #("b", decisions.Proposed, decisions.NotArrived),
    ]
}

/// A bundle admitted before compositions existed takes none, so a trigger
/// of it delivered again cannot let it grow after it completed.
pub fn a_bundle_without_a_composition_takes_none_test() {
  let w = world.new()
  let assert Ok(legacy) = vocabulary.bundle(key: "deploy-13", size: 1)
  let port = memory.port()
  let assert Ok(Nil) =
    memory.transaction(w.db, fn(tx) {
      port.append(
        tx,
        "deploy-13/a",
        store.Head(
          point: "deploy.command",
          subject: world.clinica,
          status: store.Released,
          awaiting: [],
          due: None,
          arrived: world.t0(),
          approved: [],
          may_not_decide: [],
          review_pending: False,
          bundle: Some(legacy),
        ),
        [],
      )
    })
  assert world.in_tx(
      w,
      decisions.recommend_bundle(
        command_desk(),
        _,
        bundle: "deploy-13",
        composed_at: plan_desk(),
        items: [#(named("a"), proposal("a"))],
      ),
    )
    |> result.map(list.length)
    == Error(decisions.BadBundle("deploy-13", decisions.PredatesCompositions))
}

/// An item that starts with a combining mark keeps its name: the bundle's
/// key is taken off a member's key by bytes.
pub fn an_item_that_starts_with_a_combining_mark_keeps_its_name_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(_) = add(w, world.bia, "\u{0301}x", "accent")
  let assert Ok(closed) = close(w, world.bia)
  assert names(occurrence.standing(closed).0)
    == ["migrate", "build", "deploy", "\u{0301}x"]
}

/// A member is never added at a composition point: nothing could judge it.
pub fn a_member_is_not_added_at_a_composition_point_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(composed) = decisions.compose([named("smoke")])
  assert world.in_tx(w, fn(tx) {
      use card <- result.try(world.open(plan_desk(), tx, plan, world.bia))
      decisions.add_member(
        plan_desk(),
        tx,
        to: card,
        composed_at: plan_desk(),
        item: named("smoke"),
        output: composed,
        signals: [],
      )
    })
    |> result.map(fn(known) { known.id })
    == Error(decisions.BundleComposition)
}

fn plan_desk_proceeding_after(minutes: Int) -> Desk(Composition, Tx) {
  decisions.desk(
    decisions.composition_point("deploy.plan"),
    drives: fn(_) {
      Gated(name: "plans", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [
          policy.When(
            policy.AtLeast(fact: "waited_minutes", limit: int.to_float(minutes)),
            policy.Proceed(policy.Never, None),
          ),
        ],
        otherwise: AnyoneHolding("operators"),
      ))
    },
    over: memory.port(),
  )
}

/// A composition whose policy proceeds on its own after a while releases
/// the list as it grew, not the one the model proposed.
pub fn a_policy_that_proceeds_later_releases_the_grown_list_test() {
  let w = world.new()
  let plans = plan_desk_proceeding_after(60)
  let assert Ok(_) =
    world.in_tx(
      w,
      decisions.recommend_bundle(
        command_desk(),
        _,
        bundle: "deploy-9",
        composed_at: plans,
        items: [#(named("migrate"), proposal("migrate db"))],
      ),
    )
  let assert Ok(_) =
    world.in_tx(w, fn(tx) {
      use card <- result.try(world.open(plans, tx, plan, world.bia))
      decisions.add_member(
        command_desk(),
        tx,
        to: card,
        composed_at: plans,
        item: named("smoke"),
        output: "smoke test",
        signals: [],
      )
    })
  world.at(w, duration.minutes(61))
  let _ = world.deliver_due(w, [decisions.waker(plans)])
  let released = world.read(w, plans, plan)
  let assert occurrence.Released(final:, ..) = released.status
  assert names(final) == ["migrate", "smoke"]
}

/// A card shown before someone else added an item shows a list that no
/// longer stands: its close is refused, and the validator looks again.
pub fn a_card_shown_before_an_addition_is_stale_test() {
  let w = world.new()
  admit_plan(w)
  let assert Ok(card) =
    world.in_tx(w, world.open(plan_desk(), _, plan, world.caio))
  let assert Ok(_) = add(w, world.bia, "smoke", "smoke test")
  assert world.in_tx(w, decisions.close_bundle(plan_desk(), _, card))
    |> result.map(fn(known) { known.id })
    == Error(decisions.OutputChanged)
  let assert Ok(_) = close(w, world.caio)
}
