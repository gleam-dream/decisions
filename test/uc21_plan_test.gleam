//// Use case 21: a plan whose items run with it. A model proposes an
//// ordered plan of commands as one bundle at a plan desk: one occurrence
//// per command and the plan, the ordered list itself. A person judges
//// each command, an approval or a correction recording a future action;
//// the person may add a command the model missed, move one, or drop one
//// that never arrived, and approves or rejects the plan as a whole. The
//// plan's one release carries the final commands, in order, once every
//// command is decided; rejecting the plan ends what is still open.

import decisions.{
  type BundleDesk, type Desk, Added, Corrected, Gated, Kept, Proposed, Removed,
}
import decisions/entry
import decisions/learning
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, SomeoneElseHolding}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Item, Approve, Correct, Manifest, Reason, Recommendation, RuleFired,
  Rules, Trigger,
}
import decisions/wire
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import support/policies
import support/world.{type World}

type Plans =
  BundleDesk(List(#(Item, String)), Tx)

fn command_point() -> decisions.Point(String) {
  decisions.point("deploy.command", wire.text())
  |> decisions.allowing(vocabulary.ApproveRejectOrCorrect)
}

fn ask_operators() -> policy.Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding("operators"))
}

fn plans_with(
  point: decisions.BundlePoint,
  plan_policy: policy.Policy,
) -> Plans {
  decisions.plan_desk(
    point,
    items: command_point(),
    items_under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [],
        otherwise: SomeoneElseHolding("operators"),
      ))
    },
    drives: fn(_) { run_plan() },
    under: fn(_) { Ok(plan_policy) },
    over: memory.port(),
  )
}

fn plans() -> Plans {
  plans_with(decisions.bundle_point("deploy.plan"), ask_operators())
}

fn commands() -> Desk(String, Tx) {
  decisions.items_of(plans())
}

/// The plan's tool: it records every command it runs, in order, and how
/// many times it ran.
fn run_plan() -> decisions.Gated(List(#(Item, String)), Tx) {
  Gated(name: "plans", guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
    world.bump(tx, "plan_runs")
    list.each(decisions.output(released), fn(pair: #(Item, String)) {
      world.push(tx, "ran", vocabulary.item_name(pair.0) <> ": " <> pair.1)
    })
    Ok(Nil)
  })
}

fn named(name: String) -> Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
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

fn propose(
  w: World,
  desk: Plans,
  key: String,
  items: List(#(String, String)),
) -> Result(occurrence.Occurrence(List(Item)), decisions.Refusal) {
  world.in_tx(w, decisions.propose(
    desk,
    _,
    key:,
    items: list.map(items, fn(pair) { #(named(pair.0), proposal(pair.1)) }),
  ))
}

/// The model's plan `deploy-9`: three commands, in the order they run.
fn deploy_9(w: World) -> Nil {
  let assert Ok(_) =
    propose(w, plans(), "deploy-9", [
      #("migrate", "migrate db"),
      #("build", "build app"),
      #("deploy", "deploy app"),
    ])
  Nil
}

fn decide(
  w: World,
  id: String,
  validator: vocabulary.Validator,
  verdict: vocabulary.Verdict(String),
) -> Result(occurrence.Occurrence(String), decisions.Refusal) {
  world.in_tx(w, world.open_and_decide(commands(), _, id, validator, verdict))
}

fn open_plan(
  desk: Plans,
  tx: Tx,
  key: String,
  validator: vocabulary.Validator,
) -> Result(decisions.PlanCard, decisions.Refusal) {
  decisions.open_plan(
    desk,
    tx,
    bundle: key,
    by: validator,
    latest: world.unchanged,
  )
}

fn revise(
  w: World,
  desk: Plans,
  key: String,
  validator: vocabulary.Validator,
  revision: decisions.Revision(List(#(Item, String)), Tx),
) -> Result(decisions.PlanCard, decisions.Refusal) {
  world.in_tx(w, fn(tx) {
    use card <- result.try(open_plan(desk, tx, key, validator))
    decisions.revise(desk, tx, card, revision)
  })
}

fn close(
  w: World,
  desk: Plans,
  key: String,
  validator: vocabulary.Validator,
  verdict: decisions.PlanVerdict,
) -> Result(occurrence.Occurrence(List(Item)), decisions.Refusal) {
  world.in_tx(w, fn(tx) {
    use card <- result.try(open_plan(desk, tx, key, validator))
    decisions.close(desk, tx, card, verdict)
  })
}

fn add(item: String, at: decisions.Place, output: String) {
  decisions.Add(
    named(item),
    at:,
    output: decisions.addition(output, signals: []),
  )
}

/// Deliver every settlement notice not delivered yet to the bundle's
/// follower, each in a transaction of its own, as a runtime would.
fn follow(w: World, desk: Plans) -> Nil {
  let notices = memory.notices(w.db)
  let done = world.count(w.outside, "delivered")
  list.drop(notices, done)
  |> list.each(fn(notice) {
    let assert Ok(Nil) =
      world.in_tx(w, decisions.follower(desk)(_, notice.occurrence))
    world.commit(w.outside, world.bump(_, "delivered"))
  })
}

fn status(w: World, id: String) -> String {
  occurrence.status_name(world.read(w, commands(), id).status)
}

fn plan_of(
  w: World,
  desk: Plans,
  key: String,
) -> occurrence.Occurrence(List(Item)) {
  let assert Ok(read) =
    world.in_tx(w, decisions.read_bundle(desk, _, bundle: key))
  read.plan
}

fn ran(w: World) -> List(String) {
  world.all(w.db, "ran")
}

fn runs(w: World) -> Int {
  world.count(w.db, "plan_runs")
}

fn audits(desk: Plans) -> List(testing.Audit(Tx)) {
  [testing.audit_plan(desk), testing.audit_record(decisions.items_of(desk))]
}

/// Worked example 1: a plan that grows and shrinks. Bia corrects `build`,
/// rejects `deploy`, adds `smoke` after `build` and approves the plan.
/// Nothing runs until Felipe approves `smoke`, the last item; then the
/// plan's tool receives [migrate, build --release, smoke] once.
pub fn a_plan_grows_and_shrinks_and_runs_once_test() {
  let w = world.new()
  deploy_9(w)
  let assert Ok(_) = decide(w, "deploy-9/migrate", world.bia, Approve)
  let assert Ok(_) =
    decide(
      w,
      "deploy-9/build",
      world.bia,
      Correct(output: "build app --release", reason: Reason("flags", None)),
    )
  let assert Ok(_) =
    decide(
      w,
      "deploy-9/deploy",
      world.bia,
      vocabulary.Reject(Reason("not yet", None)),
    )
  // An approval records a future action: nothing ran.
  assert status(w, "deploy-9/migrate") == "accepted"
  assert ran(w) == []
  let assert Ok(revised) =
    revise(
      w,
      plans(),
      "deploy-9",
      world.bia,
      add("smoke", decisions.After(named("build")), "smoke test"),
    )
  assert occurrence.standing(decisions.plan_shown(revised)).0
    == [named("migrate"), named("build"), named("smoke"), named("deploy")]
  // The added command is Bia's own act, so she may not approve it alone.
  let added = world.read(w, commands(), "deploy-9/smoke")
  assert added.recommendation.by == vocabulary.Person("bia")
  assert decide(w, "deploy-9/smoke", world.bia, Approve)
    == Error(decisions.NotEligible)
  let assert Ok(closed) =
    close(w, plans(), "deploy-9", world.bia, decisions.ApprovePlan)
  // Approved, it waits for smoke.
  assert occurrence.status_name(closed.status) == "accepted"
  follow(w, plans())
  assert runs(w) == 0
  let assert Ok(_) = decide(w, "deploy-9/smoke", world.felipe, Approve)
  follow(w, plans())
  follow(w, plans())
  assert runs(w) == 1
  assert ran(w)
    == [
      "migrate: migrate db",
      "build: build app --release",
      "smoke: smoke test",
    ]
  assert occurrence.status_name(plan_of(w, plans(), "deploy-9").status)
    == "released"
  assert list.map(["migrate", "build", "smoke", "deploy"], fn(item) {
      status(w, "deploy-9/" <> item)
    })
    == ["released", "released", "released", "rejected"]
  // Each kept item was released under the plan's release key.
  let assert occurrence.Released(key:, ..) =
    world.read(w, commands(), "deploy-9/smoke").status
  assert key == "release:deploy-9/"
  let assert Ok(changes) =
    world.in_tx(w, decisions.diff(plans(), _, bundle: "deploy-9"))
  assert changes
    == [
      decisions.Change(named("migrate"), Proposed, Kept),
      decisions.Change(named("build"), Proposed, Corrected),
      decisions.Change(named("smoke"), Added("bia"), Kept),
      decisions.Change(named("deploy"), Proposed, Removed),
    ]
  world.invariants_hold(w, audits(plans()))
}

/// Every item is decided before the plan is approved: the close releases
/// it at once, and a finish after it writes nothing.
pub fn the_last_item_before_the_close_releases_at_the_close_test() {
  let w = world.new()
  deploy_9(w)
  let assert Ok(_) = decide(w, "deploy-9/migrate", world.bia, Approve)
  let assert Ok(_) = decide(w, "deploy-9/build", world.bia, Approve)
  let assert Ok(_) = decide(w, "deploy-9/deploy", world.bia, Approve)
  follow(w, plans())
  assert runs(w) == 0
  let assert Ok(closed) =
    close(w, plans(), "deploy-9", world.felipe, decisions.ApprovePlan)
  assert occurrence.status_name(closed.status) == "released"
  assert runs(w) == 1
  let before = plan_of(w, plans(), "deploy-9").entries
  let assert Ok(_) =
    world.in_tx(w, decisions.finish(plans(), _, bundle: "deploy-9"))
  follow(w, plans())
  assert plan_of(w, plans(), "deploy-9").entries == before
  assert runs(w) == 1
  world.invariants_hold(w, audits(plans()))
}

/// Worked example 4: the plan rejected outright. Its open command and its
/// accepted one end `expired` with `BundleEnded`; the rejected one keeps
/// its verdict; nothing runs.
pub fn a_plan_rejected_outright_ends_its_items_test() {
  let w = world.new()
  let assert Ok(_) =
    propose(w, plans(), "deploy-10", [
      #("drain", "drain node"),
      #("wipe", "wipe disk"),
      #("reboot", "reboot node"),
    ])
  let assert Ok(_) = decide(w, "deploy-10/drain", world.bia, Approve)
  let assert Ok(_) =
    decide(
      w,
      "deploy-10/wipe",
      world.bia,
      vocabulary.Reject(Reason("unsafe", None)),
    )
  let notices = list.length(memory.notices(w.db))
  let assert Ok(rejected) =
    close(
      w,
      plans(),
      "deploy-10",
      world.felipe,
      decisions.RejectPlan(Reason("wrong approach", None)),
    )
  assert occurrence.status_name(rejected.status) == "rejected"
  let assert occurrence.Expired(cause: vocabulary.BundleEnded) =
    world.read(w, commands(), "deploy-10/drain").status
  let assert occurrence.Expired(cause: vocabulary.BundleEnded) =
    world.read(w, commands(), "deploy-10/reboot").status
  assert status(w, "deploy-10/wipe") == "rejected"
  // The plan's notice and the open item's; the accepted one had its own.
  assert list.length(memory.notices(w.db)) == notices + 2
  follow(w, plans())
  assert runs(w) == 0
  assert decide(w, "deploy-10/reboot", world.bia, Approve)
    == Error(decisions.NotAwaiting)
  world.invariants_hold(w, audits(plans()))
}

/// A plan past its validity expires at its wake-up, and its open items
/// with it.
pub fn a_plan_that_expires_ends_its_items_test() {
  let w = world.new()
  let desk =
    plans_with(
      decisions.bundle_point("deploy.plan")
        |> decisions.bundle_valid_for(duration.hours(4)),
      ask_operators(),
    )
  let assert Ok(_) = propose(w, desk, "deploy-12", [#("migrate", "migrate db")])
  world.at(w, duration.hours(5))
  let delivered =
    world.deliver_due(w, [
      decisions.plan_waker(desk),
      decisions.waker(decisions.items_of(desk)),
    ])
  assert delivered >= 1
  let assert occurrence.Expired(cause: vocabulary.DeadlinePassed) =
    plan_of(w, desk, "deploy-12").status
  let assert occurrence.Expired(cause: vocabulary.BundleEnded) =
    world.read(w, commands(), "deploy-12/migrate").status
  world.invariants_hold(w, audits(desk))
}

/// The plan's policy proceeds after half an hour. Bia adds a command
/// first; once the policy approves the plan and every command is decided,
/// the plan runs with the revised list.
pub fn a_policy_that_proceeds_later_releases_the_revised_list_test() {
  let w = world.new()
  let later =
    policies.checked(
      version: 1,
      rules: [
        policy.When(policy.waited(30), policy.Proceed(policy.Never, None)),
      ],
      otherwise: AnyoneHolding("operators"),
    )
  let desk = plans_with(decisions.bundle_point("deploy.plan"), later)
  let assert Ok(_) = propose(w, desk, "deploy-9", [#("migrate", "migrate db")])
  let assert Ok(_) =
    revise(
      w,
      desk,
      "deploy-9",
      world.bia,
      add("smoke", decisions.AtEnd, "smoke test"),
    )
  let assert Ok(_) = decide(w, "deploy-9/migrate", world.felipe, Approve)
  let assert Ok(_) = decide(w, "deploy-9/smoke", world.felipe, Approve)
  world.at(w, duration.minutes(31))
  let _ =
    world.deliver_due(w, [
      decisions.plan_waker(desk),
      decisions.waker(decisions.items_of(desk)),
    ])
  assert runs(w) == 1
  assert ran(w) == ["migrate: migrate db", "smoke: smoke test"]
  world.invariants_hold(w, audits(desk))
}

/// A plan card shown before someone else revised the plan is stale.
pub fn a_card_shown_before_another_revision_is_stale_test() {
  let w = world.new()
  deploy_9(w)
  let assert Ok(ticket) =
    world.in_tx(w, fn(tx) {
      open_plan(plans(), tx, "deploy-9", world.bia)
      |> result.map(decisions.plan_ticket)
    })
  let assert Ok(_) =
    revise(
      w,
      plans(),
      "deploy-9",
      world.felipe,
      decisions.Move(named("deploy"), at: decisions.Before(named("migrate"))),
    )
  let stale = fn(body) {
    world.in_tx(w, fn(tx) {
      use card <- result.try(decisions.resume_plan(
        plans(),
        tx,
        ticket,
        by: world.bia,
      ))
      body(tx, card)
    })
  }
  assert stale(fn(tx, card) {
      decisions.close(plans(), tx, card, decisions.ApprovePlan)
      |> result.replace(Nil)
    })
    == Error(decisions.OutputChanged)
  assert stale(fn(tx, card) {
      decisions.revise(plans(), tx, card, decisions.DropItem(named("build")))
      |> result.replace(Nil)
    })
    == Error(decisions.OutputChanged)
  // Felipe's own card stays good after his revision.
  let assert Ok(closed) =
    close(w, plans(), "deploy-9", world.felipe, decisions.ApprovePlan)
  assert occurrence.standing(closed).0
    == [named("deploy"), named("migrate"), named("build")]
}

/// An edit the declaration does not allow is refused, as data.
pub fn an_edit_the_declaration_forbids_is_refused_test() {
  let w = world.new()
  let desk =
    plans_with(
      decisions.bundle_point("deploy.plan")
        |> decisions.editable([decisions.Moving]),
      ask_operators(),
    )
  let assert Ok(_) =
    propose(w, desk, "deploy-9", [
      #("migrate", "migrate db"),
      #("build", "build"),
    ])
  let refused = fn(edit) {
    Error(decisions.BadBundle(
      bundle: "deploy-9",
      fault: decisions.NotEditable(edit),
    ))
  }
  assert revise(
      w,
      desk,
      "deploy-9",
      world.bia,
      add("smoke", decisions.AtEnd, "x"),
    )
    |> result.replace(Nil)
    == refused(decisions.Adding)
  assert revise(
      w,
      desk,
      "deploy-9",
      world.bia,
      decisions.DropItem(named("build")),
    )
    |> result.replace(Nil)
    == refused(decisions.Dropping)
  let assert Ok(_) =
    revise(
      w,
      desk,
      "deploy-9",
      world.bia,
      decisions.Move(named("build"), at: decisions.Before(named("migrate"))),
    )
  assert decisions.disposition(refused(decisions.Adding) |> unwrap_refusal)
    == decisions.Final
}

fn unwrap_refusal(result: Result(Nil, decisions.Refusal)) -> decisions.Refusal {
  let assert Error(refusal) = result
  refusal
}

/// A proposal, a revision and a close delivered again write nothing.
pub fn a_redelivery_writes_nothing_test() {
  let w = world.new()
  deploy_9(w)
  let rows = fn() { memory.entries(w.db, "deploy-9/") |> list.length }
  let before = rows()
  deploy_9(w)
  assert rows() == before
  let smoke = add("smoke", decisions.AtEnd, "smoke test")
  let assert Ok(card) = revise(w, plans(), "deploy-9", world.bia, smoke)
  let once = rows()
  // The same revision, delivered again on the same card.
  let again = fn() {
    world.in_tx(w, fn(tx) {
      use card <- result.try(decisions.resume_plan(
        plans(),
        tx,
        decisions.plan_ticket(card),
        by: world.bia,
      ))
      decisions.revise(plans(), tx, card, smoke)
    })
  }
  let assert Ok(_) = again()
  assert rows() == once
  let assert Ok(_) =
    propose(w, plans(), "deploy-9", [#("migrate", "migrate db")])
  assert rows() == once
  // Another validator adding the same item is refused.
  assert revise(w, plans(), "deploy-9", world.felipe, smoke)
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "deploy-9",
      fault: decisions.Listed("smoke"),
    ))
  // Every item of a plan desk has arrived, so none can be dropped.
  assert revise(
      w,
      plans(),
      "deploy-9",
      world.bia,
      decisions.DropItem(named("build")),
    )
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "deploy-9",
      fault: decisions.Arrived("build"),
    ))
}

/// The item desk admits nothing by itself.
pub fn the_item_desk_admits_no_item_test() {
  let w = world.new()
  assert world.in_tx(w, decisions.recommend(commands(), _, proposal("x")))
    |> result.replace(Nil)
    == Error(decisions.ItemsOfAPlan)
  assert world.in_tx(w, decisions.recommend_once(
      commands(),
      _,
      key: "solo",
      proposal: proposal("x"),
    ))
    |> result.replace(Nil)
    == Error(decisions.ItemsOfAPlan)
  let assert Ok(bundle) = vocabulary.bundle(key: "deploy-9")
  assert world.in_tx(w, decisions.recommend_member(
      commands(),
      _,
      of: bundle,
      item: named("migrate"),
      proposal: proposal("x"),
    ))
    |> result.replace(Nil)
    == Error(decisions.ItemsOfAPlan)
  assert propose(w, plans(), "deploy-9", [])
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "deploy-9",
      fault: decisions.Malformed(vocabulary.EmptyBundle),
    ))
  assert propose(w, plans(), "deploy-9", [#("a", "x"), #("a", "y")])
    |> result.replace(Nil)
    == Error(decisions.BadBundle(
      bundle: "deploy-9",
      fault: decisions.RepeatedItem("a"),
    ))
}

/// A bundle admitted under 0.3, members and no plan, takes no plan.
pub fn a_bundle_from_before_plans_is_refused_test() {
  let w = world.new()
  let assert Ok(bundle) = vocabulary.bundle(key: "deploy-13")
  let head =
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
      bundle: option.Some(bundle),
    )
  let assert Ok(Nil) =
    world.in_tx(w, fn(tx) {
      memory.port().append(tx, "deploy-13/migrate", head, [
        store.Stored(seq: 1, at: world.t0(), kind: "recommended", event: "{}"),
      ])
    })
  let predates =
    Error(decisions.BadBundle(
      bundle: "deploy-13",
      fault: decisions.PredatesPlans,
    ))
  assert propose(w, plans(), "deploy-13", [#("migrate", "migrate db")])
    |> result.replace(Nil)
    == predates
  assert decisions.disposition(decisions.BadBundle(
      bundle: "deploy-13",
      fault: decisions.PredatesPlans,
    ))
    == decisions.Poisoned
}

/// The tally of three plans: `deploy-9` approved as modified, `deploy-11`
/// approved as proposed, `deploy-10` rejected outright.
pub fn the_bundle_tally_counts_three_plans_test() {
  let w = world.new()
  // deploy-9, as in worked example 1.
  deploy_9(w)
  let assert Ok(_) = decide(w, "deploy-9/migrate", world.bia, Approve)
  let assert Ok(_) =
    decide(
      w,
      "deploy-9/build",
      world.bia,
      Correct(output: "build app --release", reason: Reason("flags", None)),
    )
  let assert Ok(_) =
    decide(
      w,
      "deploy-9/deploy",
      world.bia,
      vocabulary.Reject(Reason("no", None)),
    )
  let assert Ok(_) =
    revise(
      w,
      plans(),
      "deploy-9",
      world.bia,
      add("smoke", decisions.After(named("build")), "smoke test"),
    )
  let assert Ok(_) = decide(w, "deploy-9/smoke", world.felipe, Approve)
  let assert Ok(_) =
    close(w, plans(), "deploy-9", world.bia, decisions.ApprovePlan)
  // deploy-11, as proposed.
  let assert Ok(_) =
    propose(w, plans(), "deploy-11", [
      #("migrate", "migrate db"),
      #("build", "build app"),
      #("deploy", "deploy app"),
    ])
  list.each(["migrate", "build", "deploy"], fn(item) {
    let assert Ok(_) = decide(w, "deploy-11/" <> item, world.bia, Approve)
  })
  let assert Ok(_) =
    close(w, plans(), "deploy-11", world.bia, decisions.ApprovePlan)
  // deploy-10, rejected outright.
  let assert Ok(_) =
    propose(w, plans(), "deploy-10", [#("drain", "drain"), #("wipe", "wipe")])
  let assert Ok(_) = decide(w, "deploy-10/drain", world.bia, Approve)
  let assert Ok(_) =
    close(
      w,
      plans(),
      "deploy-10",
      world.felipe,
      decisions.RejectPlan(Reason("wrong approach", None)),
    )
  let assert Ok(bundles) =
    world.in_tx(w, fn(tx) {
      list.try_map(["deploy-9", "deploy-11", "deploy-10"], fn(key) {
        decisions.read_bundle(plans(), tx, bundle: key)
      })
    })
  let assert [#(by, tally)] = learning.bundle_tally(bundles)
  assert by == Rules("planner", "1")
  assert tally
    == learning.BundleTally(
      plans: 3,
      as_proposed: 1,
      as_modified: 1,
      rejected: 1,
      proposed: 6,
      kept: 4,
      corrected: 1,
      removed: 1,
      added: 1,
    )
  let assert Ok(precision) = learning.bundle_precision(tally)
  let assert Ok(recall) = learning.bundle_recall(tally)
  assert string.inspect(#(precision, recall))
    == string.inspect(#(4.0 /. 6.0, 5.0 /. 6.0))
  assert learning.bundle_precision(learning.no_bundles) == Error(Nil)
  world.invariants_hold(w, audits(plans()))
}

/// The plan's record holds every revision as a `revised` entry, and an
/// approval after it approves the revised list.
pub fn a_revision_is_recorded_on_the_plan_test() {
  let w = world.new()
  deploy_9(w)
  let assert Ok(_) =
    revise(
      w,
      plans(),
      "deploy-9",
      world.bia,
      decisions.Move(named("deploy"), at: decisions.After(named("migrate"))),
    )
  let plan = plan_of(w, plans(), "deploy-9")
  assert list.filter_map(plan.entries, fn(e) {
      case e.event {
        entry.Revised(by:, output:) -> Ok(#(by, output))
        _ -> Error(Nil)
      }
    })
    == [#("bia", [named("migrate"), named("deploy"), named("build")])]
  // A revision is nobody's approval, and Bia may still approve the plan.
  assert occurrence.approvals(plan) == []
  let assert Ok(closed) =
    close(w, plans(), "deploy-9", world.bia, decisions.ApprovePlan)
  assert occurrence.status_name(closed.status) == "accepted"
  assert decisions.notified(
    commands(),
    occurrence.Accepted("x", occurrence.ByPolicy(1)),
  )
}
