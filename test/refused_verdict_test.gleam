//// A verdict the gated tool refuses is `VerdictRefused`: `decide` keeps it on
//// the record in the caller's own transaction, and the occurrence still
//// waits.

import decisions.{
  type Desk, type Ordinary, Gated, PolicyDenies, ToolRefused, VerdictRefused,
  VerdictStands,
}
import decisions/bundle.{type Bundle}
import decisions/entry
import decisions/memory.{type Tx}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{AnyoneHolding, Consult}
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Stop, type Verdict, Approve, Contended, Correct, Reason, Refuse, Unsure,
}
import decisions/wire
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import support/bundles
import support/policies
import support/proposing
import support/text_desk
import support/world.{type World}

const agent = "agent"

/// A point whose tool writes a row before it answers what `says` says.
fn desk(
  name: String,
  says: fn(Tx) -> Result(Nil, Stop),
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point(name, wire.text())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    drives: fn(_) {
      Gated(name: "pay", guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
        world.push(tx, "paid", decisions.output(released))
        says(tx)
      })
    },
    under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("finance"))) },
    over: memory.port(),
  )
}

fn closed(_: Tx) -> Result(Nil, Stop) {
  Error(Refuse("the ledger is closed"))
}

fn paid(_: Tx) -> Result(Nil, Stop) {
  Ok(Nil)
}

fn waiting(w: World, desk: Desk(String, k, Tx)) -> Occurrence(String) {
  let assert Ok(made) =
    world.in_tx(w, proposing.recommend(desk, _, text_desk.proposal("100")))
  made
}

fn invariants(w: World, desk: Desk(o, k, Tx)) -> Nil {
  world.invariants_hold(w, [testing.audit_record(desk)])
}

/// The card is opened in the call that gives the verdict: its showing is on
/// the record too, so the refusal names a showing that exists.
pub fn a_refused_verdict_and_its_showing_commit_with_the_same_transaction_test() {
  let w = world.new()
  let desk = desk("ledger", closed)
  let made = waiting(w, desk)
  let verdict: Verdict(String) = Correct("90", Reason("too much", None))
  let assert Ok(VerdictRefused(refusal:, occurrence: told)) =
    world.in_tx(w, fn(tx) {
      use card <- result.try(world.open(desk, tx, made.id, world.bia))
      decisions.decide(desk, tx, decisions.through(card, agent), verdict)
    })
  assert refusal == ToolRefused("the ledger is closed")
  let kept = world.read(w, desk, made.id)
  assert kept.entries == told.entries
  assert kept.status == made.status
  let assert [opened, refused] =
    list.drop(kept.entries, list.length(made.entries))
  let assert entry.Opened(by: "bia", ..) = opened.event
  let assert entry.VerdictRefused(
    by: "bia",
    verdict: given,
    seen:,
    reason: "the ledger is closed",
    denied_by: None,
    surface: Some(surface),
  ) = refused.event
  assert given == verdict
  assert seen == opened.seq
  assert vocabulary.surface_name(surface) == agent
  // It waits in the same queue, with the same wake-ups.
  assert memory.queue(w.db, "finance") == [made.id]
  invariants(w, desk)
}

pub fn the_tools_rows_are_undone_and_the_hosts_earlier_rows_stay_test() {
  let w = world.new()
  let desk = desk("ledger", closed)
  let made = waiting(w, desk)
  let assert Ok(VerdictRefused(..)) =
    world.in_tx(w, fn(tx) {
      world.push(tx, "requests", "before the verdict")
      world.open_and_decide(desk, tx, made.id, world.bia, Approve)
    })
  assert world.all(w.db, "paid") == []
  assert world.all(w.db, "requests") == ["before the verdict"]
}

/// A host that makes the refusal an error of its transaction rolls it back.
pub fn a_host_that_fails_its_transaction_keeps_no_refusal_test() {
  let w = world.new()
  let desk = desk("ledger", closed)
  let made = waiting(w, desk)
  let assert Error(ToolRefused(_)) =
    world.in_tx(w, fn(tx) {
      case world.open_and_decide(desk, tx, made.id, world.bia, Approve) {
        Ok(VerdictRefused(refusal:, ..)) -> Error(refusal)
        _ -> Ok(Nil)
      }
    })
  assert world.read(w, desk, made.id) == made
}

/// The tool allows the same verdict on the same card later: it stands,
/// and the record keeps both.
pub fn a_verdict_refused_once_can_stand_later_test() {
  let w = world.new()
  let made = waiting(w, desk("ledger", closed))
  let card = bundles.card_of(w, desk("ledger", closed), made.id, world.bia)
  let give = fn(says) {
    world.in_tx(w, decisions.decide(desk("ledger", says), _, card, Approve))
  }
  let assert Ok(VerdictRefused(..)) = give(closed)
  let assert Ok(VerdictStands(released)) = give(paid)
  let assert occurrence.Released(..) = released.status
  assert occurrence.refusals(released)
    == [#("bia", Approve, "the ledger is closed")]
  invariants(w, desk("ledger", paid))
}

/// A retry that opens the card again is given on a new showing, so its
/// refusal is recorded again. A retry from the ticket is not.
pub fn a_retry_from_the_ticket_records_no_second_refusal_test() {
  let w = world.new()
  let desk = desk("ledger", closed)
  let made = waiting(w, desk)
  let give = fn(card) {
    let assert Ok(VerdictRefused(occurrence: told, ..)) =
      world.in_tx(w, decisions.decide(desk, _, card, Approve))
    list.length(occurrence.refusals(told))
  }
  let first = bundles.card_of(w, desk, made.id, world.bia)
  assert give(first) == 1
  let assert Ok(resumed) =
    world.in_tx(w, decisions.resume(
      desk,
      _,
      decisions.ticket(first),
      by: world.bia,
    ))
  assert give(resumed) == 1
  assert give(bundles.card_of(w, desk, made.id, world.bia)) == 2
}

/// A tool that could not tell, a tool that met contention and a verdict on a
/// decided occurrence are refused before anything is appended: the record
/// stays as it was, also when the host commits after the error. A handler
/// that fails is not among them, because it runs after the append.
pub fn an_error_before_the_append_records_nothing_test() {
  let w = world.new()
  let made = waiting(w, desk("ledger", paid))
  let card = bundles.card_of(w, desk("ledger", paid), made.id, world.bia)
  let before = world.read(w, desk("ledger", paid), made.id)
  let gives = fn(says, card) {
    let desk = desk("ledger", says)
    let assert Ok(Error(refusal)) =
      world.in_tx(w, fn(tx) { Ok(decisions.decide(desk, tx, card, Approve)) })
    assert world.read(w, desk, made.id) == before
    assert world.all(w.db, "paid") == []
    refusal
  }
  assert gives(fn(_) { Error(Unsure("no answer")) }, card)
    == decisions.ToolUnsure("no answer")
  assert gives(fn(_) { Error(Contended("busy")) }, card)
    == decisions.StoreFailed(store.Contended("busy"))
  let own = desk("ledger", paid)
  let assert Ok(VerdictStands(_)) =
    world.in_tx(w, decisions.decide(own, _, card, Approve))
  let taken = world.read(w, own, made.id)
  let assert Ok(Error(decisions.AlreadyDecided(by: "bia"))) =
    world.in_tx(w, fn(tx) {
      let verdict = Correct("1", Reason("less", None))
      Ok(decisions.decide(own, tx, card, verdict))
    })
  assert world.read(w, own, made.id) == taken
}

// -- Bundles ----------------------------------------------------------------------

/// Orders hand an item to `review`, whose own tool and check would refuse.
fn orders(says: fn(Tx) -> Result(Nil, Stop)) {
  decisions.desk(
    decisions.bundle_point("orders", of: wire.text())
      |> decisions.hands_to("review"),
    drives: fn(_) {
      Gated(name: "send", guard: fn(_, _) { Ok([]) }, execute: fn(tx, _) {
        world.push(tx, "sent", "order")
        says(tx)
      })
    },
    under: fn(_) { Ok(policies.checked(1, [], AnyoneHolding("finance"))) },
    over: memory.port(),
  )
  |> decisions.handing_over(
    hand: fn(tx, hand_over) {
      decisions.take(review(), tx, hand_over)
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, recall) {
      decisions.recall(review(), tx, recall)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

fn review() -> Desk(String, Ordinary, Tx) {
  desk("review", closed)
  |> decisions.checking(with: fn(_, _) { Error(Refuse("checked")) })
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(orders(closed), tx, sent)
    |> result.replace(Nil)
    |> result.map_error(decisions.DeskRefused)
  })
}

/// The verdict on an item that is out runs no tool, so it stands. Once it
/// returned, the judgment of the whole list is refused by the bundle's
/// tool, and a later rejection of the same card recalls nothing.
pub fn a_bundle_with_a_returned_item_is_refused_by_its_tool_test() {
  let w = world.new()
  let desk = orders(closed)
  let list: Bundle(String) =
    bundles.bundle_of([#("a", "send a"), #("b", "send b")])
  let assert Ok(made) =
    world.in_tx(w, proposing.recommend_once(
      desk,
      _,
      key: "order",
      proposal: bundle_proposal(list),
    ))
  let card = bundles.card(w, desk, "order", world.bia)
  let assert Ok(VerdictStands(out)) =
    world.in_tx(w, decisions.decide_bundle(
      desk,
      _,
      card,
      decisions.judging(card)
        |> bundle.keep(bundles.named("a"), reason: None)
        |> bundle.hand_over(bundles.named("b"), to: "review"),
    ))
  assert out.status == occurrence.WaitingForReturns
  let handed = proposing.key_of("order/b/1")
  let assert Ok(VerdictStands(returned)) =
    world.in_tx(w, world.open_and_decide(
      review(),
      _,
      handed,
      world.bia,
      Approve,
    ))
  let assert occurrence.Released(..) = returned.status
  let assert Ok(_) = world.in_tx(w, decisions.wake(desk, _, made.id))
  let card = bundles.card(w, desk, "order", world.bia)
  let judge = fn() {
    let judgment =
      decisions.judging(card)
      |> bundle.keep(bundles.named("a"), reason: None)
      |> bundle.keep(bundles.named("b"), reason: None)
    world.in_tx(w, decisions.decide_bundle(desk, _, card, judgment))
  }
  let assert Ok(VerdictRefused(refusal: ToolRefused(_), occurrence: once)) =
    judge()
  let assert occurrence.Awaiting(_) = once.status
  assert occurrence.refusals(once)
    == [#("bia", Approve, "the ledger is closed")]
  let assert Ok(VerdictRefused(occurrence: twice, ..)) = judge()
  assert twice.entries == once.entries
  assert world.all(w.db, "sent") == []
  let assert Ok(rejected) =
    world.in_tx(
      w,
      decisions.reject_bundle(
        desk,
        _,
        card,
        reason: Reason("closed", None),
        reasons: [],
      ),
    )
  let assert occurrence.Rejected(..) = rejected.status
  world.invariants_hold(w, [
    testing.audit_record(desk),
    testing.audit_record(review()),
  ])
}

fn bundle_proposal(list: Bundle(String)) -> proposing.Proposed(Bundle(String)) {
  let proposed = text_desk.proposal("order")
  proposing.proposal(
    trigger: proposed.trigger,
    about: proposed.about,
    context: vocabulary.Manifest(refs: [], renderer: "r"),
    recommending: vocabulary.Recommendation(
      output: list,
      by: vocabulary.Rules("r", "1"),
      explanation: vocabulary.RuleFired("r"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

// -- A verdict inside another verb ------------------------------------------------

/// The tool of `payments` gives a verdict at `ledger`, which refuses it.
/// When the tool refuses too, its savepoint takes the inner refusal back
/// with its other writes, and the outer refusal is kept. When the tool goes
/// on, both records are kept.
pub fn a_verdict_a_tool_gives_is_kept_only_when_the_tool_goes_on_test() {
  let w = world.new()
  let ledger = desk("ledger", closed)
  let inner = waiting(w, ledger)
  let payments = fn(then) {
    desk("payments", fn(tx) {
      let assert Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) =
        world.open_and_decide(ledger, tx, inner.id, world.bia, Approve)
      then(reason)
    })
  }
  let passes_on = payments(fn(reason) { Error(Refuse(reason)) })
  let outer = waiting(w, passes_on)
  let give = fn(desk) {
    world.in_tx(w, world.open_and_decide(desk, _, outer.id, world.bia, Approve))
  }
  let assert Ok(VerdictRefused(occurrence: kept, ..)) = give(passes_on)
  assert occurrence.refusals(kept)
    == [#("bia", Approve, "the ledger is closed")]
  assert world.read(w, ledger, inner.id) == inner

  let assert Ok(VerdictStands(_)) = give(payments(fn(_) { Ok(Nil) }))
  let assert [_] = occurrence.refusals(world.read(w, ledger, inner.id))
  invariants(w, ledger)
  invariants(w, passes_on)
}

/// The outer tool answers for each thing the inner verdict can come to, so
/// its own output is released only when the inner verdict stands.
pub fn a_tool_is_not_released_when_the_verdict_it_gives_is_refused_test() {
  let w = world.new()
  let inner = waiting(w, desk("ledger", paid))
  let payments = fn(says) {
    desk("payments", fn(tx) {
      let ledger = desk("ledger", says)
      case world.open_and_decide(ledger, tx, inner.id, world.bia, Approve) {
        Ok(VerdictStands(_)) -> Ok(Nil)
        Ok(VerdictRefused(refusal: ToolRefused(reason:), ..)) ->
          Error(Refuse(reason))
        Ok(VerdictRefused(refusal: PolicyDenies(reason:), ..)) ->
          Error(Refuse(reason.category))
        Error(refusal) -> Error(decisions.stop_for(refusal))
      }
    })
  }
  let outer = waiting(w, payments(paid))
  let give = fn(says) {
    world.in_tx(w, world.open_and_decide(
      payments(says),
      _,
      outer.id,
      world.bia,
      Approve,
    ))
  }
  let assert Ok(VerdictRefused(refusal:, occurrence: kept)) = give(closed)
  assert refusal == ToolRefused("the ledger is closed")
  let assert occurrence.Awaiting(_) = kept.status
  assert world.all(w.db, "paid") == []
  let assert Error(decisions.ToolUnsure(_)) =
    give(fn(_) { Error(Unsure("no answer")) })
  assert world.all(w.db, "paid") == []
  let assert Ok(VerdictStands(released)) = give(paid)
  let assert occurrence.Released(..) = released.status
  assert list.length(world.all(w.db, "paid")) == 2
}

/// A handler that gives a verdict at another point gets `VerdictRefused` as any
/// caller does. The refusal commits with the verb that ran the handler.
pub fn a_refusal_inside_a_handler_commits_with_the_outer_verb_test() {
  let w = world.new()
  let ledger = desk("ledger", closed)
  let inner = waiting(w, ledger)
  let consults =
    policies.checked(
      1,
      [policy.When(policy.Always, Consult("ledger"))],
      AnyoneHolding("finance"),
    )
  let asking =
    text_desk.over(decisions.point("asking", wire.text()), consults)
    |> decisions.consulting(with: fn(tx, _) {
      let assert Ok(VerdictRefused(..)) =
        world.open_and_decide(ledger, tx, inner.id, world.bia, Approve)
      Ok(Nil)
    })
  let outer = waiting(w, asking)
  let assert occurrence.Recommended(..) = outer.status
  let assert [_] = occurrence.refusals(world.read(w, ledger, inner.id))
  invariants(w, ledger)
}
