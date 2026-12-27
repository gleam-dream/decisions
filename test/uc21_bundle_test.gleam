//// Use case 21: one recommendation, several commands. A model proposes a
//// deployment as an ordered list of named commands; each command is data,
//// a value of the application's `Command` type. One operator judges the
//// whole list in one verdict: keeps or corrects each command, removes one,
//// adds one the model missed, and approves or rejects. Nothing runs while
//// the list is judged; the occurrence's one release hands the approved
//// list to the gated tool, and the system learns from the difference
//// between the recommended and the released list.

import decisions.{type Bundled, type Desk, type Point, Gated}
import decisions/bundle.{
  type Bundle, Added, Corrected, Empty, ItemDiff, Kept, Removed, RepeatedItem,
}
import decisions/entry
import decisions/fact.{type Key}
import decisions/learning.{BundleTally}
import decisions/memory.{type Tx}
import decisions/occurrence.{type Occurrence, ItemReason}
import decisions/policy.{
  type Policy, Always, AnyoneHolding, Ask, Never, PerCent, Proceed, Several,
  When,
}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Item, Approve, Correct, Manifest, Reason, Recommendation, Reject,
  RuleFired, Rules, Trigger, Validator,
}
import decisions/wire
import gleam/float
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import json/blueprint/codec
import json/blueprint/number.{type Number}
import json/blueprint/value
import support/bundles.{bundle_of as plan, card, kinds, named}
import support/policies
import support/proposing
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
          use <- codec.record
          use to <- codec.field(
            "to",
            codec.string(),
            get: fn(i: #(String, Number)) { i.0 },
          )
          use amount <- codec.field("amount", codec.number(), get: fn(i) { i.1 })
          codec.build(fn(row) { #(to(row), amount(row)) })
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
fn point() -> Point(Bundle(Command), Bundled) {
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

const oscar = Validator(subject: "oscar", holds: ["operators"])

const otto = Validator(subject: "otto", holds: ["operators"])

const fiona = Validator(subject: "fiona", holds: ["finance"])

const rhea = Validator(subject: "rhea", holds: ["auditors"])

/// Any invoice of 1000 or more asks finance; every other plan asks
/// `otherwise`.
fn policy_of(otherwise) -> Policy {
  policies.checked(
    version: 1,
    rules: [
      When(
        policy.at_least(largest_invoice(), 1000.0),
        Ask(AnyoneHolding("finance")),
      ),
    ],
    otherwise:,
  )
}

fn desk_over(
  point: Point(Bundle(Command), Bundled),
  policy: Policy,
) -> Desk(Bundle(Command), Bundled, Tx) {
  decisions.desk(
    point,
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
    under: fn(_) { Ok(policy) },
    over: memory.port(),
  )
}

/// Any invoice of 1000 or more asks finance; every other plan asks the
/// operators.
fn desk() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(point(), policy_of(AnyoneHolding("operators")))
}

/// Two operators approve a plan without a large invoice.
fn two_operators() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(point(), policy_of(Several(2, AnyoneHolding("operators"))))
}

/// The same point, with a policy that proceeds without a person.
fn proceeding_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(
    point(),
    policies.checked(
      version: 1,
      rules: [When(Always, Proceed(Never, None))],
      otherwise: AnyoneHolding("nobody"),
    ),
  )
}

/// A point the policy releases on its own, every release sampled for a
/// review by the auditors.
fn sampled_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(
    point() |> decisions.reviewed_by("auditors"),
    policies.checked(
      version: 1,
      rules: [When(Always, Proceed(PerCent(100), None))],
      otherwise: AnyoneHolding("nobody"),
    ),
  )
}

fn show(command: Command) -> String {
  case command {
    Run(script) -> script
    IssueInvoice(to, amount) ->
      "invoice " <> to <> " " <> number.to_string(amount)
  }
}

fn amount(text: String) -> Number {
  let assert Ok(parsed) = number.parse(text, number.default_limits())
  parsed
}

fn proposal(
  key: String,
  output: Bundle(Command),
) -> proposing.Proposed(Bundle(Command)) {
  proposing.proposal(
    trigger: Trigger(kind: "build", id: key),
    about: world.ana,
    context: Manifest(refs: [], renderer: "deploy-1"),
    recommending: Recommendation(
      output:,
      by: Rules("deploy-model", "1"),
      explanation: RuleFired("plan"),
      signals: [],
      reads: vocabulary.no_reads,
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
    world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key:,
      proposal: proposal(key, output),
    ))
  known
}

fn reasons_of(
  reasons: List(#(String, String)),
) -> List(#(Item, vocabulary.Reason)) {
  list.map(reasons, fn(pair) {
    #(named(pair.0), Reason(category: pair.1, note: None))
  })
}

fn decide_on(
  w: World,
  d: Desk(Bundle(Command), Bundled, Tx),
  card: decisions.Card(Bundle(Command)),
  final: Bundle(Command),
  reasons: List(#(String, String)),
) -> Result(decisions.VerdictAnswer(Bundle(Command)), decisions.Refusal) {
  world.in_tx(w, decisions.decide_bundle(
    d,
    _,
    card,
    bundle.whole(decisions.judging(card), final:, reasons: reasons_of(reasons)),
  ))
}

fn judge(
  w: World,
  key: String,
  final: Bundle(Command),
  reasons: List(#(String, String)),
) -> Result(decisions.VerdictAnswer(Bundle(Command)), decisions.Refusal) {
  decide_on(w, desk(), card(w, desk(), key, world.felipe), final, reasons)
}

fn reject(w: World, key: String) -> Occurrence(Bundle(Command)) {
  let assert Ok(known) =
    world.in_tx(w, fn(tx) {
      use card <- result.try(decisions.open(
        desk(),
        tx,
        occurrence: proposing.key_of(key),
        by: world.felipe,
        latest: world.unchanged,
      ))
      decisions.reject_bundle(
        desk(),
        tx,
        card,
        reason: Reason(category: "wrong_approach", note: None),
        reasons: [],
      )
    })
  known
}

// -- The worked example ------------------------------------------------------------

pub fn the_worked_example_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-9", deploy_9())
  let assert Ok(decisions.VerdictStands(judged)) =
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
      #(Correct(deploy_9_final(), Reason(decisions.revised, None)), [
        #(named("build"), Reason("needs the release flag", None)),
        #(named("deploy"), Reason("deploys tomorrow", None)),
        #(named("smoke"), Reason("missed the smoke test", None)),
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
      ItemReason(
        "felipe",
        named("build"),
        Reason("needs the release flag", None),
      ),
      ItemReason("felipe", named("deploy"), Reason("deploys tomorrow", None)),
      ItemReason(
        "felipe",
        named("smoke"),
        Reason("missed the smoke test", None),
      ),
    ]
  // The diff reads migrate kept, build corrected, deploy removed, smoke
  // added; nothing moved.
  assert bundle.diff(deploy_9(), final)
    == [
      ItemDiff(named("migrate"), Kept(Run("migrate"), moved: False)),
      ItemDiff(
        named("build"),
        Corrected(from: Run("build"), to: Run("build --release"), moved: False),
      ),
      ItemDiff(named("smoke"), Added(Run("smoke"))),
      ItemDiff(named("deploy"), Removed(Run("deploy"))),
    ]
  world.invariants_hold(w, [testing.audit_record(desk())])
}

pub fn a_list_approved_as_proposed_is_an_approval_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-11", deploy_9())
  let assert Ok(decisions.VerdictStands(judged)) =
    judge(w, "deploy-11", deploy_9(), [])
  let assert [occurrence.Given(by: "felipe", verdict: Approve, ..)] =
    occurrence.verdicts(judged)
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
      unchecked: 0,
      items_proposed: 0,
      kept: 0,
      corrected: 0,
      removed: 0,
      added: 0,
      moved: 0,
      unverified: 0,
      denied: 0,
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
      ItemDiff(named("d"), Kept(Run("d"), moved: True)),
      ItemDiff(named("a"), Kept(Run("a"), moved: False)),
      ItemDiff(named("b"), Kept(Run("b"), moved: False)),
      ItemDiff(named("c"), Kept(Run("c"), moved: False)),
    ]
  // A move alone is a modification, judged as a correction; it needs no
  // reason.
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-12", recommended)
  let assert Ok(decisions.VerdictStands(judged)) =
    judge(w, "deploy-12", final, [])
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
  let shown = card(w, desk(), "deploy-13", world.felipe)
  let assert Ok(before) =
    world.in_tx(w, decisions.read(desk(), _, proposing.key_of("deploy-13")))
  assert decide_on(w, desk(), shown, deploy_9_final(), [
      #("rollback", "why not"),
    ])
    == Error(decisions.UnknownItem("rollback"))
  // The refused verdict wrote nothing.
  let assert Ok(after) =
    world.in_tx(w, decisions.read(desk(), _, proposing.key_of("deploy-13")))
  assert after.entries == before.entries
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

// -- The value -------------------------------------------------------------------

pub fn new_refuses_a_repeated_name_test() {
  assert bundle.new([#(named("a"), Run("a")), #(named("a"), Run("b"))])
    == Error(RepeatedItem("a"))
  assert bundle.new([]) == Error(Empty)
}

pub fn the_codec_keeps_order_and_exact_numbers_test() {
  let of = decisions.codec(point())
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

pub fn the_codec_refuses_a_repeated_or_empty_name_test() {
  let of = decisions.codec(point())
  let read = fn(text) {
    let assert Ok(raw) = value.parse(text, value.unlimited())
    wire.decode(of, raw)
  }
  let assert Error(_) =
    read(
      "[{\"item\":\"a\",\"command\":{\"tag\":\"run\",\"value\":\"x\"}},{\"item\":\"a\",\"command\":{\"tag\":\"run\",\"value\":\"y\"}}]",
    )
  // A slash is an ordinary character of a name.
  let assert Ok(_) =
    read("[{\"item\":\"a/b\",\"command\":{\"tag\":\"run\",\"value\":\"x\"}}]")
  let assert Error(_) =
    read("[{\"item\":\"\",\"command\":{\"tag\":\"run\",\"value\":\"x\"}}]")
  let assert Error(_) = read("[]")
}

/// A `recommended` entry with a `bundle` member still decodes; the member is
/// not read.
pub fn a_recommended_entry_written_by_0_3_still_decodes_test() {
  let codec = wire.text()
  let written =
    entry.Entry(
      seq: 1,
      at: world.t0(),
      event: entry.Recommended(
        point: "expense.line",
        parent: None,
        requester: None,
        context: Manifest([], "expense-1"),
        recommendation: Recommendation(
          "l1: 30.00",
          Rules("expense-model", "1"),
          RuleFired("line"),
          [],
          vocabulary.no_reads,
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

/// An item reason is stored under its item's name and read back through
/// `vocabulary.item`: a `decided` or `reviewed` entry whose reason names
/// no item does not decode, so no reason is dropped in silence.
pub fn an_item_reason_that_names_no_item_does_not_decode_test() {
  let codec = decisions.codec(point())
  let reasons = [#(named("build"), Reason("needs the release flag", None))]
  let entries = [
    entry.Entry(
      seq: 4,
      at: world.t0(),
      event: entry.Decided(
        by: "oscar",
        verdict: Approve,
        seen: 3,
        holds: ["operators"],
        reasons:,
        judged: [],
        surface: None,
      ),
    ),
    entry.Entry(
      seq: 7,
      at: world.t0(),
      event: entry.Reviewed(
        by: "rhea",
        verdict: Approve,
        reasons:,
        surface: None,
      ),
    ),
  ]
  list.each(entries, fn(written) {
    let assert Ok(stored) = entry.to_stored(written, codec)
    assert string.contains(stored.event, "\"item\":\"build\"")
    assert entry.from_stored(stored, codec) == Ok(written)
    let unnamed =
      store.Stored(
        ..stored,
        event: string.replace(
          stored.event,
          "\"item\":\"build\"",
          "\"item\":\"\"",
        ),
      )
    let assert Error(_) = entry.from_stored(unnamed, codec)
  })
}

// -- The tally -------------------------------------------------------------------

pub fn the_tally_over_three_proposals_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-9", deploy_9())
  let assert Ok(decisions.VerdictStands(nine)) =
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
      as_proposed: 0,
      modified: 1,
      rejected: 1,
      // deploy-11 was released by the policy with nobody's verdict: the
      // list is unchecked, not as proposed, and its three items are
      // unverified, not kept (ADR 0078, ADR 0080).
      unchecked: 1,
      items_proposed: 3,
      kept: 1,
      corrected: 1,
      removed: 1,
      added: 1,
      moved: 0,
      unverified: 3,
      denied: 0,
    )
  assert learning.bundle_precision(tally) == Ok(1.0 /. 3.0)
  assert learning.bundle_recall(tally) == Ok(2.0 /. 3.0)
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

// -- The policy asked again, reasons, reviews ---------------------------

fn reply_only() -> Bundle(Command) {
  plan([#("reply", Run("reply"))])
}

fn reply_and_bill() -> Bundle(Command) {
  plan([
    #("reply", Run("reply")),
    #("bill", IssueInvoice("clinica-x", amount("50000"))),
  ])
}

pub fn an_added_large_invoice_waits_for_finance_test() {
  let w = world.new()
  let first = recommend(w, desk(), "reply-1", reply_only())
  assert first.status == occurrence.Awaiting(AnyoneHolding("operators"))
  // An operator adds a 50 000 invoice: the policy, asked again on the
  // final list, demands finance, which the operator does not hold.
  let shown = card(w, desk(), "reply-1", oscar)
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide_on(w, desk(), shown, reply_and_bill(), [#("bill", "owed")])
  assert corrected.status == occurrence.Awaiting(AnyoneHolding("finance"))
  assert world.all(w.db, "deployed") == []
  let assert [_, _, _, "opened", "decided", "policy_applied"] = kinds(corrected)
  let assert Ok(entry.Entry(event: entry.PolicyApplied(version: 1, ..), ..)) =
    list.last(corrected.entries)
  // Sending the same verdict on the same card again writes nothing more.
  let assert Ok(decisions.VerdictStands(again)) =
    decide_on(w, desk(), shown, reply_and_bill(), [#("bill", "owed")])
  assert list.length(again.entries) == list.length(corrected.entries)
  // A finance holder approves the corrected list, and it is released.
  let assert Ok(decisions.VerdictStands(released)) =
    decide_on(
      w,
      desk(),
      card(w, desk(), "reply-1", fiona),
      reply_and_bill(),
      [],
    )
  let assert occurrence.Released(final:, ..) = released.status
  assert final == reply_and_bill()
  assert world.all(w.db, "deployed")
    == [
      "reply=reply,bill=invoice clinica-x " <> number.to_string(amount("50000")),
    ]
  world.invariants_hold(w, [testing.audit_record(desk())])
}

pub fn a_change_that_keeps_the_policys_answer_releases_at_once_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-20", deploy_9())
  let assert Ok(decisions.VerdictStands(judged)) =
    decide_on(w, desk(), card(w, desk(), "deploy-20", oscar), deploy_9_final(), [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
  let assert occurrence.Released(..) = judged.status
  let assert [_, _, _, "opened", "decided", "policy_applied", "released"] =
    kinds(judged)
  world.invariants_hold(w, [testing.audit_record(desk())])
}

pub fn a_stale_card_is_refused_test() {
  let w = world.new()
  let _ = recommend(w, two_operators(), "deploy-21", deploy_9())
  let old = card(w, two_operators(), "deploy-21", oscar)
  // Otto corrects the list after Oscar's card was shown.
  let assert Ok(decisions.VerdictStands(waiting)) =
    decide_on(
      w,
      two_operators(),
      card(w, two_operators(), "deploy-21", otto),
      plan([#("migrate", Run("migrate")), #("build", Run("build"))]),
      [#("deploy", "not today")],
    )
  let assert occurrence.Awaiting(..) = waiting.status
  assert decide_on(w, two_operators(), old, deploy_9(), [])
    == Error(decisions.OutputChanged)
}

pub fn two_operators_approve_a_corrected_list_test() {
  let w = world.new()
  let _ = recommend(w, two_operators(), "deploy-22", deploy_9())
  let assert Ok(decisions.VerdictStands(one)) =
    decide_on(
      w,
      two_operators(),
      card(w, two_operators(), "deploy-22", otto),
      deploy_9_final(),
      [
        #("build", "needs the release flag"),
        #("deploy", "deploys tomorrow"),
        #("smoke", "missed the smoke test"),
      ],
    )
  // The correction counts as Otto's approval; one more is needed.
  assert one.status
    == occurrence.Awaiting(Several(2, AnyoneHolding("operators")))
  let assert Ok(decisions.VerdictStands(two)) =
    decide_on(
      w,
      two_operators(),
      card(w, two_operators(), "deploy-22", oscar),
      deploy_9_final(),
      [],
    )
  let assert occurrence.Released(final:, ..) = two.status
  assert final == deploy_9_final()
  assert list.map(occurrence.item_reasons(two), fn(r) { r.by })
    == ["otto", "otto", "otto"]
  world.invariants_hold(w, [testing.audit_record(two_operators())])
}

pub fn a_reason_is_required_for_every_change_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-23", deploy_9())
  assert judge(w, "deploy-23", deploy_9_final(), [
      #("build", "needs the release flag"),
      #("smoke", "missed the smoke test"),
    ])
    == Error(decisions.ReasonMissing("deploy"))
  // A reason for an unchanged item is kept.
  let assert Ok(decisions.VerdictStands(judged)) =
    judge(w, "deploy-23", deploy_9_final(), [
      #("migrate", "fine as is"),
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
  assert list.contains(
    occurrence.item_reasons(judged),
    ItemReason("felipe", named("migrate"), Reason("fine as is", None)),
  )
}

pub fn a_rejection_may_carry_item_reasons_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-24", deploy_9())
  let reject_with = fn(reasons) {
    world.in_tx(w, decisions.reject_bundle(
      desk(),
      _,
      card(w, desk(), "deploy-24", world.felipe),
      reason: Reason("wrong_approach", None),
      reasons: reasons_of(reasons),
    ))
  }
  assert reject_with([#("smoke", "not in the list")])
    == Error(decisions.UnknownItem("smoke"))
  let assert Ok(rejected) = reject_with([#("deploy", "the freeze is on")])
  let assert occurrence.Rejected(..) = rejected.status
  assert occurrence.item_reasons(rejected)
    == [ItemReason("felipe", named("deploy"), Reason("the freeze is on", None))]
  assert world.all(w.db, "deployed") == []
}

pub fn a_reviewer_correction_reaches_the_tally_test() {
  let w = world.new()
  let released = recommend(w, sampled_desk(), "deploy-25", deploy_9())
  let assert occurrence.Released(..) = released.status
  let assert [#(_, before)] = learning.bundle_tally([released])
  // Released by the policy and not yet reviewed: nobody judged the list.
  assert #(before.as_proposed, before.modified, before.unchecked) == #(0, 0, 1)
  let reviewed_list =
    plan([#("migrate", Run("migrate")), #("build", Run("build"))])
  // A review needs a reason for every change too.
  assert world.in_tx(
      w,
      decisions.review_bundle(
        sampled_desk(),
        _,
        card(w, sampled_desk(), "deploy-25", rhea),
        final: reviewed_list,
        reasons: [],
      ),
    )
    == Error(decisions.ReasonMissing("deploy"))
  let assert Ok(reviewed) =
    world.in_tx(w, decisions.review_bundle(
      sampled_desk(),
      _,
      card(w, sampled_desk(), "deploy-25", rhea),
      final: reviewed_list,
      reasons: reasons_of([#("deploy", "should not have run")]),
    ))
  let assert [occurrence.Given(by: "rhea", verdict: Correct(..), ..)] =
    occurrence.reviews(reviewed)
  let assert Ok(entry.Entry(event: entry.Reviewed(reasons:, ..), ..)) =
    list.last(reviewed.entries)
  assert reasons == [#(named("deploy"), Reason("should not have run", None))]
  let assert [#(_, after)] = learning.bundle_tally([reviewed])
  assert #(after.as_proposed, after.modified, after.unchecked) == #(0, 1, 0)
  assert after.kept == 2
  assert after.removed == 1
  assert learning.bundle_precision(after) == Ok(2.0 /. 3.0)
}

pub fn a_rename_reads_as_removed_and_added_test() {
  let recommended = plan([#("a", Run("x")), #("keep", Run("k"))])
  assert bundle.diff(recommended, plan([#("b", Run("x")), #("keep", Run("k"))]))
    == [
      ItemDiff(named("b"), Added(Run("x"))),
      ItemDiff(named("keep"), Kept(Run("k"), moved: False)),
      ItemDiff(named("a"), Removed(Run("x"))),
    ]
  // A reused name with another command reads as corrected.
  assert bundle.diff(recommended, plan([#("a", Run("y")), #("keep", Run("k"))]))
    == [
      ItemDiff(
        named("a"),
        Corrected(from: Run("x"), to: Run("y"), moved: False),
      ),
      ItemDiff(named("keep"), Kept(Run("k"), moved: False)),
    ]
}

pub fn a_second_reviewer_judges_the_list_the_first_left_test() {
  let w = world.new()
  let ruth = Validator("ruth", ["auditors"])
  let _ = recommend(w, sampled_desk(), "deploy-28", deploy_9())
  let without_deploy =
    plan([#("migrate", Run("migrate")), #("build", Run("build"))])
  // Ruth's first card shows the released list.
  let early = card(w, sampled_desk(), "deploy-28", ruth)
  let assert Ok(_) =
    world.in_tx(w, decisions.review_bundle(
      sampled_desk(),
      _,
      card(w, sampled_desk(), "deploy-28", rhea),
      final: without_deploy,
      reasons: reasons_of([#("deploy", "should not have run")]),
    ))
  // It no longer shows the list that stands.
  assert world.in_tx(
      w,
      decisions.review_bundle(
        sampled_desk(),
        _,
        early,
        final: deploy_9(),
        reasons: [],
      ),
    )
    == Error(decisions.OutputChanged)
  // A fresh card shows the list Rhea left, so giving back the released
  // list is a correction, which needs its reason.
  let fresh = card(w, sampled_desk(), "deploy-28", ruth)
  assert occurrence.reviewed(decisions.shown(fresh)) == without_deploy
  let restore = fn(reasons) {
    world.in_tx(w, decisions.review_bundle(
      sampled_desk(),
      _,
      fresh,
      final: deploy_9(),
      reasons: reasons_of(reasons),
    ))
  }
  assert restore([]) == Error(decisions.ReasonMissing("deploy"))
  let assert Ok(reviewed) = restore([#("deploy", "it was due")])
  let assert [
    occurrence.Given(by: "rhea", verdict: Correct(..), ..),
    occurrence.Given(by: "ruth", verdict: Correct(output:, ..), ..),
  ] = occurrence.reviews(reviewed)
  assert output == deploy_9()
  // The tally reads the list the last reviewer left.
  let assert [#(_, tally)] = learning.bundle_tally([reviewed])
  assert #(tally.as_proposed, tally.modified, tally.kept, tally.removed)
    == #(1, 0, 3, 0)
}

pub fn a_reviewer_rejection_reaches_the_tally_test() {
  let w = world.new()
  let released = recommend(w, sampled_desk(), "deploy-27", deploy_9())
  let assert occurrence.Released(..) = released.status
  let reject_with = fn(reasons) {
    world.in_tx(w, decisions.reject_reviewed_bundle(
      sampled_desk(),
      _,
      card(w, sampled_desk(), "deploy-27", rhea),
      reason: Reason("wrong_approach", None),
      reasons: reasons_of(reasons),
    ))
  }
  assert reject_with([#("smoke", "not in the list")])
    == Error(decisions.UnknownItem("smoke"))
  let assert Ok(reviewed) = reject_with([#("deploy", "the freeze was on")])
  // A review changes no outcome: the list stays released.
  let assert occurrence.Released(..) = reviewed.status
  let assert [occurrence.Given(by: "rhea", verdict: Reject(..), ..)] =
    occurrence.reviews(reviewed)
  assert occurrence.item_reasons(reviewed)
    == [ItemReason("rhea", named("deploy"), Reason("the freeze was on", None))]
  // The rejected proposal counts none of its items.
  let assert [#(_, tally)] = learning.bundle_tally([reviewed])
  assert tally
    == BundleTally(
      proposed: 1,
      as_proposed: 0,
      modified: 0,
      rejected: 1,
      unchecked: 0,
      items_proposed: 0,
      kept: 0,
      corrected: 0,
      removed: 0,
      added: 0,
      moved: 0,
      unverified: 0,
      denied: 0,
    )
}

// -- Retries, holds, consults and stale reviews -----------------------

pub fn a_retry_after_resume_gives_the_same_verdict_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "deploy-30", deploy_9())
  let shown = card(w, desk(), "deploy-30", oscar)
  let changes = [
    #("build", "needs the release flag"),
    #("deploy", "deploys tomorrow"),
    #("smoke", "missed the smoke test"),
  ]
  let assert Ok(decisions.VerdictStands(first)) =
    decide_on(w, desk(), shown, deploy_9_final(), changes)
  let assert occurrence.Released(..) = first.status
  // The reply was lost: the card is resumed from its ticket and the same
  // verdict sent again, which stands and writes nothing.
  let assert Ok(resumed) =
    world.in_tx(w, decisions.resume(
      desk(),
      _,
      decisions.ticket(shown),
      by: oscar,
    ))
  let assert Ok(decisions.VerdictStands(again)) =
    decide_on(w, desk(), resumed, deploy_9_final(), changes)
  assert again.entries == first.entries
  // Other item reasons are another verdict, not a retry.
  assert decide_on(w, desk(), resumed, deploy_9_final(), [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "another reason"),
    ])
    == Error(decisions.AlreadyDecided("oscar"))
}

pub fn a_corrector_waiting_for_another_set_may_resume_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "reply-30", reply_only())
  let shown = card(w, desk(), "reply-30", oscar)
  let assert Ok(decisions.VerdictStands(waiting)) =
    decide_on(w, desk(), shown, reply_and_bill(), [#("bill", "owed")])
  assert waiting.status == occurrence.Awaiting(AnyoneHolding("finance"))
  // Oscar holds no finance set, yet his recorded verdict on that showing
  // stands, so his ticket resumes and the retry writes nothing.
  let assert Ok(resumed) =
    world.in_tx(w, decisions.resume(
      desk(),
      _,
      decisions.ticket(shown),
      by: oscar,
    ))
  let assert Ok(decisions.VerdictStands(again)) =
    decide_on(w, desk(), resumed, reply_and_bill(), [#("bill", "owed")])
  assert again.entries == waiting.entries
  // A holder with a showing but no verdict there is still held to the
  // eligibility when they resume: Fay opens it as a finance holder, then
  // resumes the ticket in a session that holds no finance set.
  let fays = card(w, desk(), "reply-30", Validator("fay", ["finance"]))
  assert world.in_tx(w, decisions.resume(
      desk(),
      _,
      decisions.ticket(fays),
      by: Validator("fay", []),
    ))
    == Error(decisions.NotEligible)
}

/// Finance approves plans with a large invoice; any other plan proceeds
/// after a thirty-minute undo window.
fn holding_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(
    point(),
    policies.checked(
      version: 1,
      rules: [
        When(
          policy.at_least(largest_invoice(), 1000.0),
          Ask(AnyoneHolding("finance")),
        ),
        When(Always, Proceed(Never, Some(duration.minutes(30)))),
      ],
      otherwise: AnyoneHolding("nobody"),
    ),
  )
}

pub fn a_reask_that_proceeds_with_a_hold_holds_test() {
  let w = world.new()
  let waiting = recommend(w, holding_desk(), "deploy-31", reply_and_bill())
  assert waiting.status == occurrence.Awaiting(AnyoneHolding("finance"))
  let assert Ok(decisions.VerdictStands(held)) =
    decide_on(
      w,
      holding_desk(),
      card(w, holding_desk(), "deploy-31", fiona),
      reply_only(),
      [#("bill", "not owed")],
    )
  let assert occurrence.Held(..) = held.status
  assert world.all(w.db, "deployed") == []
}

/// The plan is checked by another point once it has waited an hour; until
/// then a large invoice asks finance and any other plan two operators.
fn check_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(
    decisions.bundle_point("deploy.check", of: command_codec()),
    policies.checked(
      version: 1,
      rules: [],
      otherwise: AnyoneHolding("checkers"),
    ),
  )
}

fn consulting_desk() {
  desk_over(
    point(),
    policies.checked(
      version: 1,
      rules: [
        When(policy.waited(60), policy.Consult("deploy.check")),
        When(
          policy.at_least(largest_invoice(), 1000.0),
          Ask(AnyoneHolding("finance")),
        ),
      ],
      otherwise: Several(2, AnyoneHolding("operators")),
    ),
  )
  // The consulted point is handed the list to check, as its own
  // recommendation.
  |> decisions.consulting(fn(tx, consultation: decisions.Consultation(_)) {
    proposing.recommend_once(
      check_desk(),
      tx,
      key: "check:" <> decisions.key_to_string(consultation.occurrence),
      proposal: proposal("check", consultation.recommendation.output),
    )
    |> result.replace(Nil)
    |> result.map_error(decisions.DeskRefused)
  })
}

pub fn a_later_consultation_sends_the_corrected_list_test() {
  let w = world.new()
  let d = consulting_desk()
  let _ = recommend(w, d, "deploy-32", reply_only())
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide_on(w, d, card(w, d, "deploy-32", otto), reply_and_bill(), [
      #("bill", "owed"),
    ])
  assert corrected.status == occurrence.Awaiting(AnyoneHolding("finance"))
  world.at(w, duration.minutes(61))
  let _ = world.deliver_due(w, [decisions.waker(d)])
  // The consulted point is handed the corrected list, exactly.
  let assert Ok(checking) =
    world.in_tx(w, decisions.read(
      check_desk(),
      _,
      proposing.key_of("check:deploy-32"),
    ))
  assert checking.recommendation.output == reply_and_bill()
}

pub fn a_review_on_a_showing_before_a_correction_is_refused_test() {
  let w = world.new()
  let d =
    desk_over(
      point() |> decisions.reviewed_by("auditors"),
      policies.checked(
        version: 1,
        rules: [
          When(
            policy.at_least(largest_invoice(), 1000.0),
            Ask(AnyoneHolding("finance")),
          ),
          When(Always, Proceed(PerCent(100), None)),
        ],
        otherwise: AnyoneHolding("nobody"),
      ),
    )
  let rhea_too = Validator(subject: "rhea", holds: ["finance", "auditors"])
  let _ = recommend(w, d, "deploy-33", reply_and_bill())
  let old = card(w, d, "deploy-33", rhea_too)
  // Fiona removes the invoice; the policy asked again proceeds, sampled.
  let assert Ok(decisions.VerdictStands(released)) =
    decide_on(w, d, card(w, d, "deploy-33", fiona), reply_only(), [
      #("bill", "not owed"),
    ])
  let assert occurrence.Released(..) = released.status
  // Rhea's card shows the list before the correction.
  assert world.in_tx(
      w,
      decisions.review_bundle(d, _, old, final: reply_and_bill(), reasons: []),
    )
    == Error(decisions.OutputChanged)
  // On a fresh showing the current list stands, so restoring the invoice
  // is a correction that needs its reason.
  let fresh = card(w, d, "deploy-33", rhea_too)
  assert world.in_tx(
      w,
      decisions.review_bundle(d, _, fresh, final: reply_and_bill(), reasons: []),
    )
    == Error(decisions.ReasonMissing("bill"))
}

// -- Round four ------------------------------------------------------------------

pub fn a_retry_after_a_review_correction_is_refused_test() {
  let w = world.new()
  let d =
    desk_over(
      point() |> decisions.reviewed_by("auditors"),
      policies.checked(
        version: 1,
        rules: [
          When(
            policy.at_least(largest_invoice(), 1000.0),
            Ask(AnyoneHolding("finance")),
          ),
          When(Always, Proceed(PerCent(100), None)),
        ],
        otherwise: AnyoneHolding("nobody"),
      ),
    )
  let _ = recommend(w, d, "deploy-41", reply_and_bill())
  // Fiona removes the invoice; the policy asked again proceeds, sampled.
  let hers = card(w, d, "deploy-41", fiona)
  let correct = fn() {
    decide_on(w, d, hers, reply_only(), [#("bill", "not owed")])
  }
  let assert Ok(decisions.VerdictStands(released)) = correct()
  let assert occurrence.Released(..) = released.status
  // The same verdict sent again on the same card stands and writes nothing.
  let assert Ok(decisions.VerdictStands(again)) = correct()
  assert again.entries == released.entries
  // Rhea's review puts the invoice back.
  let assert Ok(_) =
    world.in_tx(w, decisions.review_bundle(
      d,
      _,
      card(w, d, "deploy-41", rhea),
      final: reply_and_bill(),
      reasons: reasons_of([#("bill", "it was owed")]),
    ))
  // Fiona's card no longer shows the list that stands: sent again or
  // resumed from its ticket, it is refused the same way.
  assert correct() == Error(decisions.OutputChanged)
  assert world.in_tx(w, decisions.resume(
      d,
      _,
      decisions.ticket(hers),
      by: fiona,
    ))
    |> result.map(fn(_) { Nil })
    == Error(decisions.OutputChanged)
}

pub fn a_retry_on_a_superseded_showing_is_refused_test() {
  let d = desk_over(point(), policy_of(Several(3, AnyoneHolding("operators"))))
  let w = world.new()
  let _ = recommend(w, d, "deploy-40", deploy_9())
  let first = card(w, d, "deploy-40", otto)
  let assert Ok(decisions.VerdictStands(_)) =
    decide_on(w, d, first, deploy_9(), [])
  // Bia corrects the list; Otto approves the corrected list on a fresh card.
  let assert Ok(decisions.VerdictStands(_)) =
    decide_on(w, d, card(w, d, "deploy-40", world.bia), deploy_9_final(), [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
  let fresh = card(w, d, "deploy-40", otto)
  let assert Ok(decisions.VerdictStands(two)) =
    decide_on(w, d, fresh, deploy_9_final(), [])
  let assert occurrence.Awaiting(..) = two.status
  // His approval from the first card no longer counts toward anything.
  assert decide_on(w, d, first, deploy_9(), [])
    == Error(decisions.OutputChanged)
  // The same approval on the current card is still a retry.
  let assert Ok(decisions.VerdictStands(again)) =
    decide_on(w, d, fresh, deploy_9_final(), [])
  assert again.entries == two.entries
}

pub fn a_reask_that_falls_back_from_a_consult_keeps_its_later_steps_test() {
  let d =
    desk_over(
      point(),
      policies.checked(
        version: 1,
        rules: [
          When(policy.waited(60), Proceed(Never, None)),
          When(
            policy.at_least(largest_invoice(), 1000.0),
            policy.Consult("deploy.check"),
          ),
          // The recommended list asks three; only the policy asked again,
          // falling back from the consult, asks the default's two.
          When(Always, Ask(Several(3, AnyoneHolding("finance")))),
        ],
        otherwise: Several(2, AnyoneHolding("finance")),
      ),
    )
  let w = world.new()
  let waiting = recommend(w, d, "reply-40", reply_only())
  assert waiting.status
    == occurrence.Awaiting(Several(3, AnyoneHolding("finance")))
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide_on(w, d, card(w, d, "reply-40", fiona), reply_and_bill(), [
      #("bill", "owed"),
    ])
  // The consult asks the default instead; the hour's step stays.
  assert corrected.status
    == occurrence.Awaiting(Several(2, AnyoneHolding("finance")))
  assert corrected.later
    == [policy.Step(after: 60, outcome: Proceed(Never, None))]
  world.at(w, duration.minutes(61))
  let _ = world.deliver_due(w, [decisions.waker(d)])
  let assert Ok(after) =
    world.in_tx(w, decisions.read(d, _, proposing.key_of("reply-40")))
  let assert occurrence.Released(final:, ..) = after.status
  assert final == reply_and_bill()
}

// -- What the policy reads after a correction -----------------------------------

fn credit_ok() -> Key(Bool) {
  fact.flag("credit_ok")
}

fn score() -> Key(Float) {
  fact.number("score")
}

fn small_bill() -> Bundle(Command) {
  plan([#("bill", IssueInvoice("clinica-x", amount("100")))])
}

fn large_bill() -> Bundle(Command) {
  plan([#("bill", IssueInvoice("clinica-x", amount("50000")))])
}

/// The credit check is consulted while its answer is unknown; with a good
/// answer the operators may approve, and anything else asks finance.
fn credit_desk() -> Desk(Bundle(Command), Bundled, Tx) {
  desk_over(
    point() |> decisions.answer(credit_ok(), from: "deploy.check"),
    policies.checked(
      version: 1,
      rules: [
        When(
          policy.Not(policy.known(credit_ok())),
          policy.Consult("deploy.check"),
        ),
        When(policy.is(credit_ok(), True), Ask(AnyoneHolding("operators"))),
      ],
      otherwise: AnyoneHolding("finance"),
    ),
  )
  |> decisions.consulting(fn(tx, consultation: decisions.Consultation(_)) {
    proposing.recommend_once(
      check_desk(),
      tx,
      key: "check:" <> decisions.key_to_string(consultation.occurrence),
      proposal: proposal("check", consultation.recommendation.output),
    )
    |> result.replace(Nil)
    |> result.map_error(decisions.DeskRefused)
  })
}

pub fn a_correction_after_a_consultation_drops_the_answer_test() {
  let w = world.new()
  let d = credit_desk()
  // An invoice of 100 is consulted, and the credit check clears it.
  let consulting = recommend(w, d, "bill-1", small_bill())
  assert consulting.status
    == occurrence.Recommended(consulting: Some("deploy.check"))
  let assert Ok(cleared) =
    world.in_tx(
      w,
      decisions.inform(
        d,
        _,
        occurrence: proposing.key_of("bill-1"),
        from: "deploy.check",
        facts: [
          fact.set(credit_ok(), True),
        ],
      ),
    )
  assert cleared.status == occurrence.Awaiting(AnyoneHolding("operators"))
  // An operator corrects it to 50 000. The answer cleared the invoice of
  // 100, not this one: the policy asked again finds it unknown, and its
  // consult asks the default. Read with the stale answer, the rule would
  // have asked the operators, and the corrector's own approval released.
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide_on(w, d, card(w, d, "bill-1", oscar), large_bill(), [
      #("bill", "the contract says 50 000"),
    ])
  assert corrected.status == occurrence.Awaiting(AnyoneHolding("finance"))
  assert world.all(w.db, "deployed") == []
  let assert Ok(entry.Entry(
    event: entry.PolicyApplied(outcome: Ask(AnyoneHolding("finance")), ..),
    ..,
  )) = list.last(corrected.entries)
  // The answer stays on the record; it is only no longer read.
  assert corrected.informed == [fact.set(credit_ok(), True)]
  world.invariants_hold(w, [testing.audit_record(d)])
}

pub fn a_correction_drops_the_recommenders_signals_test() {
  // A confident recommendation asks the operators; anything else finance.
  let d =
    desk_over(
      point() |> decisions.signal(score()),
      policies.checked(
        version: 1,
        rules: [
          When(policy.at_least(score(), 0.9), Ask(AnyoneHolding("operators"))),
        ],
        otherwise: AnyoneHolding("finance"),
      ),
    )
  let w = world.new()
  let confident =
    proposing.proposal(
      trigger: Trigger(kind: "build", id: "bill-2"),
      about: world.ana,
      context: Manifest(refs: [], renderer: "deploy-1"),
      recommending: Recommendation(
        output: small_bill(),
        by: Rules("deploy-model", "1"),
        explanation: RuleFired("plan"),
        signals: [fact.set(score(), 0.95)],
        reads: vocabulary.no_reads,
      ),
    )
  let assert Ok(waiting) =
    world.in_tx(w, proposing.recommend_once(
      d,
      _,
      key: "bill-2",
      proposal: confident,
    ))
  assert waiting.status == occurrence.Awaiting(AnyoneHolding("operators"))
  // The score was the model's confidence in the list it recommended.
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide_on(w, d, card(w, d, "bill-2", oscar), large_bill(), [
      #("bill", "the contract says 50 000"),
    ])
  assert corrected.status == occurrence.Awaiting(AnyoneHolding("finance"))
  assert world.all(w.db, "deployed") == []
}

pub fn a_reask_that_makes_an_acceptance_wait_replays_test() {
  let w = world.new()
  let _ = recommend(w, desk(), "reply-50", reply_only())
  world.at(w, duration.minutes(5))
  let assert Ok(decisions.VerdictStands(corrected)) =
    decide_on(w, desk(), card(w, desk(), "reply-50", oscar), reply_and_bill(), [
      #("bill", "owed"),
    ])
  assert corrected.status == occurrence.Awaiting(AnyoneHolding("finance"))
  // The record alone folds to the same occurrence.
  assert occurrence.fold(proposing.key_of("reply-50"), corrected.entries)
    == Ok(corrected)
  // Up to the correction, the operator's verdict met the eligibility that
  // stood: the record folds as accepted, and the policy answer that
  // follows is what makes it wait.
  let assert [
    entry.Entry(event: entry.PolicyApplied(outcome: Ask(_), ..), ..),
    ..before
  ] = list.reverse(corrected.entries)
  let assert Ok(accepted) =
    occurrence.fold(proposing.key_of("reply-50"), list.reverse(before))
  let assert occurrence.Accepted(final:, by: occurrence.ByValidator("oscar")) =
    accepted.status
  assert final == reply_and_bill()
  // Before the correction it waited for the operators; from the moment of
  // the correction, for finance.
  let assert Ok(earlier) =
    occurrence.as_of(corrected, timestamp.add(world.t0(), duration.minutes(4)))
  assert earlier.status == occurrence.Awaiting(AnyoneHolding("operators"))
  let assert Ok(since) =
    occurrence.as_of(corrected, timestamp.add(world.t0(), duration.minutes(5)))
  assert since == corrected
}

/// A bundle point narrowed to approve and reject takes the list as shown
/// or not at all: `decide_bundle` with a changed list is a correction, and
/// the point does not allow one.
pub fn a_point_that_allows_no_correction_refuses_a_changed_list_test() {
  let d =
    desk_over(
      point() |> decisions.allowing(vocabulary.ApproveOrReject),
      policy_of(AnyoneHolding("operators")),
    )
  let w = world.new()
  let _ = recommend(w, d, "deploy-60", deploy_9())
  let shown = card(w, d, "deploy-60", oscar)
  assert decide_on(w, d, shown, deploy_9_final(), [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
    |> result.replace(Nil)
    == Error(decisions.VerdictNotAllowed)
  // Nothing was written, and the list as shown is still approved.
  let assert Ok(waiting) =
    world.in_tx(w, decisions.read(d, _, proposing.key_of("deploy-60")))
  assert occurrence.verdicts(waiting) == []
  assert world.all(w.db, "deployed") == []
  let assert Ok(decisions.VerdictStands(approved)) =
    decide_on(w, d, shown, deploy_9(), [])
  let assert occurrence.Released(final:, ..) = approved.status
  assert final == deploy_9()
}
