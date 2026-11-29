//// Several actions from one recommendation. A model proposes a plan of
//// commands as one bundle at a plan desk: each command is an occurrence
//// of its own, judged on its own, and the plan, the ordered list, is
//// judged as a whole. An approved command is a recorded future action:
//// nothing runs until the plan is approved and every command decided,
//// and then the plan's tool runs once with the final commands, in order.
//// A person may add a command the model missed, move one, and approve or
//// reject the plan; what the plan became against what the model proposed
//// is what `learning.bundle_tally` counts.

// snips-start: bundle
import decisions
import decisions/learning
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, SomeoneElseHolding}
import decisions/vocabulary.{
  type Item, Approve, Correct, Manifest, ModelCall, Reason, Recommendation,
  RuleFired, Subject, Trigger,
}
import decisions/wire
import decisions_usage/clinic
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

/// The plan's tool receives the final commands, typed and in order.
fn run_plan() -> decisions.Gated(List(#(Item, String)), Tx) {
  decisions.Gated(
    name: "deploys",
    guard: fn(_, _) { Ok([]) },
    execute: fn(tx, released) {
      let ran =
        list.map(decisions.output(released), fn(pair: #(Item, String)) {
          pair.1
        })
      memory.put(tx, "ran:" <> decisions.occurrence_of(released), join(ran))
      Ok(Nil)
    },
  )
}

fn join(commands: List(String)) -> String {
  string.join(commands, "; ")
}

/// The plan desk: a command is judged by someone other than whoever added
/// it, the plan by any operator, and reviewers may add, move or drop.
pub fn plans() -> decisions.BundleDesk(List(#(Item, String)), Tx) {
  decisions.plan_desk(
    decisions.bundle_point("deploy.plan")
      |> decisions.editable([decisions.Adding, decisions.Moving]),
    items: decisions.point("deploy.command", wire.text())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    items_under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], SomeoneElseHolding("operators"))))
    },
    drives: fn(_) { run_plan() },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("operators"))))
    },
    over: memory.port(),
  )
}

fn command(output: String) -> decisions.Proposal(String) {
  decisions.proposal(
    trigger: Trigger(kind: "change", id: "change-9"),
    about: Subject(kind: "service", id: "billing"),
    context: Manifest(refs: [], renderer: "plan-1"),
    recommending: Recommendation(
      output:,
      by: ModelCall(configuration: "planner", version: "2"),
      explanation: RuleFired("one step, one command"),
      signals: [],
      reads: [],
    ),
  )
}

fn item(name: String) -> Item {
  // An item names a member within its bundle and holds no slash.
  let assert Ok(item) = vocabulary.item(name:)
  item
}

/// The model's plan: its commands, admitted with the plan in one
/// transaction.
pub fn propose(
  store: Memory,
  plan: String,
  commands: List(#(String, String)),
) -> Result(Nil, decisions.Refusal) {
  memory.transaction(store, decisions.propose(
    plans(),
    _,
    key: plan,
    items: list.map(commands, fn(pair) { #(item(pair.0), command(pair.1)) }),
  ))
  |> result.replace(Nil)
}

/// A person adds a command the model missed, after another one. It is
/// their own act: someone else approves it.
pub fn add(
  tx: Tx,
  plan: String,
  by validator: vocabulary.Validator,
  command name: String,
  after other: String,
  output output: String,
) -> Result(Nil, decisions.Refusal) {
  use card <- result.try(
    decisions.open_plan(
      plans(),
      tx,
      bundle: plan,
      by: validator,
      latest: fn(ref) { ref.revision },
    ),
  )
  decisions.revise(
    plans(),
    tx,
    card,
    decisions.Add(
      item(name),
      at: decisions.After(item(other)),
      output: decisions.addition(output, signals: []),
    ),
  )
  |> result.replace(Nil)
}

/// The plan's verdict: approve it as it stands, or reject it outright.
pub fn close(
  tx: Tx,
  plan: String,
  by validator: vocabulary.Validator,
  verdict verdict: decisions.PlanVerdict,
) -> Result(String, decisions.Refusal) {
  use card <- result.try(
    decisions.open_plan(
      plans(),
      tx,
      bundle: plan,
      by: validator,
      latest: fn(ref) { ref.revision },
    ),
  )
  use closed <- result.map(decisions.close(plans(), tx, card, verdict))
  occurrence.status_name(closed.status)
}

/// What follows every settlement of the commands' point and of the plan's:
/// the library's follower releases the plan once it is approved and every
/// command is decided. Wire it to both points' settlements.
pub fn settled(tx: Tx, id: String) -> Result(Nil, decisions.HandlerFailure) {
  decisions.follower(plans())(tx, id)
}

/// What the model got right and wrong, over these plans.
pub fn tally(
  tx: Tx,
  plans_: List(String),
) -> Result(learning.BundleTally, decisions.Refusal) {
  use read <- result.map(
    list.try_map(plans_, fn(plan) {
      decisions.read_bundle(plans(), tx, bundle: plan)
    }),
  )
  // One recommender here; `bundle_tally` keeps one tally per recommender.
  case learning.bundle_tally(read) {
    [#(_, tally), ..] -> tally
    [] -> learning.no_bundles
  }
}

// snips-end: bundle

/// The whole topic: the model proposes migrate, build and deploy. Bia
/// approves migrate, corrects build, rejects deploy and adds smoke after
/// build, which Caio approves; she approves the plan, which runs once,
/// after the last command is decided, with the final commands in order.
pub fn run() -> #(
  String,
  String,
  List(#(String, decisions.Origin, decisions.Outcome)),
  learning.BundleTally,
) {
  let store = memory.new()
  let bia = vocabulary.Validator(subject: "bia", holds: ["operators"])
  let caio = vocabulary.Validator(subject: "caio", holds: ["operators"])
  let assert Ok(Nil) =
    propose(store, "deploy-9", [
      #("migrate", "migrate db"),
      #("build", "build app"),
      #("deploy", "deploy app"),
    ])
  // A runtime hands each settlement to the follower in a transaction of
  // its own, after the verdict committed.
  let follow = fn(id) {
    let assert Ok(Nil) = memory.transaction(store, settled(_, id))
    Nil
  }
  let decide = fn(name, by, verdict) {
    let id = "deploy-9/" <> name
    let assert Ok(_) =
      memory.transaction(store, fn(tx) {
        use card <- result.try(
          decisions.open(
            decisions.items_of(plans()),
            tx,
            occurrence: id,
            by:,
            latest: fn(ref) { ref.revision },
          ),
        )
        decisions.decide(decisions.items_of(plans()), tx, card, verdict)
      })
    follow(id)
  }
  decide("migrate", bia, Approve)
  decide(
    "build",
    bia,
    Correct(output: "build app --release", reason: Reason("flags", None)),
  )
  decide("deploy", bia, vocabulary.Reject(Reason("not_yet", None)))
  let assert Ok(Nil) =
    memory.transaction(store, add(
      _,
      "deploy-9",
      by: bia,
      command: "smoke",
      after: "build",
      output: "smoke test",
    ))
  let assert Ok(approved) =
    memory.transaction(store, close(
      _,
      "deploy-9",
      by: bia,
      verdict: decisions.ApprovePlan,
    ))
  // Approved, the plan waits for smoke; Caio's approval releases it.
  decide("smoke", caio, Approve)
  let assert Ok(ran) =
    memory.transaction(store, fn(tx) { Ok(memory.get(tx, "ran:deploy-9/")) })
  let assert Ok(ran) = ran
  let assert Ok(changes) =
    memory.transaction(store, decisions.diff(plans(), _, bundle: "deploy-9"))
  let assert Ok(counted) = memory.transaction(store, tally(_, ["deploy-9"]))
  #(
    approved <> " then " <> ran,
    ran,
    list.map(changes, fn(change) {
      #(vocabulary.item_name(change.item), change.origin, change.outcome)
    }),
    counted,
  )
}
