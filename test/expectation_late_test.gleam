//// What the settle rules could break (ADR 0092, ADR 0094). A late
//// recommendation (after a lapse, a withdrawal or a give-up) is kept and
//// starts expired; a recommendation is taken whatever the try's number; a
//// give-up is its own ending, with its own failure, and reads as one.

import decisions.{type Attempt, Ended, Open, Recommend, Recommended, Ticket}
import decisions/ending.{DeadlinePassed, Superseded}
import decisions/learning
import decisions/memory
import decisions/model
import decisions/occurrence
import decisions/store
import decisions/vocabulary.{Agent, Recommendation, RuleFired}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import support/expecting.{
  ana, attempt, deliver, desk, expect, expectation, failed, gave_up, head,
  invariants, key, kinds, minutes, newer_attempt, notices, open15, opened,
  proposal, proposal_saying, read, sent, settle, supersede, t, wake_times,
  withdraw,
}
import support/world.{type World}

// -- Endings ------------------------------------------------------------------------

type Ending {
  Lapsed
  LapsedUnwritten
  WithdrawnBy
  GaveUpBy
  SupersededBy
}

/// An expected key, its first try held, ended one way. Returns the try.
fn ended(w: World, ending: Ending) -> Attempt {
  let a = open15(w)
  case ending {
    Lapsed -> {
      world.at(w, minutes(20))
      assert deliver(w) == 1
      Nil
    }
    LapsedUnwritten -> world.at(w, minutes(20))
    WithdrawnBy -> {
      let assert Ok(Ended(_)) = withdraw(w, "moot")
      Nil
    }
    GaveUpBy -> {
      // Another holder of the same number gives up.
      let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
      Nil
    }
    SupersededBy -> supersede(w)
  }
  a
}

fn cause_of(ending: Ending) -> ending.ExpiryCause {
  case ending {
    Lapsed | LapsedUnwritten -> DeadlinePassed
    WithdrawnBy -> ending.Withdrawn("moot")
    GaveUpBy -> ending.GaveUp(expecting.gave_up_failure())
    SupersededBy -> Superseded(expecting.event)
  }
}

// -- 1. A late recommendation is inert --------------------------------------------------

/// After the ending, a good output arrives: it is kept, starts expired with
/// the ending's cause, and nothing may show, decide, release, wake or
/// supersede it; no second notice; nothing after it on the record.
fn late_is_inert(ending: Ending) {
  let w = world.new()
  let a = ended(w, ending)
  let cause = cause_of(ending)
  let assert Ok(Recommended(late)) = settle(w, a, Recommend(proposal()))
  assert late.status == occurrence.Expired(cause)
  let written = kinds(w)
  assert list.last(written) == Ok("recommended")
  assert list.count(written, fn(k) { k == "expired" }) == 1
  assert notices(w) == 1
  // No wake-up, no due time, an expired head, in no queue.
  assert wake_times(w) == []
  assert head(w).status == store.Expired
  assert head(w).due == None
  assert memory.queue(w.db, "support") == []
  assert memory.queue_for(w.db, world.caio_in_support) == []
  assert memory.review_queue(w.db) == []
  // No card opens, and no ticket resumes.
  let assert Error(decisions.NotAwaiting) =
    world.in_tx(w, world.open(desk(), _, key, world.caio_in_support))
  let assert Error(decisions.NeverShown) =
    world.in_tx(w, decisions.resume(
      desk(),
      _,
      Ticket(occurrence: key, seen: list.length(written)),
      by: world.caio_in_support,
    ))
  // wake: nothing due, now or a year on; nothing delivered.
  assert world.in_tx(w, decisions.wake(desk(), _, occurrence: key))
    == Ok(decisions.NothingDue)
  world.at(w, duration.hours(24 * 365))
  assert deliver(w) == 0
  assert world.in_tx(w, decisions.wake(desk(), _, occurrence: key))
    == Ok(decisions.NothingDue)
  // happened: not superseded again.
  let assert Ok(supersession) =
    world.in_tx(w, decisions.happened(desk(), _, expecting.event, about: ana))
  assert supersession.expired == []
  assert supersession.not_begun == []
  // inform, the held-withdraw and report: refused.
  let assert Error(_) =
    world.in_tx(
      w,
      decisions.inform(desk(), _, occurrence: key, from: "x", facts: []),
    )
  let assert Error(decisions.NotHeld) =
    world.in_tx(w, decisions.withdraw(desk(), _, occurrence: key, by: "caio"))
  let assert Error(decisions.NotReleased) =
    world.in_tx(w, decisions.report(
      desk(),
      _,
      occurrence: key,
      effect: vocabulary.NotPerformed("x"),
    ))
  // Every other verb on the key answers the late occurrence, writing nothing.
  let assert Ok(Recommended(again)) = attempt(w)
  assert again.status == occurrence.Expired(cause)
  let assert Ok(Recommended(_)) =
    expect(w, expectation(decisions.Within(minutes(15))))
  let assert Ok(Recommended(_)) = withdraw(w, "again")
  let assert Ok(Recommended(other)) =
    settle(w, a, Recommend(proposal_saying("other")))
  assert other.recommendation.output == "Olá"
  let assert Ok(once) =
    world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposal_saying("other"),
    ))
  assert once.recommendation.output == "Olá"
  let assert Ok(Recommended(_)) = settle(w, a, failed())
  let assert Ok(Recommended(_)) = settle(w, a, gave_up())
  assert kinds(w) == written
  assert notices(w) == 1
  assert sent(w) == []
  // read and read_record answer the expired occurrence.
  let assert Ok(known) =
    world.in_tx(w, decisions.read(desk(), _, occurrence: key))
  assert known.status == occurrence.Expired(cause)
  let assert Ok(decisions.Begun(begun)) = read(w)
  assert begun.status == occurrence.Expired(cause)
  invariants(w)
}

pub fn late_after_a_give_up_is_inert_test() {
  late_is_inert(GaveUpBy)
}

pub fn late_after_a_withdrawal_is_inert_test() {
  late_is_inert(WithdrawnBy)
}

pub fn late_after_a_lapse_is_inert_test() {
  late_is_inert(Lapsed)
}

pub fn late_after_an_unwritten_lapse_is_inert_test() {
  late_is_inert(LapsedUnwritten)
}

/// `recommend_once` is no door to a key that gave up: it is refused and
/// writes nothing. A late output comes only from a try held before.
pub fn recommend_once_after_a_give_up_is_refused_test() {
  let w = world.new()
  let _ = ended(w, GaveUpBy)
  assert world.in_tx(w, decisions.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposal(),
    ))
    == Error(decisions.KeyExpected)
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  assert notices(w) == 1
  invariants(w)
}

/// A late output whose proposal names a decision deadline still far off,
/// on a point with a validity, is still expired, with no wake-up.
pub fn late_with_a_future_deadline_gets_no_wake_up_test() {
  let w = world.new()
  let d =
    expecting.desk_for(
      expecting.point() |> decisions.valid_for(duration.hours(2)),
    )
  let e =
    expectation(decisions.Within(minutes(15)))
    |> decisions.decided_by(at: t(duration.hours(4)))
  let assert Ok(Open(a)) =
    world.in_tx(w, decisions.expect(d, _, key:, expectation: e))
  let assert Ok(Ended(_)) =
    world.in_tx(w, decisions.withdraw_expectation(d, _, key:, reason: "moot"))
  let p = proposal() |> decisions.valid_until(at: t(duration.hours(3)))
  let assert Ok(Recommended(late)) =
    world.in_tx(w, decisions.settle(d, _, attempt: a, with: Recommend(p)))
  assert late.status == occurrence.Expired(ending.Withdrawn("moot"))
  assert wake_times(w) == []
  assert head(w).due == None
}

// -- 2. Taken whatever its number, but only the first ----------------------------------

/// A very old try (number 1) settles a good output after three failures
/// and a recommendation by try 4: the first recommendation stands; one
/// `recommended` entry.
pub fn a_very_old_try_cannot_replace_a_recommendation_test() {
  let w = world.new()
  let a1 = open15(w)
  let a2 = opened(settle(w, a1, failed()))
  let a3 = opened(settle(w, a2, failed()))
  let a4 = opened(settle(w, a3, failed()))
  let assert Ok(Recommended(first)) =
    settle(w, a4, Recommend(proposal_saying("by 4")))
  let written = kinds(w)
  let assert Ok(Recommended(still)) =
    settle(w, a1, Recommend(proposal_saying("by 1")))
  assert still.recommendation.output == "by 4"
  assert first.recommendation.output == "by 4"
  assert kinds(w) == written
  assert list.count(written, fn(k) { k == "recommended" }) == 1
  assert list.length(still.attempts) == 3
}

/// The very old try wins when it comes first: a good output is taken
/// whatever the number, and a later one from the fresh try is not.
pub fn the_first_recommendation_wins_whatever_order_test() {
  let w = world.new()
  let a1 = open15(w)
  let a2 = opened(settle(w, a1, failed()))
  let newer = newer_attempt(w)
  let assert Ok(Recommended(first)) =
    settle(w, a1, Recommend(proposal_saying("old")))
  let assert Ok(Recommended(_)) =
    settle(w, a2, Recommend(proposal_saying("fresh")))
  let assert Ok(Recommended(last)) =
    settle(w, newer, Recommend(proposal_saying("newer")))
  assert first.recommendation.output == "old"
  assert last.recommendation.output == "old"
  assert list.count(kinds(w), fn(k) { k == "recommended" }) == 1
}

/// After a late one, another late one from another holder is not taken.
pub fn a_late_one_cannot_be_followed_by_another_test() {
  let w = world.new()
  let a = open15(w)
  let b = opened(attempt(w))
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
  let assert Ok(Recommended(late)) =
    settle(w, a, Recommend(proposal_saying("first late")))
  let assert Ok(Recommended(again)) =
    settle(w, b, Recommend(proposal_saying("second late")))
  assert again.recommendation.output == "first late"
  assert late.recommendation.output == "first late"
  assert list.count(kinds(w), fn(k) { k == "recommended" }) == 1
  assert notices(w) == 1
}

// -- 3. The settlement notice and what a follower reads, per ending ------------

/// Each ending admits one notice; a follower reading the key on it finds
/// the record not begun with that cause (`read_record`), and `read` refuses
/// with the ending. A late recommendation after it adds no notice: the
/// follower that already handled the ending is not told; reading again
/// finds the expired occurrence.
fn follower(ending: Ending, refused: decisions.Refusal) {
  let w = world.new()
  let a = ended(w, ending)
  let cause = cause_of(ending)
  // A lapse not yet written is written by the first verb that finds it;
  // a read writes nothing and admits nothing.
  case ending {
    LapsedUnwritten -> {
      assert notices(w) == 0
      let assert Ok(decisions.NotBegun(pending)) = read(w)
      assert pending.ended == None
      let assert Ok(Ended(DeadlinePassed)) = attempt(w)
      Nil
    }
    _ -> Nil
  }
  assert notices(w) == 1
  let assert [notice] = memory.notices(w.db)
  assert notice == store.Notice(point: "exp.reply", occurrence: key)
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.ended == Some(cause)
  assert world.in_tx(w, decisions.read(desk(), _, occurrence: key))
    == Error(refused)
  case settle(w, a, Recommend(proposal())) {
    Ok(Recommended(late)) -> {
      assert late.status == occurrence.Expired(cause)
      let assert Ok(decisions.Begun(_)) = read(w)
      let assert Ok(known) =
        world.in_tx(w, decisions.read(desk(), _, occurrence: key))
      assert known.status == occurrence.Expired(cause)
    }
    Ok(Ended(Superseded(_))) -> Nil
    other -> panic as string.inspect(other)
  }
  assert notices(w) == 1
}

pub fn follower_of_a_lapse_test() {
  follower(Lapsed, decisions.EndedBefore(ending.DeadlinePassed))
}

pub fn follower_of_an_unwritten_lapse_test() {
  follower(LapsedUnwritten, decisions.EndedBefore(ending.DeadlinePassed))
}

pub fn follower_of_a_supersession_test() {
  follower(
    SupersededBy,
    decisions.EndedBefore(ending.Superseded(expecting.event)),
  )
}

pub fn follower_of_a_withdrawal_test() {
  follower(WithdrawnBy, decisions.EndedBefore(ending.Withdrawn("moot")))
}

/// `read` on a key that gave up refuses it as given up, with the failure
/// (fix c): a withdrawal whose reason is "gave up" stays a withdrawal.
pub fn follower_of_a_give_up_reads_a_give_up_test() {
  follower(
    GaveUpBy,
    decisions.EndedBefore(ending.GaveUp(expecting.gave_up_failure())),
  )
  let w = world.new()
  let _ = open15(w)
  let assert Ok(Ended(_)) = withdraw(w, "gave up")
  assert world.in_tx(w, decisions.read(desk(), _, occurrence: key))
    == Error(decisions.EndedBefore(ending.Withdrawn("gave up")))
}

// -- 4. Audit: a good output after a give-up -------------------------------------

fn archive() {
  learning.Archive(
    render: fn(_) { Ok("prompt") },
    reads: fn(_) { [] },
    content: fn(_) { Ok("x") },
  )
}

/// From the record alone: the give-up entry precedes the recommendation,
/// at or before its time, and the occurrence folds `Expired(GaveUp)`; the
/// failure that led to it is the attempt before it. The learning export
/// takes it, `tally` judges nothing, a replay answers and judges nothing.
pub fn audit_of_a_good_output_after_a_give_up_test() {
  let w = world.new()
  let a = open15(w)
  let b = opened(attempt(w))
  world.at(w, minutes(3))
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
  world.at(w, minutes(4))
  let assert Ok(Recommended(late)) = settle(w, b, Recommend(proposal()))
  let stored = memory.entries(w.db, key)
  assert list.map(stored, fn(s) { #(s.seq, s.kind) })
    == [
      #(1, "expected"),
      #(2, "attempt_failed"),
      #(3, "expired"),
      #(4, "recommended"),
    ]
  let assert [_, failure, ending, recommended] = stored
  assert string.contains(failure.event, "provider gone")
  assert string.contains(ending.event, "\"gave_up\"")
  assert failure.at == ending.at
  assert ending.at == t(minutes(3))
  assert recommended.at == t(minutes(4))
  assert late.status
    == occurrence.Expired(ending.GaveUp(expecting.gave_up_failure()))
  // As of the give-up, nothing was recommended.
  assert occurrence.as_of(late, t(minutes(3)))
    |> result_is_error
  // The learning export takes it; it is judged by nobody.
  let assert Ok(example) =
    learning.example(late, as_of: t(minutes(4)), from: archive())
  assert learning.known(example).status
    == occurrence.Expired(ending.GaveUp(expecting.gave_up_failure()))
  assert learning.tally([late]) |> learning.total
    == learning.Tally(agreed: 0, judged: 0, rejected: 0, right: 0, assessed: 0)
  let replay =
    learning.replay([example], echo_model(), same: fn(x, y) { x == y })
  assert replay.tally.judged == 0
  assert replay.unanswered == []
  // The export refuses a time before the recommendation.
  assert learning.example(late, as_of: t(minutes(3)), from: archive())
    == Error(learning.NotYetRecommended)
}

fn result_is_error(r: Result(a, b)) -> Bool {
  case r {
    Ok(_) -> False
    Error(_) -> True
  }
}

fn echo_model() -> model.Model(String) {
  model.new(fn(_, _) {
    Ok(Recommendation(
      "echo",
      Agent("echo", "1"),
      RuleFired("r"),
      [],
      vocabulary.no_reads,
    ))
  })
}

/// Coverage counts a give-up before and after a late output alike (fix
/// b): the record is counted by the ending before its recommendation.
pub fn coverage_counts_the_give_up_whatever_came_after_test() {
  let w = world.new()
  let a = open15(w)
  let b = opened(attempt(w))
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
  let assert Ok(before) = read(w)
  assert learning.coverage([before])
    == learning.Coverage(
      expected: 1,
      recommended_in_time: 0,
      superseded_before: 0,
      lapsed_before: 0,
      still_expected: 0,
      withdrawn_before: 0,
      gave_up_before: 1,
    )
  let assert Ok(Recommended(_)) = settle(w, b, Recommend(proposal()))
  let assert Ok(after) = read(w)
  assert learning.coverage([after]) == learning.coverage([before])
}

/// An assessment is accepted on a late output nobody saw (it is settled),
/// and `tally` counts it toward accuracy. Pinned: the same as for a late
/// output after a lapse in 0.5.0.
pub fn an_assessment_of_a_late_output_counts_test() {
  let w = world.new()
  let a = ended(w, GaveUpBy)
  let assert Ok(Recommended(_)) = settle(w, a, Recommend(proposal()))
  let assert Ok(assessed) =
    world.in_tx(w, decisions.assess(
      desk(),
      _,
      occurrence: key,
      finding: vocabulary.Assessment(
        finding: vocabulary.Right,
        evidence: vocabulary.Ref("audit", "a1", "1"),
        source: "auditor",
        known_at: t(minutes(30)),
      ),
    ))
  assert { learning.tally([assessed]) |> learning.total }.assessed == 1
}

// -- 5. Give-up edges --------------------------------------------------------------

/// A give-up from a stale try writes no failed attempt, and its ending
/// keeps its failure (fix a). For a newer try (taken in a transaction that
/// wrote a failure and rolled back) on a key with no recorded failure, the
/// record still says why it gave up.
pub fn a_newer_try_gives_up_with_its_failure_on_the_ending_test() {
  let w = world.new()
  let _ = open15(w)
  let newer = newer_attempt(w)
  assert decisions.attempt_number(newer) == 2
  let assert Ok(Ended(cause)) = settle(w, newer, gave_up())
  assert cause == ending.GaveUp(expecting.gave_up_failure())
  assert kinds(w) == ["expected", "expired"]
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  assert pending.attempts == []
  assert pending.ended == Some(ending.GaveUp(expecting.gave_up_failure()))
  assert head(w).ended
    == Some(
      ending.BeforeRecommendation(ending.GaveUp(expecting.gave_up_failure())),
    )
}

/// The same with an older try: the record's last failed attempt is another
/// try's ("provider timed out"), and the ending keeps the give-up's own
/// ("provider gone").
pub fn an_older_try_gives_up_with_its_own_failure_test() {
  let w = world.new()
  let a = open15(w)
  let b = opened(attempt(w))
  let _ = opened(settle(w, a, failed()))
  let assert Ok(Ended(_)) = settle(w, b, gave_up())
  let assert Ok(decisions.NotBegun(pending)) = read(w)
  let assert [only] = pending.attempts
  assert only.failure == model.failure(model.Raised("provider timed out"))
  assert pending.ended == Some(ending.GaveUp(expecting.gave_up_failure()))
  assert list.any(memory.entries(w.db, key), fn(s) {
    s.kind == "expired" && string.contains(s.event, "provider gone")
  })
}

/// GaveUp racing `happened`: whichever commits first ends the key; the
/// other writes nothing; one notice.
pub fn give_up_then_happened_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
  let assert Ok(supersession) =
    world.in_tx(w, decisions.happened(desk(), _, expecting.event, about: ana))
  assert supersession.not_begun == []
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  assert notices(w) == 1
  // A late output after the give-up is kept, then a happened leaves it.
  let assert Ok(Recommended(_)) = settle(w, a, Recommend(proposal()))
  let assert Ok(after) =
    world.in_tx(w, decisions.happened(desk(), _, expecting.event, about: ana))
  assert after.expired == []
  assert notices(w) == 1
}

pub fn happened_then_give_up_test() {
  let w = world.new()
  let a = open15(w)
  supersede(w)
  let assert Ok(Ended(Superseded(_))) = settle(w, a, gave_up())
  assert kinds(w) == ["expected", "expired"]
  assert notices(w) == 1
}

/// Both in one transaction, give-up first: the supersession finds the
/// key ended and leaves it.
pub fn give_up_and_happened_in_one_transaction_test() {
  let w = world.new()
  let a = open15(w)
  let assert Ok(not_begun) =
    world.in_tx(w, fn(tx) {
      let assert Ok(Ended(ending.GaveUp(_))) =
        decisions.settle(desk(), tx, attempt: a, with: gave_up())
      decisions.happened(desk(), tx, expecting.event, about: ana)
      |> result_map(fn(s) { s.not_begun })
    })
  assert not_begun == []
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  assert notices(w) == 1
}

fn result_map(r: Result(a, e), f: fn(a) -> b) -> Result(b, e) {
  case r {
    Ok(v) -> Ok(f(v))
    Error(e) -> Error(e)
  }
}

// -- Legacy 0.5.0 records (written through the port) --------------------------------

fn names_json() {
  [
    #("point", json.string("exp.reply")),
    #(
      "trigger",
      json.object([
        #("kind", json.string("message")),
        #("id", json.string("m1")),
      ]),
    ),
    #(
      "subject",
      json.object([
        #("kind", json.string("party")),
        #("id", json.string("ana")),
      ]),
    ),
  ]
}

fn failed_json() -> String {
  json.object(
    list.append(names_json(), [
      #(
        "failure",
        json.object([
          #("t", json.string("raised")),
          #("reason", json.string("x")),
        ]),
      ),
      #("evidence", json.preprocessed_array([])),
    ]),
  )
  |> json.to_string
}

fn legacy(w: World, rows: List(#(String, String))) -> Nil {
  let stored =
    list.index_map(rows, fn(row, index) {
      store.Stored(seq: index + 1, at: world.t0(), kind: row.0, event: row.1)
    })
  world.commit(w.db, fn(tx) {
    let head =
      store.Head(
        point: "exp.reply",
        subject: ana,
        status: store.Pending,
        awaiting: [],
        due: None,
        arrived: world.t0(),
        approved: [],
        may_not_decide: [],
        review_pending: False,
        ended: None,
        attempts: 0,
        last_failure: None,
      )
    let assert Ok(Nil) = memory.port().append(tx, key, head, stored)
    Nil
  })
}

/// GaveUp on a legacy undated expectation ends it (the one way, besides
/// withdraw and a new expect, to end it): one notice, the attempt
/// recorded; a late output after it starts `Expired(GaveUp)` though the
/// record never had a deadline.
pub fn give_up_on_a_legacy_undated_record_test() {
  let w = world.new()
  legacy(w, [#("expected", json.to_string(json.object(names_json())))])
  let a = opened(attempt(w))
  assert decisions.attempt_due(a) == None
  let assert Ok(Ended(ending.GaveUp(_))) = settle(w, a, gave_up())
  assert kinds(w) == ["expected", "attempt_failed", "expired"]
  assert notices(w) == 1
  assert wake_times(w) == []
  let assert Ok(Recommended(late)) = settle(w, a, Recommend(proposal()))
  assert late.status
    == occurrence.Expired(ending.GaveUp(expecting.gave_up_failure()))
  assert notices(w) == 1
  invariants(w)
}

/// A legacy attempts-only record (0.5.0 `record_failure` on a
/// never-expected key) is not expected: `attempt` and `settle(GaveUp)`
/// answer `NotExpected` and the record is unchanged. `coverage` counts it
/// nowhere: only an expected record counts by its ending.
pub fn a_give_up_on_a_legacy_attempts_only_record_is_not_expected_test() {
  let w = world.new()
  legacy(w, [#("attempt_failed", failed_json())])
  assert attempt(w) == Error(decisions.NotExpected)
  // An attempt taken while the key was expected elsewhere, or before its
  // expectation rolled back, settles nothing here either.
  let elsewhere = world.new()
  let a = open15(elsewhere)
  assert settle(w, a, gave_up()) == Error(decisions.NotExpected)
  assert kinds(w) == ["attempt_failed"]
  assert notices(w) == 0
  let assert Ok(record) = read(w)
  let c = learning.coverage([record])
  assert c.expected == 0
  assert c.gave_up_before == 0
}

/// A stale GaveUp after a recommendation writes nothing (and does not end
/// the occurrence).
pub fn a_stale_give_up_after_a_recommendation_test() {
  let w = world.new()
  let a = open15(w)
  let b = opened(attempt(w))
  let assert Ok(Recommended(occ)) = settle(w, a, Recommend(proposal()))
  let written = kinds(w)
  let assert Ok(Recommended(still)) = settle(w, b, gave_up())
  assert still.status == occ.status
  let assert occurrence.Awaiting(_) = still.status
  assert kinds(w) == written
  assert notices(w) == 0
}
