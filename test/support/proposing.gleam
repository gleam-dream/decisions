//// Test set-up for recommending: a proposal kept with the trigger and the
//// subject its key's expectation names, so a test that only needs an
//// occurrence states what the record is about in one place.
////
//// `recommend` and `recommend_once` expect the key for a day and
//// recommend it in one `decisions.recommend_once`, and return the
//// occurrence it made or found. The tests of the verb itself call
//// `decisions.recommend_once` (`test/one_door_test.gleam`).

import decisions.{type Desk, type Key, type Proposal, type Refusal}
import decisions/occurrence.{type Occurrence}
import decisions/vocabulary.{
  type HangsFrom, type Manifest, type Recommendation, type Subject, type Trigger,
}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// A proposal with the trigger and subject of its expectation.
pub type Proposed(output) {
  Proposed(trigger: Trigger, about: Subject, proposal: Proposal(output))
}

pub fn proposal(
  trigger trigger: Trigger,
  about about: Subject,
  context context: Manifest,
  recommending recommendation: Recommendation(o),
) -> Proposed(o) {
  Proposed(
    trigger:,
    about:,
    proposal: decisions.proposal(context:, recommending: recommendation),
  )
}

pub fn asked_by(proposed: Proposed(o), requester: String) -> Proposed(o) {
  Proposed(
    ..proposed,
    proposal: decisions.asked_by(proposed.proposal, requester),
  )
}

pub fn hanging_from(proposed: Proposed(o), parent: HangsFrom) -> Proposed(o) {
  Proposed(
    ..proposed,
    proposal: decisions.hanging_from(proposed.proposal, parent),
  )
}

pub fn valid_until(
  proposed: Proposed(o),
  at deadline: Timestamp,
) -> Proposed(o) {
  Proposed(
    ..proposed,
    proposal: decisions.valid_until(proposed.proposal, at: deadline),
  )
}

/// The proposal alone, as `settle` takes it.
pub fn bare(proposed: Proposed(o)) -> Proposal(o) {
  proposed.proposal
}

/// The expectation `recommend` and `recommend_once` write: due in a day.
pub fn expectation(proposed: Proposed(o)) -> decisions.Expectation {
  decisions.expectation(
    trigger: proposed.trigger,
    about: proposed.about,
    recommend_by: decisions.Within(duration.hours(24)),
    tries: tries(20),
  )
}

/// `decisions.recommend_once` under a fresh key.
pub fn recommend(
  desk: Desk(o, k, tx),
  tx: tx,
  proposed: Proposed(o),
) -> Result(Occurrence(o), Refusal) {
  once(desk, tx, decisions.new_key(desk, tx), proposed)
}

/// `decisions.recommend_once` under `key`.
pub fn recommend_once(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  proposal proposed: Proposed(o),
) -> Result(Occurrence(o), Refusal) {
  once(desk, tx, key_of(key), proposed)
}

/// `decisions.recommend_once` with the proposal's own expectation, as it
/// answers: the key's standing, for a key that may have ended.
pub fn recommend_once_standing(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  proposal proposed: Proposed(o),
) -> Result(decisions.Standing(o), Refusal) {
  decisions.recommend_once(
    desk,
    tx,
    key: key_of(key),
    expectation: expectation(proposed),
    proposal: proposed.proposal,
  )
}

fn once(
  desk: Desk(o, k, tx),
  tx: tx,
  key: Key,
  proposed: Proposed(o),
) -> Result(Occurrence(o), Refusal) {
  case
    decisions.recommend_once(
      desk,
      tx,
      key:,
      expectation: expectation(proposed),
      proposal: proposed.proposal,
    )
  {
    Ok(decisions.Recommended(found)) -> Ok(found)
    Ok(standing) ->
      panic as {
        "recommend_once left no occurrence: " <> string.inspect(standing)
      }
    Error(refusal) -> Error(refusal)
  }
}

/// A key a test names. Crashes on text that is not one: it is set-up.
pub fn key_of(text: String) -> Key {
  let assert Ok(key) = decisions.key(text) as "a test's key is a key"
  key
}

/// `n` tries, which must be at least one.
pub fn tries(n: Int) -> decisions.Tries {
  let assert Ok(tries) = decisions.tries(n)
  tries
}

/// Abandon the key's expectation as one try: `attempt`, then `settle`
/// with `Abandon(reason)`. A key that is not open answers its standing.
pub fn abandon(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: decisions.Key,
  reason reason: String,
) -> Result(decisions.Standing(o), Refusal) {
  case decisions.attempt(desk, tx, key:) {
    Ok(decisions.Open(attempt)) ->
      decisions.settle(desk, tx, attempt:, with: decisions.Abandon(reason))
    other -> other
  }
}
