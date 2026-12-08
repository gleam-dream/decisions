//// Where an occurrence stands is a fold of its entries. This module is the
//// whole lifecycle as one pure function, `apply`, and the read side of the
//// record.
////
//// An occurrence moves through nine statuses:
////
//// ```text
//// Recommended ──policy──▶ Awaiting ──verdicts──▶ Accepted ──▶ Held ──▶ Released
////      │  ╲                  │  ╲                   │           │ ╲
////      │   consulting        │   Rejected           │           │  Withdrawn
////      ▼                     ▼                      ▼           ▼
////   Expired               Expired                Refused     Refused
//// ```
////
//// `Accepted` lasts only inside a verb: an accepted output is held or
//// released in the same transaction. `Released`, `Rejected`, `Expired`,
//// `Withdrawn` and `Refused` are settled: nothing changes the outcome
//// after that. Only assessments, effect reports and recorded refusals are
//// appended to a settled occurrence, and, on a sampled one, its review and
//// the showings, notes and expansions that lead to it. This is invariant
//// I3 of `decisions/testing`, which lists the same entries.
////
//// ```gleam
//// import decisions/occurrence
////
//// case occurrence.final(known) {
////   Some(output) -> show(output)
////   None -> show_waiting(known.status)
//// }
//// ```
////
//// `Status` may gain variants in a minor release; match it with a `_`
//// branch where a new status needs no decision of yours.
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/ending.{type ExpiryCause}
import decisions/entry.{type Entry, type Event}
import decisions/item_policy
import decisions/model.{type Failure}
import decisions/policy.{type Eligible, type Outcome, type Step}
import decisions/store
import decisions/vocabulary.{
  type Assessment, type Effect, type Facts, type Item, type Manifest,
  type Parent, type Reason, type Recommendation, type Ref, type Subject,
  type Surface, type Trigger, type Verdict, Approve, Correct, Reject,
}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// Who accepted the final output: a policy version, or the validator whose
/// verdict completed the acceptance.
pub type Decider {
  ByPolicy(version: Int)
  ByValidator(subject: String)
}

/// Where an occurrence stands. Each status carries what is meaningful in
/// it.
pub type Status(output) {
  /// Recommended and not yet settled by the policy. `consulting` names the
  /// decision point it waits for, when the policy consulted one.
  Recommended(consulting: Option(String))
  /// Waiting for verdicts from whoever `eligible` admits.
  Awaiting(eligible: Eligible)
  /// A bundle waits for the items it handed to delegate points
  /// (`outstanding`): the operators have acted on the rest, or nothing else
  /// needed them. Once the last item has returned it waits for the wake-up
  /// that asks the policy again (`returned_at`). Nobody is asked meanwhile
  /// (ADR 0078).
  WaitingForReturns
  /// Accepted and not yet held or released. A verb never ends here.
  Accepted(final: output, by: Decider)
  /// Accepted, and waiting until `until` before release.
  Held(final: output, until: Timestamp, by: Decider)
  /// The final output reached the gated tool under `key`.
  Released(final: output, key: String, by: Decider)
  /// A validator rejected it, for `reason`. Nothing is released.
  Rejected(reason: Reason, by: Decider)
  /// It can no longer be decided or released: its validity passed while it
  /// waited, or an event superseded it, while it waited or was held.
  Expired(cause: ExpiryCause)
  /// The decider, or a holder of the point's `withdrawn_by` set, took the
  /// held output back.
  Withdrawn(by: String)
  /// The guard or the gated tool refused a release nobody waited on.
  Refused(reason: String)
}

/// A recommender's failed attempt under the occurrence's key, before its
/// recommendation: the record's, as `decisions.Attempt` is the right to
/// settle one try.
pub type FailedAttempt {
  FailedAttempt(
    at: Timestamp,
    trigger: Trigger,
    /// Why, with the evidence stored about the attempt and the reads the
    /// model received before it failed, in the order received.
    failure: Failure,
  )
}

/// An occurrence: the record and everything folded from it.
pub type Occurrence(output) {
  Occurrence(
    id: String,
    /// The decision point it is an occurrence of.
    point: String,
    /// Every entry, failed attempts included, in sequence order.
    entries: List(Entry(output)),
    /// Failed attempts made before the recommendation.
    attempts: List(FailedAttempt),
    trigger: Trigger,
    parent: Option(Parent),
    subject: Subject,
    requester: Option(String),
    context: Manifest,
    recommendation: Recommendation(output),
    valid_until: Option(Timestamp),
    /// Facts consulted decision points returned.
    informed: Facts,
    /// The policy version the occurrence was given, once the policy
    /// answered.
    policy_version: Option(Int),
    /// What the applied policy will say as the occurrence goes on waiting.
    later: List(Step),
    /// Sampled for a review after release.
    sampled: Bool,
    status: Status(output),
  )
}

/// A record that has not begun: no recommendation yet. A trigger was
/// received (`expected`), or a recommender failed under the key
/// (`attempts`), or both. `ended` is what ended it before it began: a
/// newer event that superseded it, after which nothing is recommended, or
/// its own deadline, after which a recommendation is still recorded and
/// starts expired.
pub type Pending {
  Pending(
    id: String,
    point: String,
    subject: Subject,
    /// The trigger of the record's first entry.
    trigger: Trigger,
    /// When the record was first written.
    since: Timestamp,
    /// `decisions.expect` recorded that a
    /// recommendation is expected.
    expected: Bool,
    attempts: List(FailedAttempt),
    /// The instant by which a recommendation must exist: the earliest
    /// `recommend_by` the record's expectations carry. The record lapses
    /// at it. `None` when none carries one.
    recommend_by: Option(Timestamp),
    /// The decision deadline the expectations give the occurrence that
    /// follows: the earliest `decide_by` they carry, `None` when none
    /// does. On an expectation 0.5.0 wrote it equals `recommend_by`.
    decide_by: Option(Timestamp),
    /// How the record ended before it began. A lapse happened at
    /// `recommend_by`; its `expired` entry is stamped when the desk wrote
    /// it, which may be later, when no wake-up came.
    ended: Option(ExpiryCause),
  )
}

/// Why entries do not fold into an occurrence.
pub type NotBegun {
  /// There are no entries.
  NoEntries
  /// The record has not begun: it is expected, holds failed attempts, or
  /// was superseded before it began.
  NotYet(pending: Pending)
  /// The entries before the recommendation are not an expectation, a
  /// failed attempt or a supersession, or no recommendation follows the
  /// supersession. A store holding this was written by something other
  /// than the desk.
  NoRecommendation
}

/// Fold a record. An expectation, failed attempts and a supersession may
/// come first; the recommendation, when there is one, follows them.
pub fn fold(
  id: String,
  entries: List(Entry(o)),
) -> Result(Occurrence(o), NotBegun) {
  let #(prefix, rest) =
    list.split_while(entries, fn(entry) {
      case entry.event {
        entry.AttemptFailed(..) | entry.Expected(..) | entry.Expired(..) -> True
        _ -> False
      }
    })
  let attempts = list.filter_map(prefix, attempt)
  case rest, prefix {
    [], [] -> Error(NoEntries)
    [], [first, ..] ->
      case pending(id, first, prefix, attempts) {
        Ok(found) -> Error(NotYet(found))
        Error(Nil) -> Error(NoRecommendation)
      }
    [
      entry.Entry(
        event: entry.Recommended(
          point:,
          trigger:,
          parent:,
          subject:,
          requester:,
          context:,
          recommendation:,
          valid_until:,
        ),
        ..,
      ) as first,
      ..later
    ],
      _
    ->
      case late_start(prefix) {
        // A recommendation after the expectation lapsed, was withdrawn or
        // given up is kept on the record, and the occurrence starts
        // expired with that cause: inert, nothing runs, shows or releases.
        Ok(Some(cause)) ->
          Ok(apply_all(
            Occurrence(
              id:,
              point:,
              entries: list.append(prefix, [first]),
              attempts:,
              trigger:,
              parent:,
              subject:,
              requester:,
              context:,
              recommendation:,
              valid_until:,
              informed: [],
              policy_version: None,
              later: [],
              sampled: False,
              status: Expired(cause),
            ),
            later,
          ))
        Error(Nil) -> Error(NoRecommendation)
        Ok(None) ->
          Ok(apply_all(
            Occurrence(
              id:,
              point:,
              entries: list.append(prefix, [first]),
              attempts:,
              trigger:,
              parent:,
              subject:,
              requester:,
              context:,
              recommendation:,
              valid_until:,
              informed: [],
              policy_version: None,
              later: [],
              sampled: False,
              status: Recommended(consulting: None),
            ),
            later,
          ))
      }
    _, _ -> Error(NoRecommendation)
  }
}

/// How the expectation before a recommendation ended, when it did:
/// `Ok(None)` when it did not, `Ok(Some(cause))` when it lapsed, was
/// withdrawn or given up, after which a recommendation is still kept, and
/// `Error(Nil)` when nothing may follow: a supersession, a recall, two
/// endings, or a lapse by a deadline the record never had. The desk never
/// writes those.
fn late_start(prefix: List(Entry(o))) -> Result(Option(ExpiryCause), Nil) {
  case list.filter_map(prefix, expiry) {
    [] -> Ok(None)
    [cause] ->
      case cause, prefix_recommend_by(prefix) {
        ending.DeadlinePassed, Some(_) -> Ok(Some(cause))
        ending.DeadlinePassed, None -> Error(Nil)
        ending.Withdrawn(_), _ | ending.GaveUp(_), _ -> Ok(Some(cause))
        ending.Superseded(_), _ | ending.Recalled, _ -> Error(Nil)
      }
    [_, _, ..] -> Error(Nil)
  }
}

/// How the expectation ended before the occurrence's recommendation, when
/// it did: it lapsed, was withdrawn or given up, and the occurrence began
/// expired with this cause. `None` for an occurrence recommended while
/// its expectation was open, or never expected.
pub fn ended_before(occurrence: Occurrence(o)) -> Option(ExpiryCause) {
  list.take_while(occurrence.entries, fn(entry) {
    case entry.event {
      entry.Recommended(..) -> False
      _ -> True
    }
  })
  |> list.find_map(expiry)
  |> option.from_result
}

fn expiry(entry: Entry(o)) -> Result(ExpiryCause, Nil) {
  case entry.event {
    entry.Expired(cause:) -> Ok(cause)
    _ -> Error(Nil)
  }
}

fn pending(
  id: String,
  first: Entry(o),
  prefix: List(Entry(o)),
  attempts: List(FailedAttempt),
) -> Result(Pending, Nil) {
  let names = case first.event {
    entry.AttemptFailed(point:, subject:, trigger:, ..)
    | entry.Expected(point:, subject:, trigger:, ..) ->
      Ok(#(point, subject, trigger))
    _ -> Error(Nil)
  }
  use #(point, subject, trigger) <- result.try(names)
  let found =
    Pending(
      id:,
      point:,
      subject:,
      trigger:,
      since: first.at,
      expected: list.any(prefix, fn(entry) {
        case entry.event {
          entry.Expected(..) -> True
          _ -> False
        }
      }),
      attempts:,
      recommend_by: prefix_recommend_by(prefix),
      decide_by: prefix_decide_by(prefix),
      ended: list.find_map(prefix, expiry) |> option.from_result,
    )
  // A record ends by its deadline only when it has one; one that says
  // otherwise was not written by the desk.
  // A record not begun is never recalled: only an occurrence is.
  case found.ended, found.recommend_by {
    Some(ending.DeadlinePassed), None | Some(ending.Recalled), _ -> Error(Nil)
    Some(ending.DeadlinePassed), Some(_)
    | Some(ending.Superseded(_)), _
    | Some(ending.Withdrawn(_)), _
    | Some(ending.GaveUp(_)), _
    | None, _
    -> Ok(found)
  }
}

/// The record's own deadline: the earliest `recommend_by` its expectations
/// carry.
fn prefix_recommend_by(prefix: List(Entry(o))) -> Option(Timestamp) {
  earliest(
    list.filter_map(prefix, fn(entry) {
      case entry.event {
        entry.Expected(recommend_by: Some(at), ..) -> Ok(at)
        _ -> Error(Nil)
      }
    }),
  )
}

/// The decision deadline the record's expectations carry: the earliest
/// `decide_by`.
fn prefix_decide_by(prefix: List(Entry(o))) -> Option(Timestamp) {
  earliest(
    list.filter_map(prefix, fn(entry) {
      case entry.event {
        entry.Expected(decide_by: Some(at), ..) -> Ok(at)
        _ -> Error(Nil)
      }
    }),
  )
}

/// The earliest of some times, `None` when there are none.
pub fn earliest(times: List(Timestamp)) -> Option(Timestamp) {
  case list.sort(times, timestamp.compare) {
    [first, ..] -> Some(first)
    [] -> None
  }
}

/// Whether a record that has not begun reached its own deadline at or
/// before `now`, and has not ended yet. Nothing more is expected or
/// attempted under it, whether or not the wake-up that expires it was
/// delivered.
pub fn pending_has_lapsed(pending: Pending, now: Timestamp) -> Bool {
  case pending.recommend_by, pending.ended {
    Some(deadline), None -> timestamp.compare(now, deadline) != order.Lt
    _, _ -> False
  }
}

/// Every time at which a wake-up must be delivered for a record that has
/// not begun: its own deadline while it has not ended, none otherwise.
pub fn pending_wake_times(pending: Pending) -> List(Timestamp) {
  case pending.ended {
    None -> option.values([pending.recommend_by])
    Some(_) -> []
  }
}

/// The head a store keeps beside a record that has not begun: `Pending`
/// while it waits, due at its own deadline when it has one; `Expired` once
/// it ended, with the ending.
pub fn pending_head(pending: Pending) -> store.Head {
  store.Head(
    point: pending.point,
    subject: pending.subject,
    status: case pending.ended {
      Some(_) -> store.Expired
      None -> store.Pending
    },
    awaiting: [],
    due: case pending.ended {
      Some(_) -> None
      None -> pending.recommend_by
    },
    arrived: pending.since,
    approved: [],
    may_not_decide: [],
    review_pending: False,
    ended: option.map(pending.ended, ending.BeforeRecommendation),
    attempts: list.length(pending.attempts),
    last_failure: last_failure(pending.attempts),
  )
}

/// The cause of the last failed attempt.
fn last_failure(attempts: List(FailedAttempt)) -> Option(model.Cause) {
  list.last(attempts)
  |> result.map(fn(attempt) { attempt.failure.cause })
  |> option.from_result
}

/// How an expired occurrence ended, as its head keeps it: its expectation
/// ended before the recommendation, and it began expired with that cause;
/// or it expired itself after it began.
fn ended(occurrence: Occurrence(o)) -> Option(ending.Ending) {
  case occurrence.status, ended_before(occurrence) {
    Expired(cause:), Some(_) -> Some(ending.BeforeRecommendation(cause:))
    Expired(cause:), None -> Some(ending.AfterRecommendation(cause:))
    _, _ -> None
  }
}

/// Whether the recommendation was expected first (`decisions.expect`).
pub fn was_expected(occurrence: Occurrence(o)) -> Bool {
  list.any(occurrence.entries, fn(entry) {
    case entry.event {
      entry.Expected(..) -> True
      _ -> False
    }
  })
}

fn attempt(entry: Entry(o)) -> Result(FailedAttempt, Nil) {
  case entry.event {
    entry.AttemptFailed(trigger:, failure:, ..) ->
      Ok(FailedAttempt(at: entry.at, trigger:, failure:))
    _ -> Error(Nil)
  }
}

/// One more entry. An entry that is not legal from the current status
/// leaves the status as it is; the desk never writes one.
pub fn apply(occurrence: Occurrence(o), entry: Entry(o)) -> Occurrence(o) {
  Occurrence(..occurrence, entries: list.append(occurrence.entries, [entry]))
  |> transition(entry)
}

/// Fold `later` onto a begun occurrence in time linear in the record: the
/// entries are gathered newest first and put in order once at the end.
/// Only a policy answer and a verdict read the record so far (the standing
/// output and the approvals), so only they are handed it in order.
fn apply_all(begun: Occurrence(o), later: List(Entry(o))) -> Occurrence(o) {
  let #(folded, newest_first) =
    list.fold(later, #(begun, list.reverse(begun.entries)), fn(acc, entry) {
      let #(occurrence, seen) = acc
      let seen = [entry, ..seen]
      let occurrence = case entry.event {
        entry.PolicyApplied(..) | entry.Decided(..) | entry.Returned(..) ->
          transition(
            Occurrence(..occurrence, entries: list.reverse(seen)),
            entry,
          )
        _ -> transition(occurrence, entry)
      }
      #(occurrence, seen)
    })
  Occurrence(..folded, entries: list.reverse(newest_first))
}

/// The status and the facts an entry changes. A policy answer, a verdict
/// and a return read `occurrence.entries`, which already end with `entry`.
fn transition(occurrence: Occurrence(o), entry: Entry(o)) -> Occurrence(o) {
  case entry.event, occurrence.status {
    entry.Informed(facts:, ..), _ ->
      Occurrence(
        ..occurrence,
        informed: list.append(occurrence.informed, facts),
      )
    // The policy answers a fresh recommendation, and answers again when
    // waiting changes what it says.
    entry.PolicyApplied(version:, outcome:, sampled:, later:, deny_asks:, ..),
      Recommended(_)
    | entry.PolicyApplied(version:, outcome:, sampled:, later:, deny_asks:, ..),
      Awaiting(_)
    | entry.PolicyApplied(version:, outcome:, sampled:, later:, deny_asks:, ..),
      WaitingForReturns
    ->
      Occurrence(
        ..occurrence,
        policy_version: Some(version),
        later:,
        sampled: sampled || occurrence.sampled,
        status: case outcome {
          // While an item is out the bundle waits for its return.
          policy.Proceed(..) ->
            case outstanding(occurrence), has_unjudged(occurrence) {
              [], False -> Accepted(standing(occurrence).0, ByPolicy(version))
              [], True -> occurrence.status
              _, _ -> WaitingForReturns
            }
          // A later answer that asks may already be met by the approvals
          // given under the earlier one, unless an item still needs a
          // person. While an item is out even that accepts nothing: the
          // bundle waits for its return, as under an answer that proceeds.
          policy.Ask(eligible:) ->
            case
              is_met(occurrence, eligible) && !has_unjudged(occurrence),
              list.last(approvals(occurrence)),
              outstanding(occurrence)
            {
              True, Ok(#(last, _)), [] ->
                Accepted(standing(occurrence).0, ByValidator(last))
              True, Ok(_), [_, ..] -> WaitingForReturns
              _, _, _ -> Awaiting(eligible:)
            }
          policy.Consult(point:) -> Recommended(consulting: Some(point))
          // A deny that answered a delegate's return can refuse nobody's
          // act: the bundle waits for the eligibility it names instead.
          policy.Deny(reason:) ->
            case deny_asks {
              Some(eligible) -> Awaiting(eligible:)
              None -> Rejected(reason:, by: ByPolicy(version))
            }
        },
      )
    // The policy asked again on a bundle's corrected list
    // (`decisions.bundle_point`), in the verb whose correction met the
    // eligibility that stood before. Only that verb appends a policy
    // answer while the occurrence is accepted, before its hold or release.
    // The new answer decides: the acceptance stands, by the same decider,
    // when the new answer proceeds or its eligibility is met by the
    // approvals of the corrected list; otherwise the occurrence waits for
    // whoever the new eligibility admits.
    entry.PolicyApplied(version:, outcome:, sampled:, later:, ..),
      Accepted(by:, ..)
    ->
      Occurrence(
        ..occurrence,
        policy_version: Some(version),
        later:,
        sampled: sampled || occurrence.sampled,
        status: case outcome {
          policy.Proceed(..) -> Accepted(standing(occurrence).0, by)
          policy.Ask(eligible:) ->
            case
              is_met(occurrence, eligible) && !has_unjudged(occurrence),
              list.last(approvals(occurrence))
            {
              True, Ok(#(last, _)) ->
                Accepted(standing(occurrence).0, ByValidator(last))
              _, _ -> Awaiting(eligible:)
            }
          // The verb refuses a verdict a deny forbids before it appends
          // anything, so no deny is recorded on an acceptance.
          policy.Consult(..) | policy.Deny(..) -> occurrence.status
        },
      )
    entry.Decided(by:, verdict:, ..), Awaiting(eligible:) ->
      Occurrence(..occurrence, status: case verdict, outstanding(occurrence) {
        Reject(reason:), _ -> Rejected(reason:, by: ByValidator(by))
        // The operator judged the rest while an item is out: the bundle
        // waits for the returns (ADR 0078).
        Approve, [_, ..] | Correct(..), [_, ..] -> WaitingForReturns
        Approve, [] | Correct(..), [] ->
          case is_met(occurrence, eligible) && !has_unjudged(occurrence) {
            True -> Accepted(standing(occurrence).0, ByValidator(by))
            False -> Awaiting(eligible:)
          }
      })
    entry.HandedOver(..), Awaiting(_) ->
      Occurrence(..occurrence, status: WaitingForReturns)
    // The last item out returned before the operators acted: no approval
    // given before a return counts after it, so nobody is asked until the
    // policy answers again, at the bundle's next wake-up (ADR 0078). While
    // another item is still out the operators go on judging the rest.
    entry.Returned(..), Awaiting(_) ->
      case outstanding(occurrence) {
        [] -> Occurrence(..occurrence, status: WaitingForReturns)
        _ -> occurrence
      }
    entry.Held(until:), Accepted(final:, by:) ->
      Occurrence(..occurrence, status: Held(final:, until:, by:))
    entry.Withdrawn(by:), Held(..) ->
      Occurrence(..occurrence, status: Withdrawn(by:))
    entry.Released(key:, ..), Accepted(final:, by:)
    | entry.Released(key:, ..), Held(final:, by:, ..)
    -> Occurrence(..occurrence, status: Released(final:, key:, by:))
    entry.Refused(reason:), Accepted(..) | entry.Refused(reason:), Held(..) ->
      Occurrence(..occurrence, status: Refused(reason:))
    entry.Expired(cause:), Recommended(_)
    | entry.Expired(cause:), Awaiting(_)
    | entry.Expired(cause:), WaitingForReturns
    | entry.Expired(cause:), Held(..)
    -> Occurrence(..occurrence, status: Expired(cause:))
    _, _ -> occurrence
  }
}

/// The occurrence as it was known at `at`: only the entries appended at or
/// before it. `Error` when it had not been recommended yet.
pub fn as_of(
  occurrence: Occurrence(o),
  at: Timestamp,
) -> Result(Occurrence(o), NotBegun) {
  occurrence.entries
  |> list.filter(fn(entry) { timestamp.compare(entry.at, at) != order.Gt })
  |> fold(occurrence.id, _)
}

/// The stable name of a status, as a head keeps it.
pub fn status_name(status: Status(o)) -> String {
  store.status_name(head_status(status))
}

/// The head a store keeps beside this occurrence: what the desk writes
/// with every append, and what `decisions/testing` compares a store's head
/// with.
pub fn head(occurrence: Occurrence(o)) -> store.Head {
  let #(awaiting, approved) = case occurrence.status {
    Awaiting(eligible:) -> #(policy.sets(eligible), standing(occurrence).1)
    _ -> #([], [])
  }
  store.Head(
    point: occurrence.point,
    subject: occurrence.subject,
    status: head_status(occurrence.status),
    awaiting:,
    due: due(occurrence),
    arrived: recommended_at(occurrence),
    approved:,
    may_not_decide: case occurrence.status {
      Awaiting(eligible:) -> barred(occurrence, eligible)
      _ -> []
    },
    review_pending: case occurrence.sampled, occurrence.status {
      True, Released(..) -> reviews(occurrence) == []
      _, _ -> False
    },
    ended: ended(occurrence),
    attempts: list.length(occurrence.attempts),
    last_failure: last_failure(occurrence.attempts),
  )
}

/// Who may not decide whatever sets they hold: whoever already approved
/// the output that stands (nobody gives it a second verdict), and who
/// every alternative of `eligible` bars by identity (`SomeoneElseHolding`
/// bars the requester and a `Person` recommender; `Either` bars only who
/// all its alternatives bar). Someone barred under the one alternative
/// they qualify for is not listed: `admits`, which `open` and `decide`
/// apply, refuses them.
fn barred(occurrence: Occurrence(o), eligible: Eligible) -> List(String) {
  // Nobody gives a second verdict on the output that stands.
  list.append(by_identity(occurrence, eligible), standing(occurrence).1)
  |> list.unique
}

fn by_identity(occurrence: Occurrence(o), eligible: Eligible) -> List(String) {
  case eligible {
    policy.AnyoneHolding(_) -> []
    policy.SomeoneElseHolding(_) ->
      list.append(
        option.values([occurrence.requester]),
        case occurrence.recommendation.by {
          vocabulary.Person(subject:) -> [subject]
          _ -> []
        },
      )
      |> list.unique
    policy.Either(of) ->
      case list.map(of, by_identity(occurrence, _)) {
        [] -> []
        [first, ..rest] ->
          list.filter(first, fn(name) {
            list.all(rest, fn(other) { list.contains(other, name) })
          })
      }
    policy.Several(of:, ..) -> by_identity(occurrence, of)
  }
}

/// Whether one validator, holding `holds`, is admitted by `eligible`,
/// whatever approvals it still needs: `AnyoneHolding` admits a holder of
/// the set; `SomeoneElseHolding` a holder who neither asked nor recommended
/// it as their own act; `Either` whoever any alternative admits; `Several`
/// whoever its inner eligibility admits.
pub fn admits(
  occurrence: Occurrence(o),
  eligible: Eligible,
  subject: String,
  holds: List(String),
) -> Bool {
  case eligible {
    policy.AnyoneHolding(set:) -> list.contains(holds, set)
    policy.SomeoneElseHolding(set:) ->
      list.contains(holds, set)
      && Some(subject) != occurrence.requester
      && occurrence.recommendation.by != vocabulary.Person(subject)
    policy.Either(of) -> list.any(of, admits(occurrence, _, subject, holds))
    policy.Several(of:, ..) -> admits(occurrence, of, subject, holds)
  }
}

/// Whether the approvals of the output that stands satisfy `eligible`.
/// One approval admitted by it satisfies `AnyoneHolding` and
/// `SomeoneElseHolding`; `Several(count, of)` needs `count` different
/// approvers each admitted by `of`; `Either` is satisfied when any one of
/// its alternatives is, each judged on the same approvals. So
/// `Either([Several(2, AnyoneHolding("finance")), AnyoneHolding("head")])`
/// accepts on two finance approvals or on one by the head, never on one
/// finance approval.
pub fn is_met(occurrence: Occurrence(o), eligible: Eligible) -> Bool {
  let approvals = approvals(occurrence)
  met(occurrence, eligible, approvals)
}

fn met(
  occurrence: Occurrence(o),
  eligible: Eligible,
  approvals: List(#(String, List(String))),
) -> Bool {
  case eligible {
    policy.AnyoneHolding(_) | policy.SomeoneElseHolding(_) ->
      list.any(approvals, fn(given) {
        admits(occurrence, eligible, given.0, given.1)
      })
    policy.Either(of) -> list.any(of, met(occurrence, _, approvals))
    policy.Several(count:, of:) ->
      list.count(approvals, fn(given) {
        admits(occurrence, of, given.0, given.1)
      })
      >= count
  }
}

/// Who has approved the output that stands, with the decision sets each
/// held when they did, in order. A correction counts as its author's
/// approval of the corrected output.
pub fn approvals(occurrence: Occurrence(o)) -> List(#(String, List(String))) {
  list.fold(occurrence.entries, [], fn(given, entry) {
    case entry.event {
      entry.Decided(by:, verdict: Approve, holds:, ..) ->
        case
          list.any(given, fn(pair: #(String, List(String))) { pair.0 == by })
        {
          True -> given
          False -> list.append(given, [#(by, holds)])
        }
      entry.Decided(by:, verdict: Correct(..), holds:, ..) -> [#(by, holds)]
      // The list or its judgments changed: no earlier approval counts, as
      // `standing` says (ADR 0078).
      entry.HandedOver(..)
      | entry.Returned(..)
      | entry.PolicyApplied(standing: Some(_), ..) -> []
      _ -> given
    }
  })
}

/// The status as a head keeps it.
pub fn head_status(status: Status(o)) -> store.Status {
  case status {
    Recommended(_) -> store.Recommended
    // A head keeps no status of its own for it: like a recommended
    // occurrence it is undecided and nobody is asked, so every queue and
    // index that reads a head treats the two alike.
    WaitingForReturns -> store.Recommended
    Awaiting(_) -> store.Awaiting
    Accepted(..) -> store.Accepted
    Held(..) -> store.Held
    Released(..) -> store.Released
    Rejected(..) -> store.Rejected
    Expired(_) -> store.Expired
    Withdrawn(_) -> store.Withdrawn
    Refused(_) -> store.Refused
  }
}

/// Nothing further can happen to the outcome.
pub fn is_settled(status: Status(o)) -> Bool {
  case status {
    Recommended(_)
    | Awaiting(_)
    | WaitingForReturns
    | Accepted(..)
    | Held(..) -> False
    Released(..) | Rejected(..) | Expired(_) | Withdrawn(_) | Refused(_) -> True
  }
}

/// Still waiting for the policy, a consulted point, verdicts, or the
/// items a bundle handed over.
pub fn is_undecided(status: Status(o)) -> Bool {
  case status {
    Recommended(_) | Awaiting(_) | WaitingForReturns -> True
    Accepted(..)
    | Held(..)
    | Released(..)
    | Rejected(..)
    | Expired(_)
    | Withdrawn(_)
    | Refused(_) -> False
  }
}

/// Undecided, and its validity ended at or before `now`. No verdict, answer
/// or policy step is accepted for it any more, whether or not the wake-up
/// that expires it was delivered.
pub fn has_lapsed(occurrence: Occurrence(o), now: Timestamp) -> Bool {
  case occurrence.valid_until, is_undecided(occurrence.status) {
    Some(deadline), True -> timestamp.compare(now, deadline) != order.Lt
    _, _ -> False
  }
}

/// When the occurrence next needs attention: the end of its validity while
/// it waits, the end of its hold while it is held.
pub fn due(occurrence: Occurrence(o)) -> Option(Timestamp) {
  case occurrence.status {
    Recommended(_) | Awaiting(_) | WaitingForReturns -> occurrence.valid_until
    Held(until:, ..) -> Some(until)
    _ -> None
  }
}

/// The set a bundle waits for because the policy's latest answer was a
/// deny that could refuse nobody's act: it answered a delegate's return,
/// and sent the bundle to the policy's default set (`deny_asks`, ADR
/// 0078). The deny stands until an act changes the list or rejects it, so
/// every act on the bundle asks the policy again meanwhile. `None` once a
/// later answer replaced it.
pub fn sent_back_to(occurrence: Occurrence(o)) -> Option(Eligible) {
  list.fold(occurrence.entries, None, fn(sent, entry) {
    case entry.event {
      entry.PolicyApplied(deny_asks:, ..) -> deny_asks
      _ -> sent
    }
  })
}

/// When a bundle's last handed-over item returned, if the policy has not
/// answered since: the policy is asked again on the list as it stands at
/// the bundle's next wake-up, which is due from that time (ADR 0078).
/// `None` while an item is still out, while the bundle waits for a
/// consulted point (whose answer asks the policy again), and once the
/// policy answered or the bundle settled.
pub fn returned_at(occurrence: Occurrence(o)) -> Option(Timestamp) {
  let last =
    list.fold(occurrence.entries, None, fn(last, entry) {
      case entry.event {
        entry.Returned(..) -> Some(entry.at)
        entry.PolicyApplied(..) -> None
        _ -> last
      }
    })
  case occurrence.status, outstanding(occurrence) {
    WaitingForReturns, [] -> last
    _, _ -> None
  }
}

/// Every time at which a wake-up must be delivered for the occurrence as
/// it stands: the end of a hold, or the end of validity and each later
/// policy answer while it waits, and on a bundle the return that the
/// policy has yet to answer. Empty once it settles.
pub fn wake_times(occurrence: Occurrence(o)) -> List(Timestamp) {
  case occurrence.status {
    Held(until:, ..) -> [until]
    Recommended(_) | Awaiting(_) | WaitingForReturns -> {
      let started = recommended_at(occurrence)
      let steps =
        list.map(occurrence.later, fn(step: Step) {
          timestamp.add(started, duration.minutes(step.after))
        })
      option.values([occurrence.valid_until, returned_at(occurrence)])
      |> list.append(steps)
      |> list.filter(fn(at) {
        case occurrence.valid_until {
          // A step after the deadline never applies.
          Some(deadline) -> timestamp.compare(at, deadline) != order.Gt
          None -> True
        }
      })
      |> list.unique
      |> list.sort(timestamp.compare)
    }
    _ -> []
  }
}

fn events(occurrence: Occurrence(o)) -> List(Event(o)) {
  list.map(occurrence.entries, fn(entry) { entry.event })
}

/// When the recommendation was appended.
pub fn recommended_at(occurrence: Occurrence(o)) -> Timestamp {
  list.find_map(occurrence.entries, fn(entry) {
    case entry.event {
      entry.Recommended(..) -> Ok(entry.at)
      _ -> Error(Nil)
    }
  })
  |> result.lazy_unwrap(fn() { timestamp.unix_epoch })
}

/// The output that stands and who has approved exactly that output, in
/// order. A correction replaces the output and counts as its corrector's
/// approval; approvals of the earlier output no longer count.
pub fn standing(occurrence: Occurrence(o)) -> #(o, List(String)) {
  list.fold(
    events(occurrence),
    #(occurrence.recommendation.output, []),
    fn(standing, event) {
      case event {
        entry.Decided(by:, verdict: Approve, ..) ->
          case list.contains(standing.1, by) {
            True -> standing
            False -> #(standing.0, list.append(standing.1, [by]))
          }
        entry.Decided(by:, verdict: Correct(output:, ..), ..) -> #(output, [by])
        // The item policy left out the items it pre-denied.
        entry.PolicyApplied(standing: Some(output), ..) -> #(output, [])
        // A hand-over and a return change the list or its judgments: no
        // approval given before counts after (ADR 0078).
        entry.HandedOver(standing: output, ..)
        | entry.Returned(standing: output, ..) -> #(output, [])
        _ -> standing
      }
    },
  )
}

/// Where one item of a bundle stands, as the record says.
pub type ItemState {
  /// The item policy's pre-judgment stands: no person has judged the
  /// item.
  PreJudged(answer: item_policy.Answer)
  /// A person on the bundle judged it explicitly: `how` says whether they
  /// kept it, changed its command or removed it. An item one person changed
  /// and a later one kept stays changed: it stands with another command
  /// than was recommended.
  /// `pre` is the item policy's pre-judgment, `NeedsOperator` for an item
  /// a person added.
  JudgedByPerson(by: String, how: entry.Judged, pre: item_policy.Answer)
  /// With the delegate point named, not yet returned.
  Out(point: String)
  /// Returned from the delegate point named: judged there, by a person
  /// when `by` names one; `kept` unless it was rejected.
  ByDelegate(point: String, by: Option(String), kept: Bool)
  /// Returned from the delegate point named without a verdict, for
  /// `cause`: it needs a person on the bundle again.
  ReturnedUnjudged(point: String, cause: String)
}

/// Each item of a bundle with an item policy, by name, and where it
/// stands: its pre-judgment, or the latest explicit judgment of a person,
/// in the order the item policy pre-judged them and then the items people
/// added. Empty when no item policy pre-judged the bundle.
pub fn item_states(occurrence: Occurrence(o)) -> List(#(String, ItemState)) {
  let pre =
    list.find_map(events(occurrence), fn(event) {
      case event {
        entry.PolicyApplied(items:, item_version: Some(_), ..) -> Ok(items)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap([])
  let initial =
    list.map(pre, fn(pair) {
      case pair.1 {
        item_policy.HandTo(point:) -> #(pair.0, Out(point))
        answer -> #(pair.0, PreJudged(answer))
      }
    })
  list.fold(events(occurrence), initial, fn(states, event) {
    case event {
      entry.Decided(by:, judged:, ..) ->
        list.fold(judged, states, fn(states, one) {
          upsert(states, one.item, judged_by(states, by, one))
        })
      entry.HandedOver(by:, judged:, to:, ..) -> {
        let states =
          list.fold(judged, states, fn(states, one) {
            upsert(states, one.item, judged_by(states, by, one))
          })
        list.fold(to, states, fn(states, pair) {
          upsert(states, pair.0, Out(pair.1))
        })
      }
      entry.Returned(from:, item:, by:, result:, ..) ->
        upsert(states, vocabulary.item_name(item), case result {
          entry.DelegateApproved | entry.DelegateCorrected(_) ->
            ByDelegate(point: from, by:, kept: True)
          entry.DelegateRejected(_) -> ByDelegate(point: from, by:, kept: False)
          entry.DelegateUnjudged(cause:) ->
            ReturnedUnjudged(point: from, cause:)
        })
      _ -> states
    }
  })
}

/// The state a person's explicit judgment leaves an item in. Keeping an
/// item an earlier person changed leaves it changed.
fn judged_by(
  states: List(#(String, ItemState)),
  by: String,
  one: entry.JudgedItem,
) -> ItemState {
  let how = case list.key_find(states, one.item), one.how {
    Ok(JudgedByPerson(how: entry.Changed, ..)), entry.Kept -> entry.Changed
    _, how -> how
  }
  JudgedByPerson(by:, how:, pre: pre_of(states, one.item))
}

/// The pre-judgment an item had, `NeedsOperator` for one a person added or
/// one handed over.
fn pre_of(
  states: List(#(String, ItemState)),
  item: String,
) -> item_policy.Answer {
  case list.key_find(states, item) {
    Ok(PreJudged(answer)) -> answer
    Ok(JudgedByPerson(pre:, ..)) -> pre
    _ -> item_policy.NeedsOperator
  }
}

/// How many times the item named was handed to a delegate point, this
/// time included: the hand-overs of one item get keys of their own.
pub fn hand_overs(occurrence: Occurrence(o), item: String) -> Int {
  list.fold(events(occurrence), 0, fn(count, event) {
    case event {
      entry.PolicyApplied(items:, item_version: Some(_), ..) ->
        case list.key_find(items, item) {
          Ok(item_policy.HandTo(_)) -> count + 1
          _ -> count
        }
      entry.HandedOver(to:, ..) ->
        case list.key_find(to, item) {
          Ok(_) -> count + 1
          Error(Nil) -> count
        }
      _ -> count
    }
  })
}

/// The items of a bundle that are out with a delegate point, each with
/// its point, in item order.
pub fn outstanding(occurrence: Occurrence(o)) -> List(#(String, String)) {
  list.filter_map(item_states(occurrence), fn(pair) {
    case pair.1 {
      Out(point:) -> Ok(#(pair.0, point))
      _ -> Error(Nil)
    }
  })
}

fn upsert(
  pairs: List(#(String, ItemState)),
  name: String,
  state: ItemState,
) -> List(#(String, ItemState)) {
  case list.key_find(pairs, name) {
    Ok(_) ->
      list.map(pairs, fn(pair) {
        case pair.0 == name {
          True -> #(name, state)
          False -> pair
        }
      })
    Error(Nil) -> list.append(pairs, [#(name, state)])
  }
}

/// Whether an item policy pre-judged this bundle: its first answer kept
/// the pre-judgments (ADR 0078). A bundle without them is judged whole by
/// any person's verdict, hand-overs or not.
pub fn is_prejudged(occurrence: Occurrence(o)) -> Bool {
  list.any(events(occurrence), fn(event) {
    case event {
      entry.PolicyApplied(item_version: Some(_), ..) -> True
      _ -> False
    }
  })
}

/// Whether an item of a pre-judged bundle still needs a person: the fold
/// never accepts such a bundle, whatever approved it (ADR 0078).
pub fn has_unjudged(occurrence: Occurrence(o)) -> Bool {
  judgment_counts(occurrence).pending > 0
}

/// The judgment counts a bundle policy reads (ADR 0078), from the item
/// states: items still needing a person, pre-approved, approved by a
/// person, pre-denied, denied by a person, handed over, and the person
/// judgments that differ from the pre-judgment (a pre-approved item
/// changed or removed, a pre-denied one kept). All zero without an item
/// policy.
///
/// `handed_over` is read from the record and not from the states: it
/// counts the items ever handed to a delegate point, and an item that came
/// back unjudged and that an operator then judged no longer shows it in
/// its state.
pub fn judgment_counts(occurrence: Occurrence(o)) -> JudgmentCounts {
  JudgmentCounts(
    ..counts_of(item_states(occurrence)),
    handed_over: list.length(ever_handed_over(occurrence)),
  )
}

/// The names of the items ever handed to a delegate point, by the item
/// policy at admission or by an operator's act, each once however often it
/// was handed over.
fn ever_handed_over(occurrence: Occurrence(o)) -> List(String) {
  list.flat_map(events(occurrence), fn(event) {
    case event {
      entry.PolicyApplied(items:, item_version: Some(_), ..) ->
        list.filter_map(items, fn(pair) {
          case pair.1 {
            item_policy.HandTo(_) -> Ok(pair.0)
            _ -> Error(Nil)
          }
        })
      entry.HandedOver(to:, ..) -> list.map(to, fn(pair) { pair.0 })
      _ -> []
    }
  })
  |> list.unique
}

/// The judgment counts of these item states. Its `handed_over` counts the
/// items whose state shows a hand-over, which is every such item until a
/// person judges one that returned unjudged; `judgment_counts` takes that
/// count from the record instead.
pub fn counts_of(states: List(#(String, ItemState))) -> JudgmentCounts {
  list.fold(states, no_counts, fn(counts, pair) {
    case pair.1 {
      PreJudged(item_policy.NeedsOperator) ->
        JudgmentCounts(..counts, pending: counts.pending + 1)
      PreJudged(item_policy.PreApprove) ->
        JudgmentCounts(..counts, pre_approved: counts.pre_approved + 1)
      PreJudged(item_policy.PreDeny(_)) ->
        JudgmentCounts(..counts, pre_denied: counts.pre_denied + 1)
      // An item is out only through `Out`; a `HandTo` pre-judgment never
      // stands.
      PreJudged(item_policy.HandTo(_)) | Out(_) ->
        JudgmentCounts(..counts, handed_over: counts.handed_over + 1)
      // A delegate point's own policy judged it when no person did: that
      // is automation, not a person's judgment.
      ByDelegate(kept: True, by: Some(_), ..) ->
        JudgmentCounts(
          ..counts,
          handed_over: counts.handed_over + 1,
          approved_by_person: counts.approved_by_person + 1,
        )
      ByDelegate(kept: False, by: Some(_), ..) ->
        JudgmentCounts(
          ..counts,
          handed_over: counts.handed_over + 1,
          denied_by_person: counts.denied_by_person + 1,
        )
      ByDelegate(kept: True, by: None, ..) ->
        JudgmentCounts(
          ..counts,
          handed_over: counts.handed_over + 1,
          pre_approved: counts.pre_approved + 1,
        )
      ByDelegate(kept: False, by: None, ..) ->
        JudgmentCounts(
          ..counts,
          handed_over: counts.handed_over + 1,
          pre_denied: counts.pre_denied + 1,
        )
      ReturnedUnjudged(..) ->
        JudgmentCounts(
          ..counts,
          handed_over: counts.handed_over + 1,
          pending: counts.pending + 1,
        )
      JudgedByPerson(how:, pre:, ..) -> {
        let counts = case entry.is_kept(how) {
          True ->
            JudgmentCounts(
              ..counts,
              approved_by_person: counts.approved_by_person + 1,
            )
          False ->
            JudgmentCounts(
              ..counts,
              denied_by_person: counts.denied_by_person + 1,
            )
        }
        // Judged against the pre-judgment: a pre-approved item changed or
        // removed (the item policy was too permissive), or a pre-denied
        // one kept (too strict). `learning.policy_tally` counts the same.
        let overrides = case pre, how {
          item_policy.PreApprove, entry.Changed
          | item_policy.PreApprove, entry.Removed
          | item_policy.PreDeny(_), entry.Kept
          | item_policy.PreDeny(_), entry.Changed
          -> True
          _, _ -> False
        }
        case overrides {
          True -> JudgmentCounts(..counts, overridden: counts.overridden + 1)
          False -> counts
        }
      }
    }
  })
}

/// See `judgment_counts`.
pub type JudgmentCounts {
  JudgmentCounts(
    pending: Int,
    pre_approved: Int,
    approved_by_person: Int,
    pre_denied: Int,
    denied_by_person: Int,
    handed_over: Int,
    overridden: Int,
  )
}

const no_counts = JudgmentCounts(0, 0, 0, 0, 0, 0, 0)

/// A reason one validator gave for one item of a bundle.
pub type ItemReason {
  ItemReason(by: String, item: Item, reason: Reason)
}

/// Every reason given per item of a bundle, with who gave it, in the order
/// of the record: from each `decided` entry (`decisions.decide_bundle`,
/// `decisions.reject_bundle`) and then each `reviewed` entry
/// (`decisions.review_bundle`, `decisions.reject_reviewed_bundle`) as they were appended. So the reasons of a
/// correction that a later verdict corrected again stay visible beside the
/// later ones. Empty for an occurrence whose verdicts carried none, as for
/// every occurrence that is not a bundle's.
pub fn item_reasons(occurrence: Occurrence(o)) -> List(ItemReason) {
  list.flat_map(events(occurrence), fn(event) {
    case event {
      entry.Decided(by:, reasons:, ..)
      | entry.Reviewed(by:, reasons:, ..)
      | entry.HandedOver(by:, reasons:, ..) ->
        list.map(reasons, fn(pair) {
          ItemReason(by:, item: pair.0, reason: pair.1)
        })
      // A delegate's reason, by the person who gave it, or by the delegate
      // point when its policy did.
      entry.Returned(from:, item:, by:, result:, ..) ->
        case result {
          entry.DelegateCorrected(reason:) | entry.DelegateRejected(reason:) -> [
            ItemReason(by: option.unwrap(by, from), item:, reason:),
          ]
          entry.DelegateApproved | entry.DelegateUnjudged(_) -> []
        }
      _ -> []
    }
  })
}

/// A verdict as a person gave it, read from its `decided` or `reviewed`
/// entry: who gave it, the verdict, and what the application said it came
/// through (`decisions.through`), `None` when it said nothing.
pub type Given(output) {
  Given(by: String, verdict: Verdict(output), surface: Option(Surface))
}

/// The first verdict the occurrence waited for, when a validator gave one.
pub fn verdict(occurrence: Occurrence(o)) -> Option(Given(o)) {
  list.first(verdicts(occurrence)) |> option.from_result
}

/// Every verdict the occurrence waited for, in order. More than one when
/// the policy asked for several approvals.
pub fn verdicts(occurrence: Occurrence(o)) -> List(Given(o)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.Decided(by:, verdict:, surface:, ..) ->
        Ok(Given(by:, verdict:, surface:))
      _ -> Error(Nil)
    }
  })
}

/// For each verdict, who gave it and the entry that showed the card it was
/// given on.
pub fn seen(occurrence: Occurrence(o)) -> List(#(String, Int)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.Decided(by:, seen:, ..) -> Ok(#(by, seen))
      _ -> Error(Nil)
    }
  })
}

/// The output as it stands for a verdict given now: the standing output
/// (`standing`), replaced by each review's correction in order. Before a
/// release there are no reviews, so it is the standing output; after it, a
/// review changes no outcome, but the next reviewer judges what the last
/// correction left, and `learning` counts that output as the final one. A
/// review's approval or rejection leaves it as it is.
///
/// It is the one definition of "the output a verdict would be about": a
/// card shows it (`view.of`), the bundle verbs compare the final list with
/// it, and the tallies read it.
pub fn reviewed(occurrence: Occurrence(o)) -> o {
  list.fold(reviews(occurrence), standing(occurrence).0, fn(output, review) {
    case review.verdict {
      Correct(output: corrected, ..) -> corrected
      Approve | Reject(_) -> output
    }
  })
}

/// Verdicts given after the fact, on a sampled occurrence.
pub fn reviews(occurrence: Occurrence(o)) -> List(Given(o)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.Reviewed(by:, verdict:, surface:, ..) ->
        Ok(Given(by:, verdict:, surface:))
      _ -> Error(Nil)
    }
  })
}

/// Verdicts whose release was refused and rolled back, as
/// `#(by, verdict, reason)`.
pub fn refusals(
  occurrence: Occurrence(o),
) -> List(#(String, Verdict(o), String)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.VerdictRefused(by:, verdict:, reason:, ..) ->
        Ok(#(by, verdict, reason))
      _ -> Error(Nil)
    }
  })
}

/// The latest report of what the release did outside the database.
pub fn effect(occurrence: Occurrence(o)) -> Option(Effect) {
  list.fold(events(occurrence), None, fn(latest, event) {
    case event {
      entry.Effected(effect:) -> Some(effect)
      _ -> latest
    }
  })
}

/// The evidence the tool's guard read to allow the release.
pub fn relied(occurrence: Occurrence(o)) -> List(Ref) {
  list.flat_map(events(occurrence), fn(event) {
    case event {
      entry.Released(relied:, ..) -> relied
      _ -> []
    }
  })
}

/// Every answer the policy gave, with the time it gave it.
pub fn policy_answers(
  occurrence: Occurrence(o),
) -> List(#(Timestamp, Outcome)) {
  list.filter_map(occurrence.entries, fn(entry) {
    case entry.event {
      entry.PolicyApplied(outcome:, ..) -> Ok(#(entry.at, outcome))
      _ -> Error(Nil)
    }
  })
}

/// What proved true later, in order.
pub fn assessments(occurrence: Occurrence(o)) -> List(Assessment(o)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.Assessed(assessment:) -> Ok(assessment)
      _ -> Error(Nil)
    }
  })
}

/// What validators entered from outside the card, as `#(by, note)`.
pub fn notes(occurrence: Occurrence(o)) -> List(#(String, String)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.Noted(by:, note:) -> Ok(#(by, note))
      _ -> Error(Nil)
    }
  })
}

/// What validators opened beyond the card, as `#(read, evidence)`.
pub fn expansions(occurrence: Occurrence(o)) -> List(#(String, Ref)) {
  list.filter_map(events(occurrence), fn(event) {
    case event {
      entry.Expanded(read:, result:, ..) -> Ok(#(read, result))
      _ -> Error(Nil)
    }
  })
}

/// The inputs marked as changed the last time the card was shown: newer
/// revisions of context references and of the model's reads.
pub fn drift(occurrence: Occurrence(o)) -> List(Ref) {
  list.fold(events(occurrence), [], fn(latest, event) {
    case event {
      entry.Opened(drifted:, ..) -> drifted
      _ -> latest
    }
  })
}

/// The final output, once one is accepted.
pub fn final(occurrence: Occurrence(o)) -> Option(o) {
  case occurrence.status {
    Accepted(final:, ..) | Held(final:, ..) | Released(final:, ..) ->
      Some(final)
    _ -> None
  }
}

// -- What really happened --------------------------------------------------------

/// What really happened to an occurrence, as a follower or an agent tells
/// someone: the settled truth, never a status in between.
///
/// It may gain variants in a minor release; keep a `_` branch where a new
/// one needs no decision of yours.
pub type Account(output) {
  /// Nothing final yet: it waits for the policy, a consulted point or
  /// verdicts, or it is accepted and held, and can still be withdrawn.
  Undecided
  /// Released with this final output under the release `key` (the key an
  /// outside effect is sent under). `effect` is the latest report of what
  /// happened outside the database, `None` while nothing is known: no
  /// report yet, or the latest one is `Uncertain`.
  Done(final: output, key: String, effect: Option(Effect))
  /// A validator rejected it.
  TurnedDown(by: String, reason: Reason)
  /// The policy denied it, under the version named (`policy.Deny`).
  Denied(version: Int, reason: Reason)
  /// It can no longer be decided: the validity passed or an event
  /// superseded it.
  Lapsed(cause: ExpiryCause)
  /// The decider, or someone entitled to, withdrew it during its hold.
  TakenBack(by: String)
  /// The guard or the gated tool refused to release it.
  Blocked(reason: String)
}

/// What really happened, by status: see `Account`.
pub fn account(occurrence: Occurrence(o)) -> Account(o) {
  case occurrence.status {
    Recommended(_)
    | Awaiting(_)
    | WaitingForReturns
    | Accepted(..)
    | Held(..) -> Undecided
    Released(final:, key:, ..) ->
      Done(final:, key:, effect: case effect(occurrence) {
        Some(vocabulary.Uncertain(_)) | None -> None
        Some(known) -> Some(known)
      })
    Rejected(reason:, by: ByValidator(subject:)) ->
      TurnedDown(by: subject, reason:)
    Rejected(reason:, by: ByPolicy(version:)) -> Denied(version:, reason:)
    Expired(cause:) -> Lapsed(cause:)
    Withdrawn(by:) -> TakenBack(by:)
    Refused(reason:) -> Blocked(reason:)
  }
}

/// Who answers for an occurrence's outcome.
///
/// It may gain variants in a minor release; keep a `_` branch where a new
/// one needs no decision of yours.
pub type Responsible {
  /// The policy, at this version, let it proceed.
  ThePolicy(version: Int)
  /// A person: the validator whose verdict settled it, or who withdrew it.
  APerson(subject: String)
}

/// Who decided: the policy version or the validator that accepted it
/// (also for an output later held, released or refused by the tool), the
/// validator who rejected it, or who withdrew it. `None` while it waits and
/// when it expired, since nobody decided.
pub fn decided_by(occurrence: Occurrence(o)) -> Option(Responsible) {
  let from_decider = fn(decider) {
    case decider {
      ByPolicy(version:) -> Some(ThePolicy(version:))
      ByValidator(subject:) -> Some(APerson(subject:))
    }
  }
  case occurrence.status {
    Accepted(by:, ..) | Held(by:, ..) | Released(by:, ..) -> from_decider(by)
    Rejected(by:, ..) -> from_decider(by)
    Withdrawn(by:) -> Some(APerson(by))
    Refused(_) ->
      // Who accepted the output the tool then refused.
      case
        fold(
          occurrence.id,
          list.filter(occurrence.entries, fn(e) {
            case e.event {
              entry.Refused(..) -> False
              _ -> True
            }
          }),
        )
      {
        Ok(Occurrence(status: Accepted(by:, ..), ..))
        | Ok(Occurrence(status: Held(by:, ..), ..)) -> from_decider(by)
        _ -> None
      }
    Recommended(_) | Awaiting(_) | WaitingForReturns | Expired(_) -> None
  }
}
