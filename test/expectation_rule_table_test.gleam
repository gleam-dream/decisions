//// The settle rule table of ADR 0094, cell by cell: every state of the
//// key x every outcome x every kind of attempt number. Each test is named
//// `rt_<state>_<outcome>_<number>`:
////
//// - state: `open` (before recommend_by), `last_try` (open, and the fresh
////   try is the last of its tries), `lapsed_unwritten` (recommend_by
////   passed, the wake-up not delivered), `lapsed` (expiry written),
////   `abandoned`, `gave_up`, `superseded`, `recommended`;
//// - number: `older` (a try already failed and recorded), `fresh` (count +
////   1), `newer` (count + 2: taken in a transaction that wrote a fresh
////   failure and rolled back).
////
//// Every key starts the same way: expected for 15 minutes, attempt 1
//// failed and recorded, so the older try is number 1, the fresh one 2 and
//// the newer one 3. A `last_try` key is given two tries, so it has no
//// newer one: its fresh failure ends it. Each cell checks what is appended, the answer, the
//// settlement notices, that settling the same try again writes nothing,
//// and the record invariants.

import decisions.{type Attempt, Abandon, Ended, Open, Recommend, Recommended}
import decisions/ending.{DeadlinePassed, Superseded}
import decisions/memory
import decisions/occurrence
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import support/expecting.{
  abandon, attempt, deliver, failed, gave_up, invariants, kinds, newer_attempt,
  notices, open15, open15_with, opened, proposal_saying, settle, supersede,
}
import support/proposing
import support/world

type KeyState {
  KOpen
  KLastTry
  KLapsedUnwritten
  KLapsed
  KAbandoned
  KGaveUp
  KSuperseded
  KRecommended
}

type Outcome {
  ORecommend
  OFailed
  OGaveUp
  OAbandon
}

type Number {
  Older
  Fresh
  Newer
}

/// What the cell must answer.
type Answer {
  AOpen(number: Int)
  /// Recommended; `expired` is the cause it starts expired with, or "" for
  /// one the policy ran on; `output` the recommendation it holds.
  ARec(expired: String, output: String)
  AEnded(cause: ending.ExpiryCause)
}

fn cell(state: KeyState, outcome: Outcome, number: Number) -> Nil {
  let w = world.new()
  let older = case state {
    KLastTry -> open15_with(w, 2)
    _ -> open15(w)
  }
  let fresh = opened(settle(w, older, failed()))
  // A last try has no newer one: its fresh failure ends the key.
  let newer = case state {
    KLastTry -> None
    _ -> Some(newer_attempt(w))
  }
  assert decisions.attempt_number(older) == 1
  assert decisions.attempt_number(fresh) == 2
  assert kinds(w) == ["expected", "attempt_failed"]
  // The key's state.
  case state {
    KOpen | KLastTry -> Nil
    KLapsedUnwritten -> world.at(w, expecting.minutes(20))
    KLapsed -> {
      world.at(w, expecting.minutes(20))
      assert deliver(w) == 1
      Nil
    }
    KAbandoned -> {
      let assert Ok(Ended(_)) = abandon(w, "moot")
      Nil
    }
    KGaveUp -> {
      // A stale give-up: ends the key without changing the count.
      let assert Ok(Ended(ending.GaveUp(_))) = settle(w, older, gave_up())
      Nil
    }
    KSuperseded -> supersede(w)
    KRecommended -> {
      let assert Ok(Recommended(_)) =
        settle(w, older, Recommend(proposing.bare(proposal_saying("first"))))
      Nil
    }
  }
  let before = kinds(w)
  let notices_before = notices(w)
  let a: Attempt = case number {
    Older -> older
    Fresh -> fresh
    Newer -> {
      let assert Some(newer) = newer
      assert decisions.attempt_number(newer) == 3
      newer
    }
  }
  let o = case outcome {
    ORecommend -> Recommend(proposing.bare(proposal_saying("late")))
    OFailed -> failed()
    OGaveUp -> gave_up()
    OAbandon -> Abandon("stop")
  }
  let #(appended, answer, notices_after) = expected(state, outcome, number)
  let result = settle(w, a, o)
  let got = case result {
    Ok(Open(next)) -> AOpen(decisions.attempt_number(next))
    Ok(Recommended(occ)) ->
      ARec(
        expired: case occ.status {
          occurrence.Expired(cause) -> string.inspect(cause)
          _ -> ""
        },
        output: occ.recommendation.output,
      )
    Ok(Ended(cause)) -> AEnded(cause)
    Error(refusal) -> panic as { "refused " <> string.inspect(refusal) }
  }
  assert got == answer
  let after = kinds(w)
  let added = list.drop(after, list.length(before))
  case state, outcome {
    // The policy runs and may append its own entries after.
    KOpen, ORecommend | KLastTry, ORecommend -> {
      assert list.take(added, 1) == appended
      assert !list.contains(added, "expired")
    }
    _, _ -> {
      assert added == appended
    }
  }
  assert list.take(after, list.length(before)) == before
  assert notices(w) == notices_before + notices_after
  // A give-up is stored as its own cause.
  case list.contains(appended, "expired"), outcome, state {
    True, OGaveUp, KOpen | True, OGaveUp, KLastTry | True, OFailed, KLastTry -> {
      let assert Ok(last) =
        list.last(memory.entries(w.db, proposing.key_of(expecting.key)))
      assert string.contains(last.event, "\"gave_up\"")
    }
    True, OAbandon, KOpen | True, OAbandon, KLastTry -> {
      let assert Ok(last) =
        list.last(memory.entries(w.db, proposing.key_of(expecting.key)))
      assert string.contains(last.event, "\"abandoned\"")
    }
    _, _, _ -> Nil
  }
  // The same try settled again writes nothing more.
  let _ = settle(w, a, o)
  assert kinds(w) == after
  assert notices(w) == notices_before + notices_after
  invariants(w)
  // The key never goes back to Open once ended or recommended.
  case got {
    AOpen(_) -> Nil
    _ -> {
      let assert Ok(standing) = attempt(w)
      let assert False = case standing {
        Open(_) -> True
        _ -> False
      }
      Nil
    }
  }
}

/// The rule table: what is appended (kinds, before any policy entries for
/// a recommendation the policy runs on), the answer, how many settlement
/// notices are added.
fn expected(
  state: KeyState,
  outcome: Outcome,
  number: Number,
) -> #(List(String), Answer, Int) {
  let late = fn(cause) { ARec(string.inspect(cause), "late") }
  case state, outcome, number {
    KOpen, ORecommend, _ -> #(["recommended"], ARec("", "late"), 0)
    KOpen, OFailed, Fresh -> #(["attempt_failed"], AOpen(3), 0)
    KOpen, OFailed, _ -> #([], AOpen(2), 0)
    KOpen, OGaveUp, Fresh -> #(
      ["attempt_failed", "expired"],
      AEnded(ending.GaveUp(expecting.gave_up_failure())),
      1,
    )
    KOpen, OGaveUp, _ -> #(
      ["expired"],
      AEnded(ending.GaveUp(expecting.gave_up_failure())),
      1,
    )
    KOpen, OAbandon, _ -> #(["expired"], AEnded(ending.Abandoned("stop")), 1)
    KLastTry, OFailed, Fresh -> #(
      ["attempt_failed", "expired"],
      AEnded(ending.GaveUp(expecting.failed_failure())),
      1,
    )
    KLastTry, _, _ -> expected(KOpen, outcome, number)
    KLapsedUnwritten, ORecommend, _ -> #(
      ["expired", "recommended"],
      late(DeadlinePassed),
      1,
    )
    KLapsedUnwritten, _, _ -> #(["expired"], AEnded(DeadlinePassed), 1)
    KLapsed, ORecommend, _ -> #(["recommended"], late(DeadlinePassed), 0)
    KLapsed, _, _ -> #([], AEnded(DeadlinePassed), 0)
    KAbandoned, ORecommend, _ -> #(
      ["recommended"],
      late(ending.Abandoned("moot")),
      0,
    )
    KAbandoned, _, _ -> #([], AEnded(ending.Abandoned("moot")), 0)
    KGaveUp, ORecommend, _ -> #(
      ["recommended"],
      late(ending.GaveUp(expecting.gave_up_failure())),
      0,
    )
    KGaveUp, _, _ -> #(
      [],
      AEnded(ending.GaveUp(expecting.gave_up_failure())),
      0,
    )
    KSuperseded, _, _ -> #([], AEnded(Superseded(expecting.event)), 0)
    KRecommended, _, _ -> #([], ARec("", "first"), 0)
  }
}

pub fn rt_open_recommend_older_test() {
  cell(KOpen, ORecommend, Older)
}

pub fn rt_open_recommend_fresh_test() {
  cell(KOpen, ORecommend, Fresh)
}

pub fn rt_open_recommend_newer_test() {
  cell(KOpen, ORecommend, Newer)
}

pub fn rt_open_failed_older_test() {
  cell(KOpen, OFailed, Older)
}

pub fn rt_open_failed_fresh_test() {
  cell(KOpen, OFailed, Fresh)
}

pub fn rt_open_failed_newer_test() {
  cell(KOpen, OFailed, Newer)
}

pub fn rt_open_gave_up_older_test() {
  cell(KOpen, OGaveUp, Older)
}

pub fn rt_open_gave_up_fresh_test() {
  cell(KOpen, OGaveUp, Fresh)
}

pub fn rt_open_gave_up_newer_test() {
  cell(KOpen, OGaveUp, Newer)
}

pub fn rt_last_try_recommend_older_test() {
  cell(KLastTry, ORecommend, Older)
}

pub fn rt_last_try_recommend_fresh_test() {
  cell(KLastTry, ORecommend, Fresh)
}

pub fn rt_last_try_failed_older_test() {
  cell(KLastTry, OFailed, Older)
}

pub fn rt_last_try_failed_fresh_test() {
  cell(KLastTry, OFailed, Fresh)
}

pub fn rt_last_try_gave_up_older_test() {
  cell(KLastTry, OGaveUp, Older)
}

pub fn rt_last_try_gave_up_fresh_test() {
  cell(KLastTry, OGaveUp, Fresh)
}

pub fn rt_lapsed_unwritten_recommend_older_test() {
  cell(KLapsedUnwritten, ORecommend, Older)
}

pub fn rt_lapsed_unwritten_recommend_fresh_test() {
  cell(KLapsedUnwritten, ORecommend, Fresh)
}

pub fn rt_lapsed_unwritten_recommend_newer_test() {
  cell(KLapsedUnwritten, ORecommend, Newer)
}

pub fn rt_lapsed_unwritten_failed_older_test() {
  cell(KLapsedUnwritten, OFailed, Older)
}

pub fn rt_lapsed_unwritten_failed_fresh_test() {
  cell(KLapsedUnwritten, OFailed, Fresh)
}

pub fn rt_lapsed_unwritten_failed_newer_test() {
  cell(KLapsedUnwritten, OFailed, Newer)
}

pub fn rt_lapsed_unwritten_gave_up_older_test() {
  cell(KLapsedUnwritten, OGaveUp, Older)
}

pub fn rt_lapsed_unwritten_gave_up_fresh_test() {
  cell(KLapsedUnwritten, OGaveUp, Fresh)
}

pub fn rt_lapsed_unwritten_gave_up_newer_test() {
  cell(KLapsedUnwritten, OGaveUp, Newer)
}

pub fn rt_lapsed_recommend_older_test() {
  cell(KLapsed, ORecommend, Older)
}

pub fn rt_lapsed_recommend_fresh_test() {
  cell(KLapsed, ORecommend, Fresh)
}

pub fn rt_lapsed_recommend_newer_test() {
  cell(KLapsed, ORecommend, Newer)
}

pub fn rt_lapsed_failed_older_test() {
  cell(KLapsed, OFailed, Older)
}

pub fn rt_lapsed_failed_fresh_test() {
  cell(KLapsed, OFailed, Fresh)
}

pub fn rt_lapsed_failed_newer_test() {
  cell(KLapsed, OFailed, Newer)
}

pub fn rt_lapsed_gave_up_older_test() {
  cell(KLapsed, OGaveUp, Older)
}

pub fn rt_lapsed_gave_up_fresh_test() {
  cell(KLapsed, OGaveUp, Fresh)
}

pub fn rt_lapsed_gave_up_newer_test() {
  cell(KLapsed, OGaveUp, Newer)
}

pub fn rt_abandoned_recommend_older_test() {
  cell(KAbandoned, ORecommend, Older)
}

pub fn rt_abandoned_recommend_fresh_test() {
  cell(KAbandoned, ORecommend, Fresh)
}

pub fn rt_abandoned_recommend_newer_test() {
  cell(KAbandoned, ORecommend, Newer)
}

pub fn rt_abandoned_failed_older_test() {
  cell(KAbandoned, OFailed, Older)
}

pub fn rt_abandoned_failed_fresh_test() {
  cell(KAbandoned, OFailed, Fresh)
}

pub fn rt_abandoned_failed_newer_test() {
  cell(KAbandoned, OFailed, Newer)
}

pub fn rt_abandoned_gave_up_older_test() {
  cell(KAbandoned, OGaveUp, Older)
}

pub fn rt_abandoned_gave_up_fresh_test() {
  cell(KAbandoned, OGaveUp, Fresh)
}

pub fn rt_abandoned_gave_up_newer_test() {
  cell(KAbandoned, OGaveUp, Newer)
}

pub fn rt_gave_up_recommend_older_test() {
  cell(KGaveUp, ORecommend, Older)
}

pub fn rt_gave_up_recommend_fresh_test() {
  cell(KGaveUp, ORecommend, Fresh)
}

pub fn rt_gave_up_recommend_newer_test() {
  cell(KGaveUp, ORecommend, Newer)
}

pub fn rt_gave_up_failed_older_test() {
  cell(KGaveUp, OFailed, Older)
}

pub fn rt_gave_up_failed_fresh_test() {
  cell(KGaveUp, OFailed, Fresh)
}

pub fn rt_gave_up_failed_newer_test() {
  cell(KGaveUp, OFailed, Newer)
}

pub fn rt_gave_up_gave_up_older_test() {
  cell(KGaveUp, OGaveUp, Older)
}

pub fn rt_gave_up_gave_up_fresh_test() {
  cell(KGaveUp, OGaveUp, Fresh)
}

pub fn rt_gave_up_gave_up_newer_test() {
  cell(KGaveUp, OGaveUp, Newer)
}

pub fn rt_superseded_recommend_older_test() {
  cell(KSuperseded, ORecommend, Older)
}

pub fn rt_superseded_recommend_fresh_test() {
  cell(KSuperseded, ORecommend, Fresh)
}

pub fn rt_superseded_recommend_newer_test() {
  cell(KSuperseded, ORecommend, Newer)
}

pub fn rt_superseded_failed_older_test() {
  cell(KSuperseded, OFailed, Older)
}

pub fn rt_superseded_failed_fresh_test() {
  cell(KSuperseded, OFailed, Fresh)
}

pub fn rt_superseded_failed_newer_test() {
  cell(KSuperseded, OFailed, Newer)
}

pub fn rt_superseded_gave_up_older_test() {
  cell(KSuperseded, OGaveUp, Older)
}

pub fn rt_superseded_gave_up_fresh_test() {
  cell(KSuperseded, OGaveUp, Fresh)
}

pub fn rt_superseded_gave_up_newer_test() {
  cell(KSuperseded, OGaveUp, Newer)
}

pub fn rt_recommended_recommend_older_test() {
  cell(KRecommended, ORecommend, Older)
}

pub fn rt_recommended_recommend_fresh_test() {
  cell(KRecommended, ORecommend, Fresh)
}

pub fn rt_recommended_recommend_newer_test() {
  cell(KRecommended, ORecommend, Newer)
}

pub fn rt_recommended_failed_older_test() {
  cell(KRecommended, OFailed, Older)
}

pub fn rt_recommended_failed_fresh_test() {
  cell(KRecommended, OFailed, Fresh)
}

pub fn rt_recommended_failed_newer_test() {
  cell(KRecommended, OFailed, Newer)
}

pub fn rt_recommended_gave_up_older_test() {
  cell(KRecommended, OGaveUp, Older)
}

pub fn rt_recommended_gave_up_fresh_test() {
  cell(KRecommended, OGaveUp, Fresh)
}

pub fn rt_recommended_gave_up_newer_test() {
  cell(KRecommended, OGaveUp, Newer)
}

pub fn rt_open_abandon_older_test() {
  cell(KOpen, OAbandon, Older)
}

pub fn rt_open_abandon_fresh_test() {
  cell(KOpen, OAbandon, Fresh)
}

pub fn rt_open_abandon_newer_test() {
  cell(KOpen, OAbandon, Newer)
}

pub fn rt_last_try_abandon_older_test() {
  cell(KLastTry, OAbandon, Older)
}

pub fn rt_last_try_abandon_fresh_test() {
  cell(KLastTry, OAbandon, Fresh)
}

pub fn rt_lapsed_unwritten_abandon_older_test() {
  cell(KLapsedUnwritten, OAbandon, Older)
}

pub fn rt_lapsed_unwritten_abandon_fresh_test() {
  cell(KLapsedUnwritten, OAbandon, Fresh)
}

pub fn rt_lapsed_unwritten_abandon_newer_test() {
  cell(KLapsedUnwritten, OAbandon, Newer)
}

pub fn rt_lapsed_abandon_older_test() {
  cell(KLapsed, OAbandon, Older)
}

pub fn rt_lapsed_abandon_fresh_test() {
  cell(KLapsed, OAbandon, Fresh)
}

pub fn rt_lapsed_abandon_newer_test() {
  cell(KLapsed, OAbandon, Newer)
}

pub fn rt_abandoned_abandon_older_test() {
  cell(KAbandoned, OAbandon, Older)
}

pub fn rt_abandoned_abandon_fresh_test() {
  cell(KAbandoned, OAbandon, Fresh)
}

pub fn rt_abandoned_abandon_newer_test() {
  cell(KAbandoned, OAbandon, Newer)
}

pub fn rt_gave_up_abandon_older_test() {
  cell(KGaveUp, OAbandon, Older)
}

pub fn rt_gave_up_abandon_fresh_test() {
  cell(KGaveUp, OAbandon, Fresh)
}

pub fn rt_gave_up_abandon_newer_test() {
  cell(KGaveUp, OAbandon, Newer)
}

pub fn rt_superseded_abandon_older_test() {
  cell(KSuperseded, OAbandon, Older)
}

pub fn rt_superseded_abandon_fresh_test() {
  cell(KSuperseded, OAbandon, Fresh)
}

pub fn rt_superseded_abandon_newer_test() {
  cell(KSuperseded, OAbandon, Newer)
}

pub fn rt_recommended_abandon_older_test() {
  cell(KRecommended, OAbandon, Older)
}

pub fn rt_recommended_abandon_fresh_test() {
  cell(KRecommended, OAbandon, Fresh)
}

pub fn rt_recommended_abandon_newer_test() {
  cell(KRecommended, OAbandon, Newer)
}
