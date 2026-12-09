//// What the record is read for besides queues: agreement and accuracy per
//// recommender version, the export of training examples, and the replay
//// of a candidate model against recorded decisions. Each is a fold over
//// occurrences; none writes, and none needs a store.
////
//// - **Agreement** is how often validators let the recommendation through:
////   an approval agrees; a correction or a rejection does not. An output
////   the policy accepted has no verdict and counts toward no agreement.
//// - **Accuracy** is how often the final output proved right, from
////   assessments.
//// - **Replay** runs a candidate model on self-contained examples. Its
////   whole world is the example: the recorded context and the recorded
////   reads, so it needs no network and calls no gated tool. On a bundle
////   point, `bundle_replay` scores the candidate's lists item by item by
////   the rules of `bundle_tally`, and `answer` returns the candidate's
////   answer on one example for a metric of the application's own.
////
//// ```gleam
//// import decisions/learning
////
//// let assert Ok(examples) =
////   list.try_map(recorded, learning.example(_, as_of: now, from: archive))
//// let scored = learning.replay(examples, candidate, same: fn(a, b) { a == b })
//// // scored.tally.agreed of scored.tally.judged
//// ```
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions.{type Point}
import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/entry
import decisions/internal/exact
import decisions/item_policy
import decisions/key.{type Key}
import decisions/model.{type Failure, type Model, type Resolver}
import decisions/occurrence.{type Occurrence}
import decisions/policy.{type Outcome, type Policy}
import decisions/vocabulary.{
  type Explanation, type Manifest, type Recommendation, type Recommender,
  type Ref, Approve, Correct, ParentBundle, Person, Reject, Right, Wrong,
}
import decisions/wire.{type Codec}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import json/blueprint/value.{type Value}

/// Agreement is `agreed` of `judged`, from verdicts and reviews. Accuracy
/// is `right` of `assessed`, from assessments.
pub type Tally {
  Tally(
    agreed: Int,
    judged: Int,
    /// Occurrences people rejected outright: nothing was let through, so
    /// they are not judged, and counted here instead.
    rejected: Int,
    right: Int,
    assessed: Int,
  )
}

/// A tally of nothing.
pub const nothing =
  Tally(agreed: 0, judged: 0, rejected: 0, right: 0, assessed: 0)

/// Agreement and accuracy per recommender version.
///
/// Agreement follows one rule, shared with `replay` so the two figures
/// have the same denominator: an occurrence is **judged** when people let
/// an output through to acceptance (it was accepted, held, released, or
/// accepted and then refused by the tool), and that output is what
/// agreement compares with. Walking its verdicts and then its reviews in
/// order, an approval lets
/// through the output that stands, a correction lets through its own
/// output, and a rejection lets nothing through. A person's own act counts
/// as their judgment of the output they proposed. Each judged occurrence
/// counts once, however many verdicts it has. Here it **agrees** when the
/// output let through is the one recommended; in `replay`, when it is the
/// candidate's output.
///
/// So an occurrence that was rejected, or whose review rejected it, is not
/// judged by either: nothing was let through to compare with. Both count
/// it in `rejected` instead, so neither figure hides it. Not judged and
/// not counted at all: an output the policy accepted with no verdict and
/// no review; a partial quorum that expired (approvals that never reached
/// acceptance are not a judgment); a withdrawn occurrence (the decider
/// took it back during its hold, which says they changed their mind, not
/// what the right output was); and an acceptance a newer event superseded
/// before its release, for the same reason as a withdrawal: the world
/// moved on, which says nothing about whether the output was right. Each assessment counts toward accuracy.
pub fn tally(occurrences: List(Occurrence(o))) -> List(#(Recommender, Tally)) {
  list.fold(occurrences, [], fn(tallies, known) {
    let by = known.recommendation.by
    let so_far = list.key_find(tallies, by) |> result.unwrap(nothing)
    let after_verdicts = case passed(known) {
      None ->
        Tally(..so_far, rejected: so_far.rejected + count(is_rejected(known)))
      Some(output) ->
        Tally(
          ..so_far,
          judged: so_far.judged + 1,
          agreed: so_far.agreed + count(output == known.recommendation.output),
        )
    }
    let after_assessments =
      list.fold(occurrence.assessments(known), after_verdicts, fn(tally, a) {
        case a.finding {
          Right ->
            Tally(..tally, right: tally.right + 1, assessed: tally.assessed + 1)
          Wrong(_) -> Tally(..tally, assessed: tally.assessed + 1)
        }
      })
    list.key_set(tallies, by, after_assessments)
  })
}

/// The tallies of several recommenders added together.
pub fn total(tallies: List(#(a, Tally))) -> Tally {
  list.fold(tallies, nothing, fn(sum, pair) { add(sum, pair.1) })
}

fn add(a: Tally, b: Tally) -> Tally {
  Tally(
    agreed: a.agreed + b.agreed,
    judged: a.judged + b.judged,
    rejected: a.rejected + b.rejected,
    right: a.right + b.right,
    assessed: a.assessed + b.assessed,
  )
}

/// What a recommender's bundles (`decisions/bundle`) came to. Proposals
/// are counted per recommendation: `rejected` when a verdict, or a later
/// review, rejected the list outright; `as_proposed` or `modified` when the
/// list was accepted and a person judged it, and its final list equals or
/// differs from the recommended one; `unchecked` when the list was
/// accepted and no person judged any of it. A proposal still waiting, or
/// one that expired or was withdrawn, counts only in `proposed`.
///
/// A person judged a list when one gave a verdict on it or reviewed it, or
/// judged one of its items, on the bundle or at a delegate point. A list
/// only policies let through (the bundle policy, the item policy, a
/// delegate point's own policy) says nothing about whether it was right
/// as proposed, so it counts in neither `as_proposed` nor `modified`
/// (ADR 0080).
///
/// The final list is the output that stands after the verdicts, then
/// changed by each review in order: a review's correction replaces it, an
/// approval keeps it, and a rejection makes the proposal `rejected`. So a
/// bundle the policy released on its own and a reviewer later corrected is
/// counted as modified, from the reviewed list. `as_proposed` and
/// `modified` compare whole lists: on a list a person judged in part, a
/// difference in an item nobody judged still makes it `modified`, and the
/// item counts below are the figures that leave such items out.
///
/// The item counts come only from accepted proposals, from
/// `bundle.diff(recommended, final)`, and only for items a person judged:
/// on the bundle, at a delegate point, or in a review. `items_proposed`
/// such items were recommended, of which `kept` stayed as they were,
/// `corrected` were changed and `removed` were taken out; `added` were
/// missing; `moved` kept or corrected items changed place. An item no
/// person judged counts in `unverified` instead, so a policy that agrees
/// with the recommender never raises its score (ADR 0078). Without an item
/// policy, a person's verdict judges every item, and a list the policy
/// released with nobody's verdict or review is unverified whole. Items are
/// matched by name, so a renamed item is one removed and one added. A
/// proposal the policy denied counts in `denied`.
///
/// A verdict on a list with no item policy, and a review, judge the list
/// whole: the person saw every item and could add one, so the list they
/// left is also complete, and an item proposed that it lacks counts as
/// `removed` even when nobody ever saw that item. On a list an item policy
/// pre-judged, a person's act names items and the others stand as
/// pre-judged, so nobody judged the list whole, and an item nobody saw is
/// `unverified` (ADR 0080).
pub type BundleTally {
  BundleTally(
    proposed: Int,
    as_proposed: Int,
    modified: Int,
    rejected: Int,
    /// Accepted proposals no person judged: no verdict, no review and no
    /// item a person judged. Every item of such a list is `unverified`.
    unchecked: Int,
    items_proposed: Int,
    kept: Int,
    corrected: Int,
    removed: Int,
    added: Int,
    moved: Int,
    /// Recommended items of accepted proposals that no person judged: the
    /// item policy pre-approved or pre-denied them, or the policy released
    /// the list, and no review looked at them since (ADR 0078). They count
    /// in none of `items_proposed`, `kept`, `corrected` or `removed`.
    unverified: Int,
    /// Proposals the policy denied (`policy.Deny`); not counted `rejected`.
    denied: Int,
  )
}

const no_bundles =
  BundleTally(
    proposed: 0,
    as_proposed: 0,
    modified: 0,
    rejected: 0,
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

/// The bundle tally per recommender of the recommendation, by the rules of
/// `BundleTally`. A proposal is accepted when its status is accepted, held,
/// released, or refused by the tool after its acceptance. `tally` counts
/// the same occurrences by its own rule, where a modified list is a
/// correction, so a disagreement.
pub fn bundle_tally(
  occurrences: List(Occurrence(Bundle(o))),
) -> List(#(Recommender, BundleTally)) {
  list.fold(occurrences, [], fn(tallies, known) {
    let by = known.recommendation.by
    let so_far = list.key_find(tallies, by) |> result.unwrap(no_bundles)
    let scored = bundle_score(known, known.recommendation.output)
    list.key_set(tallies, by, add_bundles(so_far, scored))
  })
}

/// One proposal's bundle tally: `proposed` scored against what the record
/// says people let through, by the rules of `BundleTally`. The recorded
/// tally scores the recommendation; `bundle_replay` scores a candidate's
/// list against the same occurrence, so the judged items, the diff and the
/// unverified items are found the same way for both.
fn bundle_score(
  known: Occurrence(Bundle(o)),
  proposed: Bundle(o),
) -> BundleTally {
  let one = BundleTally(..no_bundles, proposed: 1)
  case known.status, reviewed_final(known) {
    occurrence.Rejected(by: occurrence.ByPolicy(_), ..), _ ->
      BundleTally(..one, denied: 1)
    occurrence.Rejected(..), _ -> BundleTally(..one, rejected: 1)
    occurrence.Accepted(..), None
    | occurrence.Held(..), None
    | occurrence.Released(..), None
    | occurrence.Refused(_), None
    -> BundleTally(..one, rejected: 1)
    occurrence.Accepted(..), Some(final)
    | occurrence.Held(..), Some(final)
    | occurrence.Released(..), Some(final)
    | occurrence.Refused(_), Some(final)
    -> {
      let verified = verified_items(known)
      let recommended =
        list.map(bundle.items(known.recommendation.output), fn(item) {
          vocabulary.item_name(item.0)
        })
      let #(changes, unchecked) =
        bundle.diff(proposed, final)
        |> list.partition(fn(one) {
          let name = vocabulary.item_name(one.item)
          case one.change {
            // A person added an item the recommendation lacked. An item the
            // recommendation held, missing from `proposed`, was judged only
            // when a person judged it: a candidate that leaves out an item
            // nobody judged is not marked down for it. The test by name
            // stays beside `verified`: an item a person added and a later
            // act handed to a delegate point whose own policy judged it
            // stands as that policy's, and only its absence from the
            // recommendation still says a person put it there.
            bundle.Added(_) ->
              !list.contains(recommended, name) || verified(name)
            _ -> verified(name)
          }
        })
      let changed = fn(holds: fn(bundle.Change(o)) -> Bool) {
        list.count(changes, fn(one) { holds(one.change) })
      }
      let checked = is_checked(known)
      let same = final == proposed
      BundleTally(
        ..one,
        as_proposed: count(checked && same),
        modified: count(checked && !same),
        unchecked: count(!checked),
        unverified: list.length(unchecked),
        items_proposed: changed(fn(change) {
          case change {
            bundle.Added(_) -> False
            _ -> True
          }
        }),
        kept: changed(fn(change) {
          case change {
            bundle.Kept(..) -> True
            _ -> False
          }
        }),
        corrected: changed(fn(change) {
          case change {
            bundle.Corrected(..) -> True
            _ -> False
          }
        }),
        removed: changed(fn(change) {
          case change {
            bundle.Removed(_) -> True
            _ -> False
          }
        }),
        added: changed(fn(change) {
          case change {
            bundle.Added(_) -> True
            _ -> False
          }
        }),
        moved: changed(bundle.is_moved),
      )
    }
    occurrence.Recommended(_), _
    | occurrence.Awaiting(_), _
    | occurrence.WaitingForReturns, _
    | occurrence.Expired(_), _
    | occurrence.Withdrawn(_), _
    -> one
  }
}

fn add_bundles(a: BundleTally, b: BundleTally) -> BundleTally {
  BundleTally(
    proposed: a.proposed + b.proposed,
    as_proposed: a.as_proposed + b.as_proposed,
    modified: a.modified + b.modified,
    rejected: a.rejected + b.rejected,
    unchecked: a.unchecked + b.unchecked,
    items_proposed: a.items_proposed + b.items_proposed,
    kept: a.kept + b.kept,
    corrected: a.corrected + b.corrected,
    removed: a.removed + b.removed,
    added: a.added + b.added,
    moved: a.moved + b.moved,
    unverified: a.unverified + b.unverified,
    denied: a.denied + b.denied,
  )
}

/// Whether a person judged the list or any item of it: a verdict, a
/// review, an act that handed items over and judged others, or a person's
/// judgment at a delegate point. It reads the acts and not where each item
/// stands, so an item a person added and a delegate point's own policy
/// judged since still makes its list checked.
fn is_checked(known: Occurrence(o)) -> Bool {
  list.any(known.entries, fn(e) {
    case e.event {
      entry.Decided(..) | entry.Reviewed(..) -> True
      entry.HandedOver(judged:, ..) -> judged != []
      entry.Returned(by: Some(_), ..) -> True
      _ -> False
    }
  })
}

/// Whether a person judged the item named: on the bundle or at its
/// delegate point, or in a review of the whole list. Without an item
/// policy, any person's verdict judged every item, and an act that only
/// handed items over judged the items it named.
fn verified_items(known: Occurrence(o)) -> fn(String) -> Bool {
  let reviewed = occurrence.reviews(known) != []
  let states = occurrence.item_states(known)
  let prejudged = occurrence.is_prejudged(known)
  let by_person = occurrence.verdicts(known) != []
  fn(name) {
    reviewed
    || case prejudged, list.key_find(states, name) {
      // Without an item policy a person's verdict judged every item, and a
      // delegate's judgment its own item.
      False, Ok(occurrence.ByDelegate(by: Some(_), ..))
      | False, Ok(occurrence.JudgedByPerson(..))
      -> True
      False, Ok(occurrence.ByDelegate(by: None, ..)) -> False
      False, _ -> by_person
      // Judged by a person on the bundle, or by a person at the delegate
      // point; one the delegate point's own policy judged is automated.
      True, Ok(occurrence.JudgedByPerson(..))
      | True, Ok(occurrence.ByDelegate(by: Some(_), ..))
      -> True
      True, _ -> False
    }
  }
}

/// What one item policy version's pre-judgments came to (ADR 0078), over
/// settled bundles a person or a review checked: a pre-judgment is
/// `upheld` when the person kept a pre-approved item unchanged or left a
/// pre-denied one out; `too_permissive` when a pre-approved item was
/// corrected or removed; `too_strict` when a pre-denied item was kept.
/// Pre-judgments nobody checked count in `unchecked`.
pub type PolicyTally {
  PolicyTally(
    pre_approved: Int,
    pre_denied: Int,
    upheld: Int,
    too_permissive: Int,
    too_strict: Int,
    unchecked: Int,
  )
}

/// The item policy tally per item policy version, over accepted bundles.
pub fn policy_tally(
  occurrences: List(Occurrence(Bundle(o))),
) -> List(#(Int, PolicyTally)) {
  list.fold(occurrences, [], fn(tallies, known) {
    case item_version(known), reviewed_final(known), is_accepted(known) {
      Some(version), Some(final), True -> {
        let so_far =
          list.key_find(tallies, version)
          |> result.unwrap(PolicyTally(0, 0, 0, 0, 0, 0))
        let verified = verified_items(known)
        let diff = bundle.diff(known.recommendation.output, final)
        let change_of = fn(name) {
          list.find(diff, fn(one) { vocabulary.item_name(one.item) == name })
          |> result.map(fn(one) { one.change })
        }
        let counted =
          list.fold(pre_judgments(known), so_far, fn(tally, pair) {
            let #(name, answer) = pair
            case answer, verified(name), change_of(name) {
              item_policy.PreApprove, False, _ ->
                PolicyTally(
                  ..tally,
                  pre_approved: tally.pre_approved + 1,
                  unchecked: tally.unchecked + 1,
                )
              item_policy.PreApprove, True, Ok(bundle.Kept(..)) ->
                PolicyTally(
                  ..tally,
                  pre_approved: tally.pre_approved + 1,
                  upheld: tally.upheld + 1,
                )
              item_policy.PreApprove, True, _ ->
                PolicyTally(
                  ..tally,
                  pre_approved: tally.pre_approved + 1,
                  too_permissive: tally.too_permissive + 1,
                )
              item_policy.PreDeny(_), _, Ok(bundle.Removed(_))
              | item_policy.PreDeny(_), _, Error(_)
              ->
                case verified(name) {
                  True ->
                    PolicyTally(
                      ..tally,
                      pre_denied: tally.pre_denied + 1,
                      upheld: tally.upheld + 1,
                    )
                  False ->
                    PolicyTally(
                      ..tally,
                      pre_denied: tally.pre_denied + 1,
                      unchecked: tally.unchecked + 1,
                    )
                }
              item_policy.PreDeny(_), _, _ ->
                PolicyTally(
                  ..tally,
                  pre_denied: tally.pre_denied + 1,
                  too_strict: tally.too_strict + 1,
                )
              item_policy.NeedsOperator, _, _ | item_policy.HandTo(_), _, _ ->
                tally
            }
          })
        list.key_set(tallies, version, counted)
      }
      _, _, _ -> tallies
    }
  })
}

/// What a bundle policy's denials came to (ADR 0078), per the version
/// that gave each: proposals it `rejected`, acts it refused and
/// `record_refusal` kept (`refused_acts`), and bundles it sent back to its
/// default set after a delegate's return (`sent_back`). A bundle rejected
/// because the item policy or the delegates denied every item is not the
/// bundle policy's deny and is not counted.
pub type DenyTally {
  DenyTally(rejected: Int, refused_acts: Int, sent_back: Int)
}

/// The deny tally per bundle policy version.
pub fn deny_tally(occurrences: List(Occurrence(o))) -> List(#(Int, DenyTally)) {
  list.fold(occurrences, [], fn(tallies, known) {
    list.fold(known.entries, tallies, fn(tallies, e) {
      case e.event {
        entry.PolicyApplied(
          version:,
          outcome: policy.Deny(reason:),
          deny_asks:,
          ..,
        ) ->
          case reason.category == decisions.every_item_denied, deny_asks {
            True, _ -> tallies
            False, Some(_) ->
              bump_deny(tallies, version, fn(t) {
                DenyTally(..t, sent_back: t.sent_back + 1)
              })
            False, None ->
              bump_deny(tallies, version, fn(t) {
                DenyTally(..t, rejected: t.rejected + 1)
              })
          }
        entry.VerdictRefused(denied_by: Some(version), ..) ->
          bump_deny(tallies, version, fn(t) {
            DenyTally(..t, refused_acts: t.refused_acts + 1)
          })
        _ -> tallies
      }
    })
  })
}

fn bump_deny(
  tallies: List(#(Int, DenyTally)),
  version: Int,
  change: fn(DenyTally) -> DenyTally,
) -> List(#(Int, DenyTally)) {
  let so_far =
    list.key_find(tallies, version) |> result.unwrap(DenyTally(0, 0, 0))
  list.key_set(tallies, version, change(so_far))
}

/// What one delegate point did with the items handed to it (ADR 0078):
/// `handed` items, of which the delegate `approved`, `corrected` or
/// `rejected` some, some came back `unjudged`, some are still `out`, and
/// some were `recalled` when their bundle settled first.
pub type Escalations {
  Escalations(
    handed: Int,
    approved: Int,
    corrected: Int,
    rejected: Int,
    unjudged: Int,
    out: Int,
    /// Out when the bundle settled: recalled, or never created because
    /// the bundle was rejected at admission.
    recalled: Int,
  )
}

/// The escalations per delegate point, over bundles.
pub fn escalations(
  occurrences: List(Occurrence(o)),
) -> List(#(String, Escalations)) {
  list.fold(occurrences, [], fn(tallies, known) {
    let bump = fn(tallies, point, change) {
      let so_far =
        list.key_find(tallies, point)
        |> result.unwrap(Escalations(0, 0, 0, 0, 0, 0, 0))
      list.key_set(tallies, point, change(so_far))
    }
    let tallies =
      list.fold(known.entries, tallies, fn(tallies, e) {
        case e.event {
          entry.PolicyApplied(items:, item_version: Some(_), ..) ->
            list.fold(items, tallies, fn(tallies, pair) {
              case pair.1 {
                item_policy.HandTo(point:) ->
                  bump(tallies, point, fn(t: Escalations) {
                    Escalations(..t, handed: t.handed + 1)
                  })
                _ -> tallies
              }
            })
          entry.HandedOver(to:, ..) ->
            list.fold(to, tallies, fn(tallies, pair) {
              bump(tallies, pair.1, fn(t: Escalations) {
                Escalations(..t, handed: t.handed + 1)
              })
            })
          entry.Returned(from:, result:, ..) ->
            bump(tallies, from, fn(t: Escalations) {
              case result {
                entry.DelegateApproved ->
                  Escalations(..t, approved: t.approved + 1)
                entry.DelegateCorrected(_) ->
                  Escalations(..t, corrected: t.corrected + 1)
                entry.DelegateRejected(_) ->
                  Escalations(..t, rejected: t.rejected + 1)
                entry.DelegateUnjudged(_) ->
                  Escalations(..t, unjudged: t.unjudged + 1)
              }
            })
          _ -> tallies
        }
      })
    let settled = occurrence.is_settled(known.status)
    list.fold(occurrence.outstanding(known), tallies, fn(tallies, pair) {
      bump(tallies, pair.1, fn(t: Escalations) {
        case settled {
          True -> Escalations(..t, recalled: t.recalled + 1)
          False -> Escalations(..t, out: t.out + 1)
        }
      })
    })
  })
}

fn item_version(known: Occurrence(o)) -> Option(Int) {
  list.find_map(known.entries, fn(e) {
    case e.event {
      entry.PolicyApplied(item_version: Some(version), ..) -> Ok(version)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

fn pre_judgments(known: Occurrence(o)) -> List(#(String, item_policy.Answer)) {
  list.find_map(known.entries, fn(e) {
    case e.event {
      entry.PolicyApplied(items:, item_version: Some(_), ..) -> Ok(items)
      _ -> Error(Nil)
    }
  })
  |> result.unwrap([])
}

fn is_accepted(known: Occurrence(o)) -> Bool {
  case known.status {
    occurrence.Accepted(..)
    | occurrence.Held(..)
    | occurrence.Released(..)
    | occurrence.Refused(_) -> True
    _ -> False
  }
}

/// The final list after the reviews (`occurrence.reviewed`), or `None`
/// when a review rejected it.
fn reviewed_final(known: Occurrence(Bundle(o))) -> Option(Bundle(o)) {
  let rejected =
    list.any(occurrence.reviews(known), fn(review) {
      case review.verdict {
        Reject(_) -> True
        Approve | Correct(..) -> False
      }
    })
  case rejected {
    True -> None
    False -> Some(occurrence.reviewed(known))
  }
}

/// Precision: of the items recommended in accepted proposals, the share
/// kept unchanged, `kept / items_proposed`. It asks how much of what the
/// recommender proposed was right as proposed. `Error(Nil)` when none was
/// recommended.
pub fn bundle_precision(tally: BundleTally) -> Result(Float, Nil) {
  ratio(tally.kept, tally.items_proposed)
}

/// Recall: of the items the final lists hold, the share whose slot the
/// recommender proposed, `(kept + corrected) / (kept + corrected + added)`.
/// It asks how much of what was needed the recommender thought of, so a
/// corrected item counts (its slot was proposed) where precision does not,
/// and a removed item lowers precision but not recall. `Error(Nil)` when
/// the final lists held none.
pub fn bundle_recall(tally: BundleTally) -> Result(Float, Nil) {
  let found = tally.kept + tally.corrected
  ratio(found, found + tally.added)
}

fn ratio(part: Int, whole: Int) -> Result(Float, Nil) {
  case whole {
    0 -> Error(Nil)
    _ -> Ok(int.to_float(part) /. int.to_float(whole))
  }
}

/// Where an example's parts are resolved from at export time.
pub type Archive {
  Archive(
    /// The renderer that built the model's prompt from a context. It fails
    /// for a renderer version it does not have. It sees only the manifest:
    /// when the real prompt was captured as evidence (one provider call's
    /// exact request), name that evidence among the context's references
    /// and return its content here through the same resolver.
    render: fn(Manifest) -> Result(String, String),
    /// Reads retained elsewhere, such as in the run an explanation points
    /// into, each named as the library names a read: its name as the
    /// reference's kind and its argument as its id (`model.reference`). It
    /// is given the explanation of the recommender that answered (inside a
    /// `Cascaded` one). Return `[]` when the recommendation's own reads are
    /// the whole story. A read it returns that the record already holds is
    /// not added again, however often it returns it.
    reads: fn(Explanation) -> List(Ref),
    /// The content of a reference to immutable data or evidence: the same
    /// resolver a card uses.
    content: Resolver,
  )
}

/// Why an example could not be exported.
pub type ExportError {
  /// The occurrence had not been recommended at the stated time.
  NotYetRecommended
  /// The archive has no renderer for the context.
  RenderFailed(reason: String)
  /// The archive cannot resolve a reference the record names.
  MissingContent(ref: Ref, failure: Failure)
  /// The record holds one read, by name and argument, under two references
  /// that do not resolve to one content (two contents, or one the archive
  /// cannot resolve): `first` and then `second`, in the export's order. The
  /// store refuses to write such reads, so the record was not written by
  /// the library, and no replay could give each of its readers what it
  /// received. References are compared before any read is resolved, so
  /// this comes before `MissingContent`.
  CorruptRecord(name: String, argument: String, first: Ref, second: Ref)
  /// The archive's reads name a read, by name and argument, that the
  /// export already holds under `kept` (the record's reference, or one the
  /// archive gave earlier), as `archive`, and the two do not resolve to one
  /// content: they give two contents, or one of them does not resolve. Two
  /// references that resolve to one content are one read. Checked after
  /// the record's own reads, and before `MissingContent`.
  ArchiveDisagrees(name: String, argument: String, kept: Ref, archive: Ref)
}

/// One training example: an occurrence as it was known at a stated time,
/// with every input resolved. It needs nothing else to be replayed. Only
/// `example` builds one and only `widened` changes one, so its reads hold
/// one content for each read, and `sources` gives every reader what it
/// received. Read it with `as_of`, `known`, `prompt`, `context`, `reads`
/// and `expansions`.
pub opaque type Example(output) {
  Example(
    as_of: Timestamp,
    known: Occurrence(output),
    prompt: String,
    context: List(#(Ref, String)),
    reads: List(#(Ref, String)),
    expansions: List(#(String, String)),
  )
}

/// The time the example was exported as of.
pub fn as_of(example: Example(o)) -> Timestamp {
  example.as_of
}

/// The occurrence folded from only the entries up to `as_of`.
pub fn known(example: Example(o)) -> Occurrence(o) {
  example.known
}

/// The prompt the archive's renderer built from the context.
pub fn prompt(example: Example(o)) -> String {
  example.prompt
}

/// Each context reference with its content.
pub fn context(example: Example(o)) -> List(#(Ref, String)) {
  example.context
}

/// Each read the model received, once, named by its name (`kind`) and
/// argument (`id`), with its content: the abstaining stages' first, then
/// the recommendation's, then the archive's. One content per read.
pub fn reads(example: Example(o)) -> List(#(Ref, String)) {
  example.reads
}

/// What validators opened beyond the card, as `#(read, content)`.
pub fn expansions(example: Example(o)) -> List(#(String, String)) {
  example.expansions
}

/// Export an occurrence as it was known at `as_of`, resolving every input
/// once. Every example replays exactly: an occurrence whose own reads hold
/// one read with two contents is refused with `CorruptRecord`, and an
/// archive whose reads give a read the export holds another content, or
/// none, with `ArchiveDisagrees`. Each read is in the example once, in the order
/// first read: the abstaining stages', the recommendation's, then the
/// archive's.
pub fn example(
  occurrence: Occurrence(o),
  as_of as_of: Timestamp,
  from archive: Archive,
) -> Result(Example(o), ExportError) {
  use known <- result.try(
    occurrence.as_of(occurrence, as_of)
    |> result.replace_error(NotYetRecommended),
  )
  use prompt <- result.try(
    archive.render(known.context) |> result.map_error(RenderFailed),
  )
  let resolve = fn(ref: Ref) {
    archive.content(ref) |> result.map_error(MissingContent(ref, _))
  }
  use context <- result.try(
    list.try_map(known.context.refs, fn(ref) {
      resolve(ref) |> result.map(fn(content) { #(ref, content) })
    }),
  )
  let explanation = known.recommendation.explanation
  // Stages of a cascade that abstained read first; the answering stage's
  // reads are on the recommendation; then the archive's. Each read is kept
  // once: a stage and the answering stage that made one read received one
  // content (a run reads a snapshot), and the archive naming a read the
  // record holds names it again, perhaps by the reference the library
  // gives it where the source gave its own.
  use recorded <- result.try(
    vocabulary.abstained(explanation)
    |> list.flat_map(fn(stage) { vocabulary.received(stage.reads) })
    |> list.append(vocabulary.received(known.recommendation.reads))
    |> list.unique
    |> one_content_each([], resolve, CorruptRecord),
  )
  use reads <- result.try(
    archive.reads(vocabulary.answering(explanation))
    |> list.unique
    |> one_content_each(
      list.reverse(recorded),
      resolve,
      fn(name, argument, kept, archive) {
        ArchiveDisagrees(name:, argument:, kept:, archive:)
      },
    ),
  )
  use reads <- result.try(
    list.try_map(reads, fn(read) {
      resolve(read) |> result.map(fn(content) { #(read, content) })
    }),
  )
  use expansions <- result.try(
    list.try_map(occurrence.expansions(known), fn(expansion) {
      resolve(expansion.1)
      |> result.map(fn(content) { #(expansion.0, content) })
    }),
  )
  Ok(Example(as_of:, known:, prompt:, context:, reads:, expansions:))
}

/// Each read once, after those already `kept` (newest first), under the
/// first reference that names it. References are compared first, and only
/// two references to one name and argument are resolved: they are one read
/// when both resolve to one content, and otherwise the first two that
/// disagree are refused with `disagree`, also when one of them does not
/// resolve, which says more than the missing content.
fn one_content_each(
  reads: List(Ref),
  kept: List(Ref),
  resolve: fn(Ref) -> Result(String, ExportError),
  disagree: fn(String, String, Ref, Ref) -> ExportError,
) -> Result(List(Ref), ExportError) {
  list.try_fold(reads, kept, fn(kept, read) {
    case
      list.find(kept, fn(one: Ref) {
        one.kind == read.kind && one.id == read.id
      })
    {
      Error(Nil) -> Ok([read, ..kept])
      Ok(first) ->
        case resolve(first), resolve(read) {
          Ok(same), Ok(content) if same == content -> Ok(kept)
          _, _ -> Error(disagree(read.kind, read.id, first, read))
        }
    }
  })
  |> result.map(list.reverse)
}

/// Which reads a point's model makes, for one read name: what an
/// application reads to decide which reads to fetch before its model runs.
/// Each distinct read (a name, an argument and the content received) is
/// counted once for the recommendation that made it and once for each
/// failed attempt that made it, in one of five places by how its
/// occurrence was judged, by the rule `tally` states. `times` adds the
/// five.
pub type ReadTally {
  ReadTally(
    /// Examples that made the read at least once.
    examples: Int,
    /// Times made for a recommendation people let through as recommended.
    agreed: Int,
    /// Times made for a recommendation people let through corrected.
    corrected: Int,
    /// Times made for a recommendation people rejected.
    rejected: Int,
    /// Times made for a recommendation nobody judged: the policy accepted
    /// it, or it is still waiting, expired or was withdrawn.
    unjudged: Int,
    /// Times made by a failed attempt before the recommendation.
    failed: Int,
  )
}

/// Times the read was made in all: the sum of the tally's five counts.
pub fn times(tally: ReadTally) -> Int {
  tally.agreed
  + tally.corrected
  + tally.rejected
  + tally.unjudged
  + tally.failed
}

type Judged {
  Agreed
  Corrected
  Rejected
  Unjudged
  Failed
}

/// The read tally per read name, in the order the names first appear. An
/// example's recommendation makes the reads the export holds
/// (`Example.reads`: those of cascade stages that abstained, those on the
/// recommendation, and those the archive returned), and each failed attempt
/// before it makes the reads it received. A `widened` example counts what
/// validators opened in place of the reads it answers, and what they
/// opened that the model never read besides, so tally the examples as
/// `example` exports them.
///
/// A delegate occurrence, which a bundle handed an item to, carries the
/// bundle recommendation's reads but made none of its own: the bundle's
/// model made them, once. It counts nowhere, so a bundle tallied with its
/// delegates counts each read once. A widened delegate example counts
/// nothing either, so what a delegate's validators opened is not tallied.
pub fn read_tally(examples: List(Example(o))) -> List(#(String, ReadTally)) {
  list.fold(examples, [], fn(tallies, example) {
    case example.known.parent {
      Some(ParentBundle(_)) -> tallies
      _ -> count_reads(tallies, example)
    }
  })
}

fn count_reads(
  tallies: List(#(String, ReadTally)),
  example: Example(o),
) -> List(#(String, ReadTally)) {
  let known = example.known
  let judged = case passed(known) {
    Some(output) if output == known.recommendation.output -> Agreed
    Some(_) -> Corrected
    None ->
      case is_rejected(known) {
        True -> Rejected
        False -> Unjudged
      }
  }
  let made =
    list.append(
      list.flat_map(known.attempts, fn(attempt) {
        list.map(vocabulary.received(attempt.failure.reads), fn(ref) {
          #(ref.kind, Failed)
        })
      }),
      list.map(example.reads, fn(pair) { #({ pair.0 }.kind, judged) }),
    )
  let tallies =
    list.fold(made, tallies, fn(tallies, one) {
      let #(name, judged) = one
      use t <- bump_read(tallies, name)
      case judged {
        Agreed -> ReadTally(..t, agreed: t.agreed + 1)
        Corrected -> ReadTally(..t, corrected: t.corrected + 1)
        Rejected -> ReadTally(..t, rejected: t.rejected + 1)
        Unjudged -> ReadTally(..t, unjudged: t.unjudged + 1)
        Failed -> ReadTally(..t, failed: t.failed + 1)
      }
    })
  list.map(made, fn(one) { one.0 })
  |> list.unique
  |> list.fold(tallies, fn(tallies, name) {
    use t <- bump_read(tallies, name)
    ReadTally(..t, examples: t.examples + 1)
  })
}

fn bump_read(
  tallies: List(#(String, ReadTally)),
  name: String,
  change: fn(ReadTally) -> ReadTally,
) -> List(#(String, ReadTally)) {
  let so_far =
    list.key_find(tallies, name)
    |> result.unwrap(ReadTally(0, 0, 0, 0, 0, 0))
  list.key_set(tallies, name, change(so_far))
}

/// The example as a versioned `"decision-example.v2"` document, as JSON
/// text, as a durable job appends it to a training lake. Outputs keep their
/// numbers exact, as the point's codec writes them. An error means the
/// codec cannot encode an output the example carries.
///
/// Every document has the same members. Each of `verdicts`, which holds
/// the verdicts and then the reviews, is `{by, verdict, surface}`: the
/// surface is what the application said the verdict came through
/// (`decisions.through`, ADR 0081), `null` when it said nothing. After the
/// members of the occurrence come the six of the per-item supervision of a
/// bundle (ADR 0080), each fact written once:
///
/// - `item_policy_version`: the version of the item policy that pre-judged
///   the bundle at admission, `null` when none did, which is the case of
///   every occurrence that is not a bundle's.
/// - `pre_judgments`: `{item, answer}`, the item policy's answer for each
///   item. An item it handed to a delegate point has the answer `hand_to`
///   and is not repeated in `hand_overs`.
/// - `items`: `{item, state}`, where each item stands
///   (`occurrence.item_states`). Without an item policy it holds only the
///   items a person named or handed over; a verdict judged the others
///   with the whole list.
/// - `item_reasons`: `{by, item, reason}`, every reason a person gave for
///   one item on the bundle, in a verdict, a hand-over or a review. A
///   delegate's reason is in `returns`, not here.
/// - `hand_overs`: `{item, point, by, surface}`, each item a person handed
///   to a delegate point, with the surface of that act, `null` when the
///   application gave none.
/// - `returns`: `{item, point, by, result}`, each delegate point's result
///   for an item, in record order. A `corrected` result holds the reason
///   and the `command` the delegate corrected the item to, as the point's
///   codec writes it; a `rejected` one the reason; an `unjudged` one the
///   cause.
///
/// A member with nothing to say is an empty array, so "the item policy
/// said nothing" (`item_policy_version` set, `pre_judgments` empty) reads
/// apart from "no item policy" (`item_policy_version` null).
///
/// `by` is a person's subject where only a person can act (`verdicts`,
/// `notes`, `item_reasons`, `hand_overs`, the state `judged_by_person`).
/// Where a delegate point's own policy may have judged with no person
/// (`returns`, the state `by_delegate`), it is tagged:
/// `{"t": "person", "subject": ..}` or `{"t": "point", "point": ..}`.
pub fn example_to_json(
  example: Example(o),
  output: Codec(o),
) -> Result(String, String) {
  let known = example.known
  let pair = fn(name: String, pair: #(String, String)) {
    json.object([
      #(name, json.string(pair.0)),
      #("content", json.string(pair.1)),
    ])
  }
  use recommendation <- result.try(wire.recommendation(
    known.recommendation,
    output,
  ))
  use verdicts <- result.try(
    list.try_map(verdicts(known), fn(given) {
      wire.verdict(given.verdict, output)
      |> result.map(fn(encoded) {
        value.Object([
          #("by", value.String(given.by)),
          #("verdict", encoded),
          // Always there, null without one, as every member of the export.
          #("surface", case given.surface {
            Some(surface) -> value.String(vocabulary.surface_name(surface))
            None -> value.Null
          }),
        ])
      })
    }),
  )
  use assessments <- result.try(
    list.try_map(occurrence.assessments(known), wire.assessment(_, output)),
  )
  use final <- result.try(case occurrence.final(known) {
    Some(final) -> wire.encode(output, final)
    None -> Ok(value.Null)
  })
  use items <- result.map(item_members(known, output))
  let plain = fn(name: String, item: Json) { #(name, exact.from_json(item)) }
  value.Object([
    plain("format", json.string("decision-example.v2")),
    plain("occurrence", json.string(key.to_string(known.id))),
    plain("point", json.string(known.point)),
    plain("as_of", wire.time(example.as_of)),
    plain("renderer", json.string(known.context.renderer)),
    plain("prompt", json.string(example.prompt)),
    plain(
      "context",
      json.array(example.context, fn(pair) {
        json.object([
          #("ref", wire.ref(pair.0)),
          #("content", json.string(pair.1)),
        ])
      }),
    ),
    plain(
      "reads",
      json.array(example.reads, fn(pair) {
        let read: Ref = pair.0
        json.object([
          #("name", json.string(read.kind)),
          #("argument", json.string(read.id)),
          #("result", wire.ref(read)),
          #("content", json.string(pair.1)),
        ])
      }),
    ),
    #("recommendation", recommendation),
    plain("policy_version", wire.optional(known.policy_version, json.int)),
    plain("expansions", json.array(example.expansions, pair("read", _))),
    plain("notes", json.array(occurrence.notes(known), pair("by", _))),
    #("verdicts", value.Array(verdicts)),
    #("assessments", value.Array(assessments)),
    #("final", final),
    ..items
  ])
  |> value.to_string
}

/// The per-item supervision of a bundle, as the last six members of the
/// export, always in this order (`example_to_json` says what each holds).
/// An error means the codec cannot encode the list a return left.
fn item_members(
  known: Occurrence(o),
  output: Codec(o),
) -> Result(List(#(String, Value)), String) {
  let pre =
    list.find_map(known.entries, fn(e) {
      case e.event {
        entry.PolicyApplied(items:, item_version: Some(version), ..) ->
          Ok(#(version, items))
        _ -> Error(Nil)
      }
    })
  let #(version, answers) = case pre {
    Ok(#(version, answers)) -> #(json.int(version), answers)
    Error(Nil) -> #(json.null(), [])
  }
  let pre_judgments =
    json.array(answers, fn(pair) {
      json.object([
        #("item", json.string(pair.0)),
        #("answer", item_policy.answer_to_json(pair.1)),
      ])
    })
  let items =
    json.array(occurrence.item_states(known), fn(pair) {
      json.object([
        #("item", json.string(pair.0)),
        #("state", item_state_json(pair.1)),
      ])
    })
  // What people did on the bundle. A delegate's reason and the item
  // policy's hand-over are written where they were given: in `returns`
  // and in `pre_judgments`.
  let reasons =
    list.flat_map(known.entries, fn(e) {
      case e.event {
        entry.Decided(by:, reasons:, ..)
        | entry.Reviewed(by:, reasons:, ..)
        | entry.HandedOver(by:, reasons:, ..) ->
          list.map(reasons, fn(pair) {
            json.object([
              #("by", json.string(by)),
              #("item", json.string(vocabulary.item_name(pair.0))),
              #("reason", wire.reason(pair.1)),
            ])
          })
        _ -> []
      }
    })
  let hand_overs =
    list.flat_map(known.entries, fn(e) {
      case e.event {
        entry.HandedOver(by:, to:, surface:, ..) ->
          list.map(to, fn(pair) {
            json.object([
              #("item", json.string(pair.0)),
              #("point", json.string(pair.1)),
              #("by", json.string(by)),
              #(
                "surface",
                json.nullable(
                  option.map(surface, vocabulary.surface_name),
                  json.string,
                ),
              ),
            ])
          })
        _ -> []
      }
    })
  use returns <- result.map(
    list.filter_map(known.entries, fn(e) {
      case e.event {
        entry.Returned(from:, item:, by:, result:, standing:) ->
          Ok(return_value(from, item, by, result, standing, output))
        _ -> Error(Nil)
      }
    })
    |> result.all,
  )
  let plain = fn(name: String, item: Json) { #(name, exact.from_json(item)) }
  [
    plain("item_policy_version", version),
    plain("pre_judgments", pre_judgments),
    plain("items", items),
    plain("item_reasons", json.preprocessed_array(reasons)),
    plain("hand_overs", json.preprocessed_array(hand_overs)),
    #("returns", value.Array(returns)),
  ]
}

/// One delegate point's result for one item. A correction holds the
/// command the item has in `standing`, the list as the return left it,
/// taken from that list as `output` encodes it, so its numbers stay exact.
fn return_value(
  from: String,
  item: vocabulary.Item,
  by: Option(String),
  result: entry.DelegateResult,
  standing: o,
  output: Codec(o),
) -> Result(Value, String) {
  let name = vocabulary.item_name(item)
  let reason = fn(reason) { #("reason", exact.from_json(wire.reason(reason))) }
  use result <- result.map(case result {
    entry.DelegateApproved -> Ok(exact.tagged("approved", []))
    entry.DelegateCorrected(reason: given) -> {
      use encoded <- result.try(wire.encode(output, standing))
      bundle.encoded_command(encoded, item: name)
      |> result.replace_error(
        "the list a return left does not hold the corrected item " <> name,
      )
      |> result.map(fn(command) {
        exact.tagged("corrected", [reason(given), #("command", command)])
      })
    }
    entry.DelegateRejected(reason: given) ->
      Ok(exact.tagged("rejected", [reason(given)]))
    entry.DelegateUnjudged(cause:) ->
      Ok(exact.tagged("unjudged", [#("cause", value.String(cause))]))
  })
  value.Object([
    #("item", value.String(name)),
    #("point", value.String(from)),
    #("by", exact.from_json(judge_json(by, from))),
    #("result", result),
  ])
}

/// Who judged an item at a delegate point: the person named, or the
/// point's own policy when no person did.
fn judge_json(by: Option(String), point: String) -> Json {
  case by {
    Some(subject) -> wire.tagged("person", [#("subject", json.string(subject))])
    None -> wire.tagged("point", [#("point", json.string(point))])
  }
}

fn item_state_json(state: occurrence.ItemState) -> Json {
  case state {
    occurrence.PreJudged(answer:) ->
      wire.tagged("pre_judged", [
        #("answer", item_policy.answer_to_json(answer)),
      ])
    occurrence.JudgedByPerson(by:, how:, pre:) ->
      wire.tagged("judged_by_person", [
        #("by", json.string(by)),
        #(
          "judged",
          json.string(case how {
            entry.Kept -> "kept"
            entry.Changed -> "changed"
            entry.Removed -> "removed"
          }),
        ),
        #("pre", item_policy.answer_to_json(pre)),
      ])
    occurrence.Out(point:) ->
      wire.tagged("out", [#("point", json.string(point))])
    occurrence.ByDelegate(point:, by:, kept:) ->
      wire.tagged("by_delegate", [
        #("point", json.string(point)),
        #("by", judge_json(by, point)),
        #("kept", json.bool(kept)),
      ])
    occurrence.ReturnedUnjudged(point:, cause:) ->
      wire.tagged("returned_unjudged", [
        #("point", json.string(point)),
        #("cause", json.string(cause)),
      ])
  }
}

fn verdicts(known: Occurrence(o)) -> List(occurrence.Given(o)) {
  list.append(occurrence.verdicts(known), occurrence.reviews(known))
}

/// What a candidate model would have scored on recorded occurrences.
pub type Replay {
  Replay(
    tally: Tally,
    /// Occurrences the candidate could not answer, as
    /// `#(occurrence, failure)`: a read the record does not hold, for one.
    unanswered: List(#(Key, Failure)),
  )
}

/// Run `candidate` over examples through `decisions/model.run`. Its whole
/// world is each example. It calls no gated tool, writes no record, and
/// has no path to a network that `decisions` hands it. A candidate that
/// raises is reported as unanswered, not as a crash.
///
/// What is judged follows the rule `tally` states, so for the same
/// occurrences `replay(..).tally.judged` equals the recorded tally's
/// `judged`: an occurrence is judged when people let an output through,
/// and the candidate agrees when its output is `same` as that one. An
/// occurrence that was only rejected is judged by neither. Accuracy is
/// scored against what proved true: the truth an assessment names, or the
/// final output when it proved right.
pub fn replay(
  examples: List(Example(o)),
  candidate: Model(o),
  same same: fn(o, o) -> Bool,
) -> Replay {
  list.map(examples, replay_one(_, candidate, same:)) |> merge
}

/// Replay one example: the pure half of `replay`, for callers that spread
/// examples over processes and `merge` the results.
pub fn replay_one(
  example: Example(o),
  candidate: Model(o),
  same same: fn(o, o) -> Bool,
) -> Replay {
  case answer(example, candidate) {
    Error(failure) ->
      Replay(tally: nothing, unanswered: [#(example.known.id, failure)])
    Ok(recommendation) ->
      Replay(
        tally: score(nothing, example.known, recommendation.output, same),
        unanswered: [],
      )
  }
}

/// What `candidate` answers on one example, with the example as its whole
/// world: the recorded context and the recorded reads (`sources`), through
/// `decisions/model.run`, so a candidate that raises or asks for a read the
/// record lacks is an `Error`. Every replay runs the candidate this way;
/// call it to score a candidate by a metric of your own.
pub fn answer(
  example: Example(o),
  candidate: Model(o),
) -> Result(Recommendation(o), Failure) {
  model.run(candidate, example.known.context, sources(example))
}

/// What a candidate model's lists would have scored on recorded bundles.
pub type BundleReplay {
  BundleReplay(
    /// The candidate's lists counted by the rules of `BundleTally`, as
    /// `bundle_tally` counts the recorded recommendations.
    tally: BundleTally,
    /// Occurrences the candidate could not answer, as in `Replay`. They
    /// count nowhere in `tally`, not even in `proposed`.
    unanswered: List(#(Key, Failure)),
  )
}

/// Run `candidate` over the examples of a bundle point, as `replay` does,
/// and score each list it answers item by item against what people let
/// through, by the rules `bundle_tally` uses for the recorded
/// recommendation: the same final list (after the reviews), the same
/// `bundle.diff`, and the same items judged by a person. An item of the
/// candidate's list that no person judged, because the item policy or a
/// delegate point's policy judged it or the policy released the list,
/// counts in `unverified`; so does an item the candidate proposed that
/// nobody saw, on a bundle an item policy pre-judged, and an item the
/// recommendation held that the candidate left out and no person judged,
/// so the candidate is neither credited nor marked down for what nobody
/// checked. Where a person judged the list whole (a verdict with no item
/// policy, or a review), an item the candidate proposed that the final
/// list lacks counts as `removed`: that list is the one a person left as
/// complete. So `bundle_precision` and `bundle_recall` of the candidate's
/// tally compare with those of the recorded one over the same examples. A
/// proposal rejected or denied is counted as the record says, whatever the
/// candidate answered.
pub fn bundle_replay(
  examples: List(Example(Bundle(o))),
  candidate: Model(Bundle(o)),
) -> BundleReplay {
  let #(tally, unanswered) =
    list.fold(examples, #(no_bundles, []), fn(sum, example) {
      let #(tally, unanswered) = sum
      case answer(example, candidate) {
        Ok(recommendation) -> #(
          add_bundles(tally, bundle_score(example.known, recommendation.output)),
          unanswered,
        )
        Error(failure) -> #(tally, [#(example.known.id, failure), ..unanswered])
      }
    })
  BundleReplay(tally:, unanswered: list.reverse(unanswered))
}

/// What `policy` would have said about a recorded example when it was
/// recommended: the point's facts of the recommended output, the
/// recommender's signals and what consulted points returned, evaluated
/// under the candidate policy with no time waited. Use it beside `replay`
/// to see, before publishing a version, how many recorded occurrences it
/// would have let proceed and how many of those people corrected or
/// rejected.
pub fn answer_under(
  example: Example(o),
  policy candidate: Policy,
  point point: Point(o, k),
) -> Outcome {
  let known = example.known
  let facts =
    decisions.policy_facts(
      point,
      known.recommendation,
      informed: known.informed,
    )
  policy.timeline(candidate, known.recommendation.by, facts, waited: 0).0
}

/// What `policy` would say about a candidate model's answer on a recorded
/// example: the candidate runs on the example's recorded sources (as in
/// `replay`), and its recommendation is evaluated as `answer_under`
/// evaluates the recorded one, with the facts consulted points returned.
/// Returns the candidate's recommendation with the policy's answer, or why
/// the candidate could not answer from the record.
pub fn candidate_under(
  example: Example(o),
  candidate candidate: Model(o),
  policy policy_version: Policy,
  point point: Point(o, k),
) -> Result(#(Recommendation(o), Outcome), Failure) {
  let known = example.known
  use recommendation <- result.map(answer(example, candidate))
  let facts =
    decisions.policy_facts(point, recommendation, informed: known.informed)
  #(
    recommendation,
    policy.timeline(policy_version, recommendation.by, facts, waited: 0).0,
  )
}

/// How triggers fared before a recommendation, for coverage: how many
/// records were read (`records`), every one of which began with an
/// expectation; how many were recommended before their expectation ended;
/// how many ended before anything was recommended, by how they ended: a
/// newer event superseded it, it lapsed
/// at its own deadline (the expiry written: a record lapsed by the clock
/// whose wake-up has not run yet still counts as expected), the
/// application withdrew it or gave up; and how many are still expected
/// with nothing recommended (work in flight, or a worker that died for
/// good). A record counts by the ending before its recommendation also
/// when a late recommendation came after it, so a withdrawal or a give-up
/// is never hidden by a model that answered too late. The columns other
/// than `records` partition it: each record counts in exactly one.
pub type Coverage {
  Coverage(
    records: Int,
    recommended_in_time: Int,
    superseded_before: Int,
    lapsed_before: Int,
    still_expected: Int,
    withdrawn_before: Int,
    gave_up_before: Int,
  )
}

/// Count `Coverage` over records read with `decisions.read_record`.
pub fn coverage(records: List(decisions.Record(o))) -> Coverage {
  // A record counts by how its expectation ended before anything was
  // recommended, whether or not a late recommendation came after, and one
  // recommended before any ending counts as recommended in time, so the
  // columns partition `records`.
  let ended = fn(sum: Coverage, cause: Option(ending.ExpiryCause)) {
    case cause {
      Some(ending.Superseded(_)) ->
        Coverage(..sum, superseded_before: sum.superseded_before + 1)
      Some(ending.DeadlinePassed) | Some(ending.Recalled) ->
        Coverage(..sum, lapsed_before: sum.lapsed_before + 1)
      Some(ending.Withdrawn(_)) ->
        Coverage(..sum, withdrawn_before: sum.withdrawn_before + 1)
      Some(ending.GaveUp(_)) ->
        Coverage(..sum, gave_up_before: sum.gave_up_before + 1)
      None -> sum
    }
  }
  list.fold(records, Coverage(0, 0, 0, 0, 0, 0, 0), fn(sum, record) {
    let sum = Coverage(..sum, records: sum.records + 1)
    case record {
      decisions.Begun(known) ->
        case occurrence.ended_before(known) {
          None ->
            Coverage(..sum, recommended_in_time: sum.recommended_in_time + 1)
          before -> ended(sum, before)
        }
      decisions.NotBegun(pending) ->
        case pending.ended {
          None -> Coverage(..sum, still_expected: sum.still_expected + 1)
          before -> ended(sum, before)
        }
    }
  })
}

/// Add up replays that ran apart, keeping their order.
pub fn merge(replays: List(Replay)) -> Replay {
  list.fold(replays, Replay(tally: nothing, unanswered: []), fn(sum, replay) {
    Replay(
      tally: add(sum.tally, replay.tally),
      unanswered: list.append(sum.unanswered, replay.unanswered),
    )
  })
}

/// A candidate's whole world for one example: the recorded context and
/// the recorded reads. A read answers by its name and argument
/// (`model.recorded`), and an example holds one content for each
/// (`example` refuses a record that holds two), so the replay gives every
/// reader, every stage of a cascade included, what it received.
pub fn sources(example: Example(o)) -> model.Sources {
  model.recorded(context: example.context, reads: example.reads)
}

/// The example with what validators opened beyond the card laid over what
/// a candidate may read: the context as the validator saw it. What a
/// validator opened is later knowledge, so it is consulted before the
/// reads: a read of the same name and argument is answered with what was
/// opened, in the read's place, and a read nobody made is added after the
/// reads. Of one read opened twice with different content, the last
/// opened answers. The widened example still holds one content per read.
pub fn widened(example: Example(o)) -> Example(o) {
  let opened =
    list.zip(occurrence.expansions(example.known), example.expansions)
    |> list.fold([], fn(opened, pair) {
      let #(#(_, ref), #(_, content)) = pair
      list.key_set(opened, #(ref.kind, ref.id), #(ref, content))
    })
  let laid =
    list.map(example.reads, fn(pair) {
      let read: Ref = pair.0
      list.key_find(opened, #(read.kind, read.id))
      |> result.unwrap(pair)
    })
  let added =
    list.filter(opened, fn(one) {
      !list.any(example.reads, fn(pair) {
        #({ pair.0 }.kind, { pair.0 }.id) == one.0
      })
    })
    |> list.map(fn(one) { one.1 })
  Example(..example, reads: list.append(laid, added))
}

/// Agreement against the output validators let through; accuracy against
/// what proved true.
/// People judged it and let nothing through: a rejection, as a verdict or
/// as a review, ended their judgment.
fn is_rejected(known: Occurrence(o)) -> Bool {
  case known.status {
    occurrence.Rejected(..) -> True
    occurrence.Released(..) ->
      passed(known) == None
      && list.any(occurrence.reviews(known), fn(review) {
        case review.verdict {
          Reject(_) -> True
          Approve | Correct(..) -> False
        }
      })
    _ -> False
  }
}

/// The output people let through, by the rule `tally` states.
fn passed(known: Occurrence(o)) -> Option(o) {
  case known.status {
    occurrence.Accepted(..)
    | occurrence.Held(..)
    | occurrence.Released(..)
    | occurrence.Refused(_) -> let_through(known)
    occurrence.Recommended(_)
    | occurrence.Awaiting(_)
    | occurrence.WaitingForReturns
    | occurrence.Rejected(..)
    | occurrence.Expired(_)
    | occurrence.Withdrawn(_) -> None
  }
}

/// What the people who judged an accepted occurrence let through, or
/// `None` when nobody judged it or the last word was a rejection.
///
/// Two things are tracked apart: whether a person judged, and the output
/// that stood when they did. The output that stands is not only what
/// people made it: an item policy leaves out the items it pre-denied, and
/// a delegate's return changes the list. So an approval lets through the
/// output that stood, never the recommended one by default, and an
/// approval of a list a policy changed is not agreement with the model.
fn let_through(known: Occurrence(o)) -> Option(o) {
  // The output the verdicts accepted, whoever changed it on the way.
  let standing = occurrence.standing(known).0
  // A person's own act is itself a human judgment of the output.
  let own = case known.recommendation.by {
    Person(_) -> Some(known.recommendation.output)
    _ -> None
  }
  let accepted =
    list.fold(occurrence.verdicts(known), own, fn(_, given) {
      case given.verdict {
        Approve | Correct(..) -> Some(standing)
        Reject(_) -> None
      }
    })
  // Each review judges the output the last one left (`occurrence.reviewed`).
  let #(judged, _) =
    list.fold(
      occurrence.reviews(known),
      #(accepted, standing),
      fn(state, given) {
        let #(_, current) = state
        case given.verdict {
          Approve -> #(Some(current), current)
          Correct(output:, ..) -> #(Some(output), output)
          Reject(_) -> #(None, current)
        }
      },
    )
  judged
}

fn score(
  tally: Tally,
  known: Occurrence(o),
  candidate: o,
  same: fn(o, o) -> Bool,
) -> Tally {
  let recommended = known.recommendation.output
  let tally = case passed(known) {
    Some(passed) ->
      Tally(
        ..tally,
        judged: tally.judged + 1,
        agreed: tally.agreed + count(same(candidate, passed)),
      )
    None -> Tally(..tally, rejected: tally.rejected + count(is_rejected(known)))
  }
  let final = occurrence.final(known) |> option.unwrap(recommended)
  list.fold(occurrence.assessments(known), tally, fn(tally, assessment) {
    case assessment.finding {
      Right ->
        Tally(
          ..tally,
          assessed: tally.assessed + 1,
          right: tally.right + count(same(candidate, final)),
        )
      Wrong(truth: Some(truth)) ->
        Tally(
          ..tally,
          assessed: tally.assessed + 1,
          right: tally.right + count(same(candidate, truth)),
        )
      // The truth is unknown: only repeating the wrong output can be scored.
      Wrong(truth: None) ->
        case same(candidate, final) {
          True -> Tally(..tally, assessed: tally.assessed + 1)
          False -> tally
        }
    }
  })
}

fn count(holds: Bool) -> Int {
  case holds {
    True -> 1
    False -> 0
  }
}
