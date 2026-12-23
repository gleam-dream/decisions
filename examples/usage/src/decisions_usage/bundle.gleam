//// Several commands from one recommendation. A model proposes a deployment
//// as an ordered list of named commands, each a value of the application's
//// `Command` type. One operator corrects a command, removes one, adds one
//// the model missed and approves the list in one verdict; the one release
//// hands the final list to the deployer, and the diff and the tally say
//// what the model got wrong and what it missed.

// snips-start: bundle
import decisions
import decisions/bundle.{type Bundle}
import decisions/fact
import decisions/learning
import decisions/memory.{type Tx}
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Ask, When}
import decisions/vocabulary.{
  Manifest, Reason, Recommendation, RuleFired, Rules, Subject, Trigger,
  Validator,
}
import decisions/wire
import decisions_usage/clinic
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec

/// What the deployer can be told to do. A command is data: nothing runs
/// while the list is judged.
pub type Command {
  Run(script: String)
  Migrate(steps: Int)
}

fn command() -> wire.Codec(Command) {
  wire.codec(
    codec.union({
      use run <- codec.variant("run", of: codec.string(), construct: Run)
      use migrate <- codec.variant(
        "migrate",
        of: codec.int(),
        construct: Migrate,
      )
      codec.match(fn(command) {
        case command {
          Run(script) -> run(script)
          Migrate(steps) -> migrate(steps)
        }
      })
    }),
  )
}

/// How many migration steps the whole list would run: a fact of the list,
/// which the policy reads.
fn migration_steps() -> fact.Key(Float) {
  fact.number("migration_steps")
}

/// A point whose output is a bundle of commands.
pub fn plans() -> decisions.Desk(Bundle(Command), decisions.Bundled, Tx) {
  decisions.desk(
    decisions.bundle_point("deploy.plan", of: command())
      |> decisions.fact(migration_steps(), fn(plan) {
        list.fold(bundle.items(plan), 0.0, fn(steps, item) {
          case item.1 {
            Migrate(steps: more) -> steps +. int.to_float(more)
            Run(_) -> steps
          }
        })
      }),
    drives: fn(_) {
      decisions.Gated(
        name: "deployer",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          // The deployer receives the final list, once.
          let names =
            list.map(bundle.items(decisions.output(released)), fn(item) {
              vocabulary.item_name(item.0)
            })
          memory.put(tx, "deployed", string.join(names, ","))
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      // A list that migrates five steps or more asks the DBAs.
      Ok(
        clinic.well_formed(policy.new(
          1,
          [
            When(
              policy.at_least(migration_steps(), 5.0),
              Ask(AnyoneHolding("dba")),
            ),
          ],
          AnyoneHolding("operators"),
        )),
      )
    },
    over: memory.port(),
  )
}

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn plan(items: List(#(String, Command))) -> Bundle(Command) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

/// The model proposes migrate, build, deploy; the operator corrects the
/// build, removes the deploy, adds a smoke test after the build, and
/// approves. It returns the diff, what was deployed, and the tally.
pub fn run() -> #(List(bundle.ItemDiff(Command)), String, learning.BundleTally) {
  let store = memory.new()
  let judged = deploy_9(store)
  let assert occurrence.Released(final: released, ..) = judged.status
  let assert Ok(deployed) =
    memory.transaction(store, fn(tx) { Ok(memory.get(tx, "deployed")) })
  let assert [#(_, tally)] = learning.bundle_tally([judged])
  #(
    bundle.diff(judged.recommendation.output, released),
    result.unwrap(deployed, ""),
    tally,
  )
}

fn deploy_9(store: memory.Memory) -> occurrence.Occurrence(Bundle(Command)) {
  let rita = Validator(subject: "rita", holds: ["operators"])
  let proposed =
    plan([
      #("migrate", Migrate(2)),
      #("build", Run("build")),
      #("deploy", Run("deploy")),
    ])
  let final =
    plan([
      #("migrate", Migrate(2)),
      #("build", Run("build --release")),
      #("smoke", Run("smoke")),
    ])
  let assert Ok(_) =
    memory.transaction(store, decisions.recommend_once(
      plans(),
      _,
      key: clinic.key("deploy-9"),
      expectation: decisions.expectation(
        trigger: Trigger(kind: "build", id: "9"),
        about: Subject(kind: "service", id: "api"),
        recommend_by: decisions.Within(duration.hours(24)),
        tries: clinic.tries(3),
      ),
      proposal: decisions.proposal(
        context: Manifest(refs: [], renderer: "deploy-1"),
        recommending: Recommendation(
          output: proposed,
          by: Rules("deploy-planner", "1"),
          explanation: RuleFired("plan"),
          signals: [],
          reads: vocabulary.no_reads,
        ),
      ),
    ))
  let assert Ok(judged) =
    decisions.give(
      plans(),
      in: memory.transaction(store, _),
      lift: fn(refusal) { refusal },
      act: fn(tx) {
        use card <- result.map(
          decisions.open(
            plans(),
            tx,
            occurrence: clinic.key("deploy-9"),
            by: rita,
            latest: fn(ref) { ref.revision },
          ),
        )
        // One atomic verdict: the final list and a reason per changed item.
        decisions.with_judgment(
          card,
          bundle.whole(decisions.judging(card), final:, reasons: [
            #(named("build"), Reason("needs the release flag", None)),
            #(named("deploy"), Reason("deploys tomorrow", None)),
            #(named("smoke"), Reason("missed the smoke test", None)),
          ]),
        )
      },
    )
  judged
}

// snips-end: bundle

// snips-start: bundle-replay
/// A second planner, scored item by item on the same recorded deployment
/// before it replaces the first. It returns the recorded tally and the
/// candidate's, counted by the same rules.
pub fn replay() -> #(learning.BundleTally, learning.BundleReplay) {
  let store = memory.new()
  let judged = deploy_9(store)
  let assert Ok(example) =
    learning.example(
      judged,
      as_of: memory.now(store),
      from: learning.Archive(
        render: fn(_) { Ok("deploy-1") },
        reads: fn(_) { [] },
        content: fn(_) { Ok("") },
      ),
    )
  // The candidate adds the release flag, but still deploys and still
  // misses the smoke test.
  let candidate =
    model.new(fn(_, _) {
      Ok(Recommendation(
        output: plan([
          #("migrate", Migrate(2)),
          #("build", Run("build --release")),
          #("deploy", Run("deploy")),
        ]),
        by: Rules("deploy-planner", "2"),
        explanation: RuleFired("plan"),
        signals: [],
        reads: vocabulary.no_reads,
      ))
    })
  let assert [#(_, recorded)] = learning.bundle_tally([judged])
  #(recorded, learning.bundle_replay([example], candidate))
}
// snips-end: bundle-replay
