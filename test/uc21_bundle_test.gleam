//// Use case 21: one recommendation, several commands. A model proposes a
//// deployment as an ordered list of named commands; each command is data,
//// a value of the application's `Command` type. One operator judges the
//// whole list in one verdict: keeps or corrects each command, removes one,
//// adds one the model missed, and approves or rejects. Nothing runs while
//// the list is judged; the occurrence's one release hands the approved
//// list to the gated tool, and the system learns from the difference
//// between the recommended and the released list.

import decisions.{type Desk, type Point, Gated}
import decisions/bundle.{
  type Bundle, Added, Corrected, ItemDiff, Kept, Removed, RepeatedItem,
}
import decisions/entry
import decisions/fact.{type Key}
import decisions/learning.{BundleTally}
import decisions/memory.{type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{Always, AnyoneHolding, Ask, Never, Proceed, When}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Item, Approve, Correct, Manifest, Reason, Recommendation, Reject,
  RuleFired, Rules, Trigger,
}
import decisions/wire
import gleam/float
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import json/blueprint/codec
import json/blueprint/number.{type Number}
import json/blueprint/value
import support/policies
import support/world.{type World}

/// What the deployment tool can be told to do. A command describes an
/// action to run later; nothing runs while the list is judged.
pub type Command {
  Run(script: String)
  IssueInvoice(to: String, amount: Number)
}

fn command_codec() -> wire.Codec(Command) {
  wire.codec(
    codec.union({
      use run <- codec.variant("run", of: codec.string(), construct: Run)
      use invoice <- codec.variant(
        "issue_invoice",
        of: {
          use to <- codec.field(
            "to",
            codec.string(),
            get: fn(i: #(String, Number)) { i.0 },
          )
          use amount <- codec.field("amount", codec.number(), get: fn(i) { i.1 })
          codec.success(#(to, amount))
        },
        construct: fn(pair: #(String, Number)) { IssueInvoice(pair.0, pair.1) },
      )
      codec.match(fn(command) {
        case command {
          Run(script) -> run(script)
          IssueInvoice(to, amount) -> invoice(#(to, amount))
        }
      })
    }),
  )
}

fn largest_invoice() -> Key(Float) {
  fact.number("largest_invoice")
}

/// The deployment point: its output is a bundle of commands, and the
/// policy may read the largest invoice the list would issue.
fn point() -> Point(Bundle(Command)) {
  decisions.bundle_point("deploy.plan", of: command_codec())
  |> decisions.fact(largest_invoice(), fn(plan: Bundle(Command)) {
    bundle.items(plan)
    |> list.fold(0.0, fn(largest, item) {
      case item.1 {
        IssueInvoice(amount:, ..) ->
          float.max(largest, number.to_float(amount) |> result.unwrap(0.0))
        Run(_) -> largest
      }
    })
  })
}

/// Any invoice of 1000 or more asks finance; every other plan asks the
/// operators.
fn desk() -> Desk(Bundle(Command), Tx) {
  decisions.desk(
    point(),
    drives: fn(_) {
      Gated(name: "deployer", guard: fn(_, _) { Ok([]) }, execute: fn(tx, out) {
        Ok(world.push(
          tx,
          "deployed",
          string.join(
            list.map(bundle.items(decisions.output(out)), fn(item) {
              vocabulary.item_name(item.0) <> "=" <> show(item.1)
            }),
            ",",
          ),
        ))
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [
          When(
            policy.at_least(largest_invoice(), 1000.0),
            Ask(AnyoneHolding("finance")),
          ),
        ],
        otherwise: AnyoneHolding("operators"),
      ))
    },
    over: memory.port(),
  )
}

/// The same point, with a policy that proceeds without a person.
fn proceeding_desk() -> Desk(Bundle(Command), Tx) {
  decisions.desk(
    point(),
    drives: fn(_) {
      Gated(name: "deployer", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [When(Always, Proceed(Never, None))],
        otherwise: AnyoneHolding("nobody"),
      ))
    },
    over: memory.port(),
  )
}

fn show(command: Command) -> String {
  case command {
    Run(script) -> script
    IssueInvoice(to, amount) ->
      "invoice " <> to <> " " <> number.to_string(amount)
  }
}

fn named(name: String) -> Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn plan(items: List(#(String, Command))) -> Bundle(Command) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

fn amount(text: String) -> Number {
  let assert Ok(parsed) = number.parse(text, number.default_limits())
  parsed
}

fn proposal(
  key: String,
  output: Bundle(Command),
) -> decisions.Proposal(Bundle(Command)) {
  decisions.proposal(
    trigger: Trigger(kind: "build", id: key),
    about: world.ana,
    context: Manifest(refs: [], renderer: "deploy-1"),
    recommending: Recommendation(
      output:,
      by: Rules("deploy-model", "1"),
      explanation: RuleFired("plan"),
      signals: [],
      reads: [],
    ),
  )
}

fn deploy_9() -> Bundle(Command) {
  plan([
    #("migrate", Run("migrate")),
    #("build", Run("build")),
    #("deploy", Run("deploy")),
  ])
}

/// The operator's list for deploy-9: build corrected, deploy removed,
/// smoke added after build.
fn deploy_9_final() -> Bundle(Command) {
  plan([
    #("migrate", Run("migrate")),
    #("build", Run("build --release")),
    #("smoke", Run("smoke")),
  ])
}

fn recommend(w: World, d, key: String, output) -> Occurrence(Bundle(Command)) {
  let assert Ok(known) =
    world.in_tx(w, decisions.recommend_once(
      d,
      _,
      key:,
      proposal: proposal(key, output),
    ))
  known
}

fn judge(
  w: World,
  key: String,
  final: Bundle(Command),
  reasons: List(#(String, String)),
) -> Result(Occurrence(Bundle(Command)), decisions.Refusal) {
  world.in_tx(w, fn(tx) {
    use card <- result.try(
      decisions.open(
        desk(),
        tx,
        occurrence: key,
        by: world.felipe,
        latest: fn(ref) { ref.revision },
      ),
    )
    decisions.decide_bundle(
      desk(),
      tx,
      card,
      final:,
      reasons: list.map(reasons, fn(pair) {
        #(named(pair.0), Reason(category: pair.1, note: None))
      }),
    )
  })
}

fn reject(w: World, key: String) -> Occurrence(Bundle(Command)) {
  let assert Ok(known) =
    world.in_tx(w, fn(tx) {
      use card <- result.try(
        decisions.open(
          desk(),
          tx,
          occurrence: key,
          by: world.felipe,
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.decide(
        desk(),
        tx,
        card,
        Reject(Reason(category: "wrong_approach", note: None)),
      )
    })
  known
}

// -- The worked example ------------------------------------------------------------

pub fn the_worked_example_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-9", deploy_9())
  let assert Ok(judged) =
    judge(w, "deploy-9", deploy_9_final(), [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
  // The record: the recommendation, one decided entry correcting the output
  // to the final list with three item reasons, and one release.
  let assert occurrence.Released(final:, ..) = judged.status
  assert final == deploy_9_final()
  let decided =
    list.filter_map(judged.entries, fn(e) {
      case e.event {
        entry.Decided(verdict:, reasons:, ..) -> Ok(#(verdict, reasons))
        _ -> Error(Nil)
      }
    })
  assert decided
    == [
      #(Correct(deploy_9_final(), Reason("revised", None)), [
        #("build", Reason("needs the release flag", None)),
        #("deploy", Reason("deploys tomorrow", None)),
        #("smoke", Reason("missed the smoke test", None)),
      ]),
    ]
  assert list.count(judged.entries, fn(e) { entry.kind(e.event) == "released" })
    == 1
  // The tool received the final list, once.
  assert world.all(w.db, "deployed")
    == ["migrate=migrate,build=build --release,smoke=smoke"]
  // The item reasons are readable from the occurrence.
  assert occurrence.item_reasons(judged)
    == [
      #(named("build"), Reason("needs the release flag", None)),
      #(named("deploy"), Reason("deploys tomorrow", None)),
      #(named("smoke"), Reason("missed the smoke test", None)),
    ]
  // The diff reads migrate kept, build corrected, deploy removed, smoke
  // added; nothing moved.
  assert bundle.diff(deploy_9(), final)
    == [
      ItemDiff(named("migrate"), Kept(Run("migrate")), moved: False),
      ItemDiff(
        named("build"),
        Corrected(from: Run("build"), to: Run("build --release")),
        moved: False,
      ),
      ItemDiff(named("smoke"), Added(Run("smoke")), moved: False),
      ItemDiff(named("deploy"), Removed(Run("deploy")), moved: False),
    ]
  world.invariants_hold(w, [testing.audit_record(desk())])
}

pub fn a_list_approved_as_proposed_is_an_approval_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-11", deploy_9())
  let assert Ok(judged) = judge(w, "deploy-11", deploy_9(), [])
  let assert [#("felipe", Approve)] = occurrence.verdicts(judged)
  let assert occurrence.Released(..) = judged.status
  assert occurrence.item_reasons(judged) == []
  let assert [#(_, tally)] = learning.bundle_tally([judged])
  assert tally.proposed == 1
  assert tally.as_proposed == 1
  assert tally.modified == 0
  assert tally.kept == 3
}

pub fn a_list_rejected_outright_releases_nothing_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-10", deploy_9())
  let rejected = reject(w, "deploy-10")
  let assert occurrence.Rejected(..) = rejected.status
  assert world.all(w.db, "deployed") == []
  let assert [#(_, tally)] = learning.bundle_tally([rejected])
  assert tally
    == BundleTally(
      proposed: 1,
      as_proposed: 0,
      modified: 0,
      rejected: 1,
      items_proposed: 0,
      kept: 0,
      corrected: 0,
      removed: 0,
      added: 0,
      moved: 0,
    )
}

pub fn a_move_marks_only_the_minimal_moved_item_test() {
  let recommended =
    plan([
      #("a", Run("a")),
      #("b", Run("b")),
      #("c", Run("c")),
      #("d", Run("d")),
    ])
  // d moved to the front; a, b and c keep their order.
  let final =
    plan([
      #("d", Run("d")),
      #("a", Run("a")),
      #("b", Run("b")),
      #("c", Run("c")),
    ])
  assert bundle.diff(recommended, final)
    == [
      ItemDiff(named("d"), Kept(Run("d")), moved: True),
      ItemDiff(named("a"), Kept(Run("a")), moved: False),
      ItemDiff(named("b"), Kept(Run("b")), moved: False),
      ItemDiff(named("c"), Kept(Run("c")), moved: False),
    ]
  // A move alone is a modification, judged as a correction.
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-12", recommended)
  let assert Ok(judged) = judge(w, "deploy-12", final, [#("d", "first")])
  let assert [#(_, tally)] = learning.bundle_tally([judged])
  assert tally.modified == 1
  assert tally.kept == 4
  assert tally.moved == 1
}

pub fn a_policy_reads_a_fact_of_the_whole_list_test() {
  let w = world.new()
  let small =
    plan([
      #("build", Run("build")),
      #("bill", IssueInvoice("clinica-x", amount("200.00"))),
    ])
  let large =
    plan([
      #("build", Run("build")),
      #("bill", IssueInvoice("clinica-x", amount("200.00"))),
      #("bill-2", IssueInvoice("clinica-y", amount("1500.00"))),
    ])
  let small_one = recommend(w, desk(), "plan-small", small)
  let large_one = recommend(w, desk(), "plan-large", large)
  assert small_one.status == occurrence.Awaiting(AnyoneHolding("operators"))
  assert large_one.status == occurrence.Awaiting(AnyoneHolding("finance"))
}

pub fn a_reason_for_an_unknown_item_is_refused_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-13", deploy_9())
  assert judge(w, "deploy-13", deploy_9_final(), [#("rollback", "why not")])
    == Error(decisions.UnknownItem("rollback"))
  // Nothing was written: the occurrence still waits.
  let assert Ok(still) = world.in_tx(w, decisions.read(desk(), _, "deploy-13"))
  let assert occurrence.Awaiting(..) = still.status
}

pub fn a_reason_given_twice_is_refused_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-14", deploy_9())
  assert judge(w, "deploy-14", deploy_9_final(), [
      #("build", "flag"),
      #("build", "again"),
    ])
    == Error(decisions.ReasonGivenTwice("build"))
}

pub fn a_raw_correction_is_still_allowed_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-15", deploy_9())
  let assert Ok(judged) =
    world.in_tx(w, fn(tx) {
      use card <- result.try(
        decisions.open(
          desk(),
          tx,
          occurrence: "deploy-15",
          by: world.felipe,
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.decide(
        desk(),
        tx,
        card,
        Correct(deploy_9_final(), Reason("revised", None)),
      )
    })
  let assert occurrence.Released(final:, ..) = judged.status
  assert final == deploy_9_final()
  assert occurrence.item_reasons(judged) == []
}

// -- The value -------------------------------------------------------------------

pub fn new_refuses_a_repeated_name_test() {
  assert bundle.new([#(named("a"), Run("a")), #(named("a"), Run("b"))])
    == Error(RepeatedItem("a"))
  let assert Ok(empty) = bundle.new([])
  assert bundle.items(empty) == []
}

pub fn the_codec_keeps_order_and_exact_numbers_test() {
  let of = bundle.codec(command_codec())
  let original =
    plan([
      #("zeta", Run("first")),
      #("alpha", IssueInvoice("clinica-x", amount("12345678901234567.89"))),
      #("mid", Run("last")),
    ])
  let assert Ok(written) = wire.encode(of, original)
  let text = value.to_string(written)
  assert string.contains(text, "12345678901234567.89")
  assert text
    == "[{\"item\":\"zeta\",\"command\":{\"tag\":\"run\",\"value\":\"first\"}},{\"item\":\"alpha\",\"command\":{\"tag\":\"issue_invoice\",\"value\":{\"to\":\"clinica-x\",\"amount\":12345678901234567.89}}},{\"item\":\"mid\",\"command\":{\"tag\":\"run\",\"value\":\"last\"}}]"
  assert wire.decode(of, written) == Ok(original)
}

pub fn the_codec_refuses_a_repeated_or_invalid_name_test() {
  let of = bundle.codec(command_codec())
  let read = fn(text) {
    let assert Ok(raw) = value.parse(text, value.unlimited())
    wire.decode(of, raw)
  }
  let assert Error(_) =
    read(
      "[{\"item\":\"a\",\"command\":{\"tag\":\"run\",\"value\":\"x\"}},{\"item\":\"a\",\"command\":{\"tag\":\"run\",\"value\":\"y\"}}]",
    )
  let assert Error(_) =
    read("[{\"item\":\"a/b\",\"command\":{\"tag\":\"run\",\"value\":\"x\"}}]")
  let assert Error(_) =
    read("[{\"item\":\"\",\"command\":{\"tag\":\"run\",\"value\":\"x\"}}]")
}

/// A `recommended` entry written by 0.3 carried a `bundle` member. It still
/// decodes; the member is not read.
pub fn a_recommended_entry_written_by_0_3_still_decodes_test() {
  let codec = wire.text()
  let written =
    entry.Entry(
      seq: 1,
      at: world.t0(),
      event: entry.Recommended(
        point: "expense.line",
        trigger: Trigger("report", "report-7"),
        parent: None,
        subject: world.ana,
        requester: None,
        context: Manifest([], "expense-1"),
        recommendation: Recommendation(
          "l1: 30.00",
          Rules("expense-model", "1"),
          RuleFired("line"),
          [],
          [],
        ),
        valid_until: None,
      ),
    )
  let assert Ok(stored) = entry.to_stored(written, codec)
  let old =
    store.Stored(
      ..stored,
      event: string.drop_end(stored.event, 1)
        <> ",\"bundle\":{\"key\":\"report-7\",\"size\":3}}",
    )
  assert string.contains(old.event, "\"bundle\"")
  assert entry.from_stored(old, codec) == Ok(written)
}

// -- The tally -------------------------------------------------------------------

pub fn the_tally_over_three_proposals_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-9", deploy_9())
  let assert Ok(nine) =
    judge(w, "deploy-9", deploy_9_final(), [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
  let eleven =
    recommend(
      w,
      proceeding_desk(),
      "deploy-11",
      plan([
        #("migrate", Run("migrate")),
        #("build", Run("build")),
        #("deploy", Run("deploy")),
      ]),
    )
  let _ = recommend(w, desk(), "deploy-10", deploy_9())
  let ten = reject(w, "deploy-10")
  let assert [#(by, tally)] = learning.bundle_tally([nine, eleven, ten])
  assert by == Rules("deploy-model", "1")
  assert tally
    == BundleTally(
      proposed: 3,
      as_proposed: 1,
      modified: 1,
      rejected: 1,
      items_proposed: 6,
      kept: 4,
      corrected: 1,
      removed: 1,
      added: 1,
      moved: 0,
    )
  assert learning.bundle_precision(tally) == Ok(4.0 /. 6.0)
  assert learning.bundle_recall(tally) == Ok(5.0 /. 6.0)
  // A waiting proposal counts only as proposed.
  let waiting = recommend(w, desk(), "deploy-16", deploy_9())
  let assert [#(_, more)] = learning.bundle_tally([nine, eleven, ten, waiting])
  assert more == BundleTally(..tally, proposed: 4)
  // The plain tally counts the modified list as a disagreement.
  let assert [#(_, plain)] = learning.tally([nine, eleven, ten])
  assert plain.judged == 1
  assert plain.agreed == 0
  assert plain.rejected == 1
  assert learning.bundle_precision(
      BundleTally(..tally, items_proposed: 0, kept: 0),
    )
    == Error(Nil)
}
