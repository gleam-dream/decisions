//// How an expectation ends, as the record keeps it and the fold reads it
//// (ADR 0092): withdrawn with a reason, given up with the failure, and a
//// recommendation that comes after a lapse, a withdrawal or a give-up.

import decisions
import decisions/ending
import decisions/entry
import decisions/learning
import decisions/memory.{type Memory}
import decisions/model
import decisions/occurrence
import decisions/store.{Stored}
import decisions/vocabulary.{Ref}
import decisions/wire
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import support/legacy
import support/written

fn fresh() -> Memory {
  let memory = memory.new()
  memory.set_clock(memory, legacy.t0())
  memory
}

fn in15() -> timestamp.Timestamp {
  timestamp.add(legacy.t0(), duration.minutes(15))
}

fn read_record(memory: Memory, key: String) -> decisions.Record(String) {
  let assert Ok(record) =
    memory.transaction(memory, decisions.read_record(legacy.desk(), _, key:))
  record
}

fn give_up() -> model.Failure {
  let assert Ok(reads) =
    vocabulary.reads([Ref(kind: "balance", id: "c1", revision: "r1")])
  model.Failure(
    cause: model.ProviderFailed("llm", "timed out"),
    evidence: [Ref(kind: "exchange", id: "x1", revision: "1")],
    reads:,
  )
}

/// A withdrawal keeps its reason, and a give-up the whole failure it gave
/// up on: cause, evidence and reads, stored as a failed attempt stores
/// them.
pub fn the_new_endings_are_stored_with_what_they_carry_test() {
  assert json.to_string(ending.cause_to_json(ending.Withdrawn("dropped")))
    == "{\"t\":\"withdrawn\",\"reason\":\"dropped\"}"
  assert json.to_string(ending.cause_to_json(ending.GaveUp(give_up())))
    == "{\"t\":\"gave_up\",\"failure\":{\"t\":\"provider_failed\",\"provider\":\"llm\",\"reason\":\"timed out\"},\"evidence\":[{\"kind\":\"exchange\",\"id\":\"x1\",\"revision\":\"1\"}],\"reads\":[{\"kind\":\"balance\",\"id\":\"c1\",\"revision\":\"r1\"}]}"
  let each = [
    ending.DeadlinePassed,
    ending.Superseded("newer"),
    ending.Recalled,
    ending.Withdrawn("dropped"),
    ending.GaveUp(give_up()),
  ]
  assert each
    == list.map(each, fn(cause) {
      let assert Ok(back) =
        json.parse(
          json.to_string(ending.cause_to_json(cause)),
          ending.cause_decoder(),
        )
      back
    })
  let entry =
    entry.Entry(
      seq: 2,
      at: legacy.t0(),
      event: entry.Expired(ending.GaveUp(give_up())),
    )
  let assert Ok(stored) = entry.to_stored(entry, wire.text())
  assert stored.kind == "expired"
  assert entry.from_stored(Stored(..stored, event: stored.event), wire.text())
    == Ok(entry)
}

/// A withdrawn expectation has ended before anything was recommended, with
/// its reason: the record has not begun, is due at nothing, and `read`
/// refuses it with the ending.
pub fn a_withdrawn_expectation_ends_with_its_reason_test() {
  let memory = fresh()
  written.write(memory, "w", [
    written.expected("w", Some(in15())),
    entry.Expired(ending.Withdrawn("customer left")),
  ])
  let assert decisions.NotBegun(pending) = read_record(memory, "w")
  assert pending.ended == Some(ending.Withdrawn("customer left"))
  assert occurrence.pending_head(pending).status == store.Expired
  assert occurrence.pending_head(pending).due == None
  assert occurrence.pending_wake_times(pending) == []
  assert memory.transaction(memory, decisions.read(
      legacy.desk(),
      _,
      occurrence: "w",
    ))
    == Error(decisions.EndedBefore(ending.Withdrawn("customer left")))
}

/// A give-up keeps on its ending the failure it gave up on, whether or not
/// a failed attempt was written for it: a stale give-up, which writes none,
/// still says why (fix a).
pub fn a_give_up_says_why_even_without_an_attempt_of_its_own_test() {
  let memory = fresh()
  written.write(memory, "g", [
    written.expected("g", Some(in15())),
    written.failed("g", model.failure(model.Raised("first"))),
    entry.Expired(ending.GaveUp(give_up())),
  ])
  let assert decisions.NotBegun(pending) = read_record(memory, "g")
  assert pending.ended == Some(ending.GaveUp(give_up()))
  // The one failed attempt on the record is not the failure given up on.
  let assert [attempt] = pending.attempts
  assert attempt.failure == model.failure(model.Raised("first"))
}

/// `read` on a key given up refuses it as given up, with the failure, and
/// not as a withdrawal (fix c).
pub fn read_on_a_key_given_up_refuses_it_as_given_up_test() {
  let memory = fresh()
  written.write(memory, "g", [
    written.expected("g", Some(in15())),
    entry.Expired(ending.GaveUp(give_up())),
  ])
  let refusal =
    memory.transaction(memory, decisions.read(legacy.desk(), _, occurrence: "g"))
  assert refusal == Error(decisions.EndedBefore(ending.GaveUp(give_up())))
  let assert Error(ended) = refusal
  assert decisions.disposition(ended) == decisions.Final
  assert decisions.describe(ended)
    == "ended before it was recommended: gave up: the provider llm failed: timed out"
}

/// A recommendation after a lapse, a withdrawal or a give-up is kept, and
/// the occurrence it begins is expired with that ending: nothing can be
/// decided or released.
pub fn a_late_recommendation_begins_expired_with_the_ending_before_it_test() {
  let endings = [
    #("lapsed", ending.DeadlinePassed),
    #("withdrawn", ending.Withdrawn("customer left")),
    #("gave-up", ending.GaveUp(give_up())),
  ]
  let memory = fresh()
  list.each(endings, fn(pair) {
    let #(key, cause) = pair
    written.write(memory, key, [
      written.expected(key, Some(in15())),
      entry.Expired(cause),
      written.recommended(key, Some(in15())),
    ])
    let assert decisions.Begun(known) = read_record(memory, key)
    assert known.status == occurrence.Expired(cause)
    assert occurrence.ended_before(known) == Some(cause)
    assert occurrence.head(known).status == store.Expired
    assert occurrence.wake_times(known) == []
  })
}

/// Nothing is recommended after a supersession or a recall: a record that
/// holds one does not fold.
pub fn nothing_follows_a_supersession_test() {
  list.each([ending.Superseded("newer"), ending.Recalled], fn(cause) {
    let entries = [
      entry.Entry(
        seq: 1,
        at: legacy.t0(),
        event: written.expected("s", Some(in15())),
      ),
      entry.Entry(seq: 2, at: legacy.t0(), event: entry.Expired(cause)),
      entry.Entry(
        seq: 3,
        at: legacy.t0(),
        event: written.recommended("s", Some(in15())),
      ),
    ]
    assert occurrence.fold("s", entries) == Error(occurrence.NoRecommendation)
  })
}

/// `recommend_once` on a key withdrawn or given up records the late
/// recommendation expired: no policy runs, nothing waits for a verdict.
pub fn recommend_once_after_a_withdrawal_records_it_expired_test() {
  let memory = fresh()
  written.write(memory, "w", [
    written.expected("w", Some(in15())),
    entry.Expired(ending.Withdrawn("customer left")),
  ])
  let assert Ok(known) =
    memory.transaction(memory, decisions.recommend_once(
      legacy.desk(),
      _,
      key: "w",
      proposal: legacy.proposal("w"),
    ))
  assert known.status == occurrence.Expired(ending.Withdrawn("customer left"))
  assert known.policy_version == None
}

/// Coverage counts a record by how its expectation ended before anything
/// was recommended, also when a late recommendation came after (fix b),
/// and one recommended in time as such: the columns sum to `expected`.
pub fn coverage_counts_a_record_by_the_ending_before_its_recommendation_test() {
  let memory = fresh()
  let ended = [
    #("lapsed", ending.DeadlinePassed),
    #("withdrawn", ending.Withdrawn("customer left")),
    #("gave-up", ending.GaveUp(give_up())),
  ]
  list.each(ended, fn(pair) {
    let #(key, cause) = pair
    written.write(memory, key, [
      written.expected(key, Some(in15())),
      entry.Expired(cause),
    ])
    let late = key <> "-late"
    written.write(memory, late, [
      written.expected(late, Some(in15())),
      entry.Expired(cause),
      written.recommended(late, Some(in15())),
    ])
  })
  written.write(memory, "in-time", [
    written.expected("in-time", Some(in15())),
    written.recommended("in-time", Some(in15())),
  ])
  written.write(memory, "open", [written.expected("open", Some(in15()))])
  let keys = [
    "lapsed", "lapsed-late", "withdrawn", "withdrawn-late", "gave-up",
    "gave-up-late", "in-time", "open",
  ]
  let records = list.map(keys, read_record(memory, _))
  let c = learning.coverage(records)
  assert partition(c) == c.expected
  assert c
    == learning.Coverage(
      expected: 8,
      recommended_in_time: 1,
      superseded_before: 0,
      lapsed_before: 2,
      still_expected: 1,
      withdrawn_before: 2,
      gave_up_before: 2,
    )
}

/// Coverage's columns partition the expected records: each expected
/// record counts in exactly one, and a record that only ever held failed
/// attempts counts nowhere, whatever ended it.
pub fn coverage_counts_endings_only_of_expected_records_test() {
  let memory = fresh()
  written.write(memory, "attempts-only", [
    written.failed("attempts-only", model.failure(model.Raised("down"))),
    entry.Expired(ending.Withdrawn("customer left")),
  ])
  written.write(memory, "attempts-only-late", [
    written.failed("attempts-only-late", model.failure(model.Raised("down"))),
    entry.Expired(ending.Withdrawn("customer left")),
    written.recommended("attempts-only-late", Some(in15())),
  ])
  written.write(memory, "expected", [
    written.expected("expected", Some(in15())),
    entry.Expired(ending.GaveUp(give_up())),
  ])
  let records =
    list.map(["attempts-only", "attempts-only-late", "expected"], read_record(
      memory,
      _,
    ))
  let c = learning.coverage(records)
  assert c
    == learning.Coverage(
      expected: 1,
      recommended_in_time: 0,
      superseded_before: 0,
      lapsed_before: 0,
      still_expected: 0,
      withdrawn_before: 0,
      gave_up_before: 1,
    )
  assert partition(c) == c.expected
}

/// The sum of coverage's columns other than `expected`: every expected
/// record counts in exactly one, so it is `expected`.
fn partition(c: learning.Coverage) -> Int {
  c.recommended_in_time
  + c.superseded_before
  + c.lapsed_before
  + c.withdrawn_before
  + c.gave_up_before
  + c.still_expected
}

/// A delegate occurrence that began expired after its expectation was
/// withdrawn or given up still returns to its bundle, unjudged, with the
/// ending: its bundle never waits for ever.
pub fn a_delegate_ended_before_it_began_returns_to_its_bundle_test() {
  let endings = [
    #(ending.Withdrawn("customer left"), "withdrawn: customer left"),
    #(ending.GaveUp(give_up()), "gave up: the provider llm failed: timed out"),
  ]
  list.each(endings, fn(pair) {
    let #(cause, said) = pair
    let assert entry.Recommended(..) as recommended =
      written.recommended("d", Some(in15()))
    let entries = [
      entry.Entry(seq: 1, at: legacy.t0(), event: written.expected("d", None)),
      entry.Entry(seq: 2, at: legacy.t0(), event: entry.Expired(cause)),
      entry.Entry(
        seq: 3,
        at: legacy.t0(),
        event: entry.Recommended(
          ..recommended,
          parent: Some(vocabulary.ParentBundle("bundle-1")),
        ),
      ),
    ]
    let assert Ok(handed) = occurrence.fold("d", entries)
    let assert Some(returned) = decisions.return_of(handed)
    assert decisions.return_bundle(returned) == "bundle-1"
    assert decisions.return_outcome(returned) == decisions.ReturnUnjudged(said)
  })
}

/// Only a cause its stage admits is an ending: before a recommendation an
/// expectation lapses, is superseded, withdrawn or given up; after it an
/// occurrence's validity passes, it is superseded, or its bundle recalls
/// it. Any other pair does not decode, and a record not begun that says it
/// was recalled does not fold.
pub fn an_ending_holds_only_a_cause_its_stage_admits_test() {
  let decoded = fn(ending) {
    json.parse(json.to_string(ending.to_json(ending)), ending.decoder())
  }
  let valid = [
    ending.BeforeRecommendation(ending.DeadlinePassed),
    ending.BeforeRecommendation(ending.Superseded("newer")),
    ending.BeforeRecommendation(ending.Withdrawn("left")),
    ending.BeforeRecommendation(ending.GaveUp(give_up())),
    ending.AfterRecommendation(ending.DeadlinePassed),
    ending.AfterRecommendation(ending.Superseded("newer")),
    ending.AfterRecommendation(ending.Recalled),
  ]
  list.each(valid, fn(ending) {
    assert decoded(ending) == Ok(ending)
  })
  let invalid = [
    ending.BeforeRecommendation(ending.Recalled),
    ending.AfterRecommendation(ending.Withdrawn("left")),
    ending.AfterRecommendation(ending.GaveUp(give_up())),
  ]
  list.each(invalid, fn(ending) {
    let assert Error(_) = decoded(ending)
  })
  let entries = [
    entry.Entry(seq: 1, at: legacy.t0(), event: written.expected("r", None)),
    entry.Entry(seq: 2, at: legacy.t0(), event: entry.Expired(ending.Recalled)),
  ]
  assert occurrence.fold("r", entries) == Error(occurrence.NoRecommendation)
}
