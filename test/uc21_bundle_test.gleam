//// Use case 21: one recommendation, several actions. A model reads an
//// expense report and proposes one payment per line. Each line is an
//// ordinary occurrence, judged, released and measured on its own, and all
//// of them belong to one bundle, `report-7`, of a known size. Whoever
//// follows the line point starts the payout once, when every member of
//// the bundle has settled.

import decisions.{type Composition, type Desk, Gated}
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Never, Proceed}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Bundle, Approve, Manifest, Reason, Recommendation, Reject, RuleFired,
  Rules, Trigger,
}
import decisions/wire
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/policies
import support/world.{type World}

fn line_desk() -> Desk(String, Tx) {
  decisions.desk(
    decisions.point("expense.line", wire.text()),
    drives: fn(_) { tool("lines_paid") },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [],
        otherwise: AnyoneHolding("finance"),
      ))
    },
    over: memory.port(),
  )
}

/// A second point in the same bundle: the receipt is filed without a
/// person.
fn receipt_desk() -> Desk(String, Tx) {
  decisions.desk(
    decisions.point("expense.receipt", wire.text()),
    drives: fn(_) { tool("receipts_filed") },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [policy.When(policy.Always, Proceed(Never, None))],
        otherwise: policy.AnyoneHolding("nobody"),
      ))
    },
    over: memory.port(),
  )
}

fn payout_desk() -> Desk(String, Tx) {
  decisions.desk(
    decisions.point("expense.payout", wire.text()),
    drives: fn(_) { tool("payouts") },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [policy.When(policy.Always, Proceed(Never, None))],
        otherwise: policy.AnyoneHolding("nobody"),
      ))
    },
    over: memory.port(),
  )
}

/// The composition of each bundle: its policy proceeds, so a bundle is
/// closed as soon as it is admitted and nobody judges it whole.
fn report_desk() -> Desk(Composition, Tx) {
  decisions.desk(
    decisions.composition_point("expense.report"),
    drives: fn(_) {
      Gated(name: "reports", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [policy.When(policy.Always, Proceed(Never, None))],
        otherwise: policy.AnyoneHolding("nobody"),
      ))
    },
    over: memory.port(),
  )
}

/// Admit the composition of bundle `key`, listing `items`.
fn compose(w: World, key: String, items: List(String)) -> Nil {
  let assert Ok(composed) = decisions.compose(list.map(items, named))
  let assert Ok(_) =
    world.in_tx(w, decisions.recommend_composition(
      report_desk(),
      _,
      bundle: key,
      proposal: decisions.proposal(
        trigger: Trigger(kind: "report", id: key),
        about: world.ana,
        context: Manifest(refs: [], renderer: "expense-1"),
        recommending: Recommendation(
          output: composed,
          by: Rules("expense-model", "1"),
          explanation: RuleFired("report"),
          signals: [],
          reads: [],
        ),
      ),
    ))
  Nil
}

fn bundle(key: String, size: Int) -> Bundle {
  let assert Ok(made) = vocabulary.bundle(key:, size:)
  made
}

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn tool(table: String) -> decisions.Gated(String, Tx) {
  Gated(name: table, guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
    Ok(world.push(tx, table, decisions.output(released)))
  })
}

fn proposal(output: String) -> decisions.Proposal(String) {
  decisions.proposal(
    trigger: Trigger(kind: "report", id: "report-7"),
    about: world.ana,
    context: Manifest(refs: [], renderer: "expense-1"),
    recommending: Recommendation(
      output:,
      by: Rules("expense-model", "1"),
      explanation: RuleFired("line"),
      signals: [],
      reads: [],
    ),
  )
}

/// The lines of report-7, admitted as one bundle in one transaction.
fn admit_lines(w: World) -> List(String) {
  let assert Ok(lines) =
    world.in_tx(
      w,
      decisions.recommend_bundle(
        line_desk(),
        _,
        bundle: "report-7",
        composed_at: report_desk(),
        items: [
          #(named("l1"), proposal("l1: 30.00")),
          #(named("l2"), proposal("l2: 1200.00")),
          #(named("l3"), proposal("l3: 80.00")),
        ],
      ),
    )
  list.map(lines, fn(line) { line.id })
}

/// What the line point's follower does with each settlement notice: when
/// the bundle is complete, recommend the payout under a key derived from
/// the bundle, so a second follower that sees it complete adds nothing.
fn follow(tx: Tx, bundle: String) -> Result(Nil, decisions.Refusal) {
  use members <- result.try(decisions.members(line_desk(), tx, bundle:))
  case decisions.is_complete(members) {
    False -> Ok(Nil)
    True ->
      decisions.recommend_once(
        payout_desk(),
        tx,
        key: "payout:" <> bundle,
        proposal: proposal("pay " <> bundle),
      )
      |> result.replace(Nil)
  }
}

fn statuses(w: World, bundle: String) -> List(#(String, store.Status)) {
  let assert Ok(members) =
    world.in_tx(w, decisions.members(line_desk(), _, bundle:))
  list.map(members.members, fn(member) { #(member.occurrence, member.status) })
}

pub fn every_line_is_an_occurrence_of_its_own_bundle_test() {
  let w = world.new()
  let ids = admit_lines(w)
  assert ids == ["report-7/l1", "report-7/l2", "report-7/l3"]
  list.each(ids, fn(id) {
    let known = world.read(w, line_desk(), id)
    assert known.bundle == Some(bundle("report-7", 3))
    let assert occurrence.Awaiting(_) = known.status
  })
  assert statuses(w, "report-7")
    == [
      #("report-7/l1", store.Awaiting),
      #("report-7/l2", store.Awaiting),
      #("report-7/l3", store.Awaiting),
    ]
  // Each waits in the finance queue as an ordinary card.
  assert list.sort(memory.queue(w.db, "finance"), string.compare) == ids
  world.invariants_hold(w, [
    testing.audit(line_desk(), effects: world.effects("lines_paid")),
  ])
}

pub fn each_line_is_judged_alone_and_the_payout_starts_once_test() {
  let w = world.new()
  let _ = admit_lines(w)
  let decide = fn(id, verdict) {
    let assert Ok(_) =
      world.in_tx(w, fn(tx) {
        use _ <- result.try(world.open_and_decide(
          line_desk(),
          tx,
          id,
          world.bia,
          verdict,
        ))
        follow(tx, "report-7")
      })
    Nil
  }
  decide("report-7/l1", Approve)
  let assert Ok(members) =
    world.in_tx(w, decisions.members(line_desk(), _, bundle: "report-7"))
  assert !decisions.is_complete(members)
  decide("report-7/l2", Reject(Reason("over_limit", None)))
  assert world.all(w.db, "payouts") == []
  decide("report-7/l3", Approve)
  // The rejected line was never paid; the other two were, one by one.
  assert world.all(w.db, "lines_paid") == ["l1: 30.00", "l3: 80.00"]
  assert world.all(w.db, "payouts") == ["pay report-7"]
  // A second follower that sees the bundle complete adds nothing.
  let assert Ok(Nil) = world.in_tx(w, follow(_, "report-7"))
  assert world.all(w.db, "payouts") == ["pay report-7"]
  assert statuses(w, "report-7")
    == [
      #("report-7/l1", store.Released),
      #("report-7/l2", store.Rejected),
      #("report-7/l3", store.Released),
    ]
  world.invariants_hold(w, [
    testing.audit(line_desk(), effects: world.effects("lines_paid")),
    testing.audit(payout_desk(), effects: world.effects("payouts")),
  ])
}

pub fn a_bundle_may_span_points_test() {
  let w = world.new()
  let report = bundle("report-8", 2)
  compose(w, "report-8", ["l1", "receipt"])
  let assert Ok(_) =
    world.in_tx(w, fn(tx) {
      use _ <- result.try(decisions.recommend_member(
        line_desk(),
        tx,
        of: report,
        item: named("l1"),
        proposal: proposal("l1: 10.00"),
      ))
      decisions.recommend_member(
        receipt_desk(),
        tx,
        of: report,
        item: named("receipt"),
        proposal: proposal("receipt"),
      )
    })
  // The receipt settled at admission; the line still waits.
  let assert Ok(members) =
    world.in_tx(w, decisions.members(receipt_desk(), _, bundle: "report-8"))
  assert list.map(members.members, fn(m) { #(m.occurrence, m.point, m.status) })
    == [
      #("report-8/l1", "expense.line", store.Awaiting),
      #("report-8/receipt", "expense.receipt", store.Released),
    ]
  assert !decisions.is_complete(members)
}

pub fn a_trigger_delivered_again_admits_nothing_new_test() {
  let w = world.new()
  let first = admit_lines(w)
  let again = admit_lines(w)
  assert again == first
  assert list.length(statuses(w, "report-7")) == 3
}

pub fn a_bundle_admitted_in_pieces_is_not_complete_until_all_arrive_test() {
  let w = world.new()
  let report = bundle("report-9", 3)
  compose(w, "report-9", ["a", "b", "c"])
  let admit = fn(item) {
    let assert Ok(_) =
      world.in_tx(w, decisions.recommend_member(
        receipt_desk(),
        _,
        of: report,
        item: named(item),
        proposal: proposal(item),
      ))
    Nil
  }
  admit("a")
  admit("b")
  // Both members settled, but the bundle holds three.
  let assert Ok(members) =
    world.in_tx(w, decisions.members(receipt_desk(), _, bundle: "report-9"))
  assert list.length(members.members) == 2
  assert !decisions.is_complete(members)
  admit("c")
  let assert Ok(members) =
    world.in_tx(w, decisions.members(receipt_desk(), _, bundle: "report-9"))
  assert decisions.is_complete(members)
}

pub fn a_bundle_that_contradicts_itself_is_refused_test() {
  let w = world.new()
  let recommend = fn(item, size) {
    world.in_tx(w, decisions.recommend_member(
      receipt_desk(),
      _,
      of: bundle("r10", size),
      item: named(item),
      proposal: proposal(item),
    ))
    |> result.map(fn(known) { known.id })
  }
  compose(w, "r10", ["a", "b"])
  // A bundle without a key or with no room cannot be built.
  assert vocabulary.bundle(key: "r10", size: 0) == Error(vocabulary.EmptyBundle)
  assert vocabulary.bundle(key: "", size: 1) == Error(vocabulary.NoBundleKey)
  assert recommend("a", 2) == Ok("r10/a")
  assert recommend("b", 3)
    == Error(decisions.BadBundle("r10", decisions.SizeDiffers(recorded: 2)))
  assert recommend("b", 2) == Ok("r10/b")
  // Only the items the composition lists are its members.
  assert recommend("c", 2)
    == Error(decisions.BadBundle("r10", decisions.NotListed("c")))
  // A member delivered again is found, not refused as a third.
  assert recommend("a", 2) == Ok("r10/a")
  assert decisions.disposition(decisions.BadBundle(
      "r10",
      decisions.NotListed("c"),
    ))
    == decisions.Poisoned
}

/// A member's key is scoped by its bundle, so a member delivered again is
/// found whichever verb asks for it.
pub fn a_member_key_is_scoped_by_its_bundle_test() {
  let w = world.new()
  let report = bundle("r15", 2)
  compose(w, "r15", ["a", "b"])
  assert decisions.member_key(report, named("a")) == "r15/a"
  let admit = fn() {
    world.in_tx(w, decisions.recommend_member(
      receipt_desk(),
      _,
      of: report,
      item: named("a"),
      proposal: proposal("a"),
    ))
    |> result.map(fn(known) { known.id })
  }
  assert admit() == Ok("r15/a")
  assert admit() == Ok("r15/a")
  let assert Ok(members) =
    world.in_tx(w, decisions.members(receipt_desk(), _, bundle: "r15"))
  assert list.length(members.members) == 1
}

pub fn an_unknown_bundle_has_no_members_test() {
  let w = world.new()
  let assert Ok(members) =
    world.in_tx(w, decisions.members(line_desk(), _, bundle: "nothing"))
  assert members == decisions.Members(composition: None, members: [])
  assert !decisions.is_complete(members)
}

pub fn the_bundle_survives_a_restart_test() {
  let w = world.new()
  let _ = admit_lines(w)
  let w = world.restart(w)
  let known = world.read(w, line_desk(), "report-7/l2")
  assert known.bundle == Some(bundle("report-7", 3))
  assert list.length(statuses(w, "report-7")) == 3
}

pub fn an_occurrence_outside_a_bundle_has_none_test() {
  let w = world.new()
  let assert Ok(known) =
    world.in_tx(w, decisions.recommend(line_desk(), _, proposal("alone")))
  assert known.bundle == None
}

/// A member that records a size below its composition's breaks I9. The
/// desk never admits one, so the test writes its head through the port.
pub fn the_invariant_checker_catches_a_bundle_that_disagrees_test() {
  let w = world.new()
  compose(w, "r11", ["a", "b"])
  let assert Ok(_) =
    world.in_tx(w, decisions.recommend_member(
      receipt_desk(),
      _,
      of: bundle("r11", 2),
      item: named("a"),
      proposal: proposal("a"),
    ))
  let port = memory.port()
  let inspection = memory.inspection()
  let assert Ok(Nil) =
    memory.transaction(w.db, fn(tx) {
      let assert Ok(Some(head)) = inspection.head(tx, "r11/a")
      let assert Ok(stored) = port.load(tx, "r11/a")
      port.append(
        tx,
        "r11/b",
        store.Head(..head, bundle: Some(bundle("r11", 1))),
        stored,
      )
    })
  let assert Error(violations) =
    memory.transaction(
      w.db,
      testing.check(_, memory.inspection(), [
        testing.audit(receipt_desk(), effects: world.effects("receipts_filed")),
      ]),
    )
  assert list.contains(list.map(violations, fn(v) { v.invariant }), "I9")
}

/// An item key given twice would count two items for one occurrence, and
/// the bundle could never complete: it is refused before anything is
/// written.
pub fn an_item_key_given_twice_is_refused_test() {
  let w = world.new()
  let admitted =
    world.in_tx(
      w,
      decisions.recommend_bundle(
        line_desk(),
        _,
        bundle: "r12",
        composed_at: report_desk(),
        items: [
          #(named("a"), proposal("a")),
          #(named("a"), proposal("a again")),
        ],
      ),
    )
  assert admitted
    == Error(decisions.BadBundle("r12", decisions.RepeatedItem("a")))
  assert statuses(w, "r12") == []
}

/// A key that already holds an occurrence proposed alone cannot be counted
/// as a member: the bundle would never complete. A member delivered again
/// with its own bundle is still found.
pub fn a_key_outside_the_bundle_is_refused_test() {
  let w = world.new()
  let assert Ok(_) =
    world.in_tx(w, decisions.recommend_once(
      line_desk(),
      _,
      key: "r13/a",
      proposal: proposal("alone"),
    ))
  let admitted =
    world.in_tx(
      w,
      decisions.recommend_bundle(
        line_desk(),
        _,
        bundle: "r13",
        composed_at: report_desk(),
        items: [#(named("a"), proposal("a")), #(named("b"), proposal("b"))],
      ),
    )
  assert admitted
    == Error(decisions.BadBundle("r13", decisions.KeyOutsideBundle("r13/a")))
  // Nothing of the bundle was written, its composition included.
  let assert Ok(found) =
    world.in_tx(w, decisions.members(line_desk(), _, bundle: "r13"))
  assert found == decisions.Members(composition: None, members: [])
  // A member of another size than its composition's is refused.
  let _ = admit_lines(w)
  let again =
    world.in_tx(w, decisions.recommend_member(
      line_desk(),
      _,
      of: bundle("report-7", 4),
      item: named("l1"),
      proposal: proposal("l1"),
    ))
  assert again
    == Error(decisions.BadBundle("report-7", decisions.SizeDiffers(recorded: 3)))
}

/// A key whose own deadline passed before anything was recommended has
/// already sent its one settlement notice; it cannot join a bundle.
pub fn a_key_that_ended_before_it_was_recommended_is_refused_test() {
  let w = world.new()
  let deadline = timestamp.add(world.t0(), duration.minutes(1))
  let assert Ok(Nil) =
    world.in_tx(w, decisions.expect_until(
      receipt_desk(),
      _,
      key: "r14/a",
      trigger: Trigger(kind: "report", id: "r14"),
      about: world.ana,
      valid_until: deadline,
    ))
  world.at(w, duration.minutes(2))
  assert world.deliver_due(w, [decisions.waker(receipt_desk())]) == 1
  compose(w, "r14", ["a"])
  let late =
    world.in_tx(w, decisions.recommend_member(
      receipt_desk(),
      _,
      of: bundle("r14", 1),
      item: named("a"),
      proposal: proposal("late"),
    ))
  assert late
    == Error(decisions.BadBundle("r14", decisions.EndedBefore("r14/a")))
  // Without a bundle the late recommendation is recorded expired, as before.
  let assert Ok(known) =
    world.in_tx(w, decisions.recommend_once(
      receipt_desk(),
      _,
      key: "r14/a",
      proposal: proposal("late"),
    ))
  let assert occurrence.Expired(_) = known.status
}

/// A head the inspection cannot read is reported, not left out of I9.
pub fn i9_reports_a_head_it_cannot_read_test() {
  let w = world.new()
  let _ = admit_lines(w)
  let inspection = memory.inspection()
  let failing =
    store.Inspection(..inspection, head: fn(tx, id) {
      case id {
        "report-7/l2" -> Error(store.Unavailable("lost"))
        _ -> inspection.head(tx, id)
      }
    })
  let assert Error(violations) =
    memory.transaction(
      w.db,
      testing.check(_, failing, [
        testing.audit(line_desk(), effects: world.effects("lines_paid")),
      ]),
    )
  assert list.any(violations, fn(v) {
    v.invariant == "I9" && v.occurrence == "report-7/l2"
  })
}

/// Two members of two different bundles never share a key: an item holds
/// no slash, so bundle `a` with item `b/c`, which would name the key of
/// bundle `a/b` with item `c`, cannot be built.
pub fn members_of_different_bundles_never_share_a_key_test() {
  let w = world.new()
  assert vocabulary.item(name: "b/c") == Error(vocabulary.SlashInItem)
  assert vocabulary.item(name: "") == Error(vocabulary.NoItemName)
  let admit = fn(key, item) {
    world.in_tx(w, decisions.recommend_member(
      receipt_desk(),
      _,
      of: bundle(key, 1),
      item: named(item),
      proposal: proposal(item),
    ))
    |> result.map(fn(known) { known.id })
  }
  compose(w, "a/b", ["c"])
  compose(w, "a", ["b"])
  assert admit("a/b", "c") == Ok("a/b/c")
  assert admit("a", "b") == Ok("a/b")
  // Nor does a composition share a key with a member.
  assert decisions.composition_key("a/b") == "a/b" <> "/"
}
