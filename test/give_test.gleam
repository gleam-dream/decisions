//// A verdict given through `give`: what the host writes, the verdict and
//// its refusal are one act.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/entry
import decisions/internal/rescue
import decisions/memory.{type Tx}
import decisions/occurrence
import decisions/policy
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  type Subject, Approve, Manifest, Reason, Recommendation, Reject, RuleFired,
  Rules, Trigger,
}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import support/classify
import support/policies
import support/proposing
import support/world.{type World}

fn desk_over(port: store.Port(Tx)) -> Desk(String, Ordinary, Tx) {
  desk_under(classify.point(), classify.always_ask(), port)
}

fn desk_under(point, policy, port) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(..classify.store_class(), guard: fn(tx, subject: Subject) {
        case memory.get(tx, "closed:" <> subject.id) {
          Ok(_) -> Error(vocabulary.Refuse("the books are closed"))
          Error(Nil) -> Ok([])
        }
      })
    },
    under: fn(_) { Ok(policy) },
    over: port,
  )
}

fn desk() {
  desk_over(memory.port())
}

/// `n` classifications wait, number 77 about a company whose books close.
fn waiting(w: World, n: Int) -> List(decisions.Key) {
  waiting_at(desk(), w, n)
}

fn waiting_at(desk, w: World, n: Int) -> List(decisions.Key) {
  let assert Ok(ids) =
    world.in_tx(w, fn(tx) {
      list.try_map(world.numbers(1, n), fn(n) {
        proposing.recommend(
          desk,
          tx,
          proposing.proposal(
            trigger: Trigger(kind: "transaction", id: int.to_string(n)),
            about: case n {
              77 -> world.clinica_y
              _ -> world.clinica
            },
            context: Manifest(refs: [], renderer: "classify-1"),
            recommending: Recommendation(
              output: "supplier",
              by: Rules("fee-rules", "v1"),
              explanation: RuleFired("n/a"),
              signals: [],
              reads: vocabulary.no_reads,
            ),
          ),
        )
        |> result.map(fn(o) { o.id })
      })
    })
  ids
}

/// The host writes a row beside the verdict it gives.
fn act(desk, id, verdict) {
  fn(tx) {
    world.push(tx, "rows", decisions.key_to_string(id))
    use card <- result.map(
      decisions.open(desk, tx, occurrence: id, by: world.caio, latest: fn(ref) {
        ref.revision
      }),
    )
    decisions.with_verdict(card, verdict)
  }
}

fn give(desk, run, id, verdict) {
  decisions.give(desk, in: run, lift: fn(e) { e }, act: act(desk, id, verdict))
}

/// The transaction of a host that commits whatever became of the answer,
/// beside a row of its own.
fn beside(w: World) {
  fn(body) {
    let assert Ok(answered) =
      world.in_tx(w, fn(tx) {
        world.push(tx, "beside", "x")
        Ok(body(tx))
      })
    answered
  }
}

fn close(w: World, company: String) {
  world.commit(w.db, memory.put(_, "closed:" <> company, "yes"))
}

fn refusals(w: World, id) -> Int {
  world.read(w, desk(), id).entries
  |> list.count(fn(one) { entry.kind(one.event) == "verdict_refused" })
}

pub fn a_refusal_is_an_error_on_the_record_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  close(w, "clinica-x")
  let assert Error(decisions.ToolRefused(..)) =
    give(desk(), world.in_tx(w, _), id, Approve)
  assert world.all(w.db, "rows") == []
  assert refusals(w, id) == 1
}

/// `try_map` in one transaction: the refusal is an error, so none stays.
pub fn a_batch_in_one_transaction_commits_nothing_test() {
  let w = world.new()
  let ids = waiting(w, 200)
  close(w, "clinica-y")
  let assert Error(decisions.ToolRefused(..)) =
    world.in_tx(w, fn(tx) {
      list.try_map(ids, give(desk(), fn(body) { body(tx) }, _, Approve))
    })
  assert classify.classes(w) == []
  assert world.all(w.db, "rows") == []
  assert list.length(memory.queue(w.db, "finance")) == 200
  assert list.all(ids, fn(id) { refusals(w, id) == 0 })
}

/// A host that goes on after an error keeps the others, and the refusal.
pub fn a_batch_that_goes_on_keeps_the_others_test() {
  let w = world.new()
  let ids = waiting(w, 200)
  close(w, "clinica-y")
  let assert Ok(outcomes) =
    world.in_tx(w, fn(tx) {
      Ok(list.map(ids, give(desk(), fn(body) { body(tx) }, _, Approve)))
    })
  assert list.count(outcomes, result.is_ok) == 199
  assert list.length(world.all(w.db, "rows")) == 199
  assert list.map(ids, refusals(w, _)) |> int.sum == 1
}

/// Every other error undoes the act too, also one that comes after the
/// verdict was appended, in a transaction that goes on.
pub fn an_error_after_the_append_leaves_no_half_verdict_test() {
  let w = world.new()
  let assert [id, other] = waiting(w, 2)
  let real = memory.port()
  let failing =
    desk_over(
      store.Port(..real, settled: fn(_, _, _) {
        Error(store.Contended("the notice"))
      }),
    )
  let assert Ok(_) =
    world.in_tx(w, fn(tx) {
      let in = fn(body) { body(tx) }
      let assert Error(decisions.StoreFailed(_)) =
        give(failing, in, id, Approve)
      give(desk(), in, other, Approve)
    })
  assert world.all(w.db, "rows") == [decisions.key_to_string(other)]
  let left = world.read(w, desk(), id)
  assert occurrence.verdicts(left) == []
  let assert Ok(_) = give(desk(), world.in_tx(w, _), id, Approve)
}

/// The host's own error is its own type, and leaves nothing.
pub fn a_host_fails_with_its_own_error_test() {
  let w = world.new()
  let outcome =
    decisions.give(desk(), in: beside(w), lift: Error, act: fn(tx) {
      world.push(tx, "rows", "x")
      Error(Ok("no lock"))
    })
  assert outcome == Error(Ok("no lock"))
  assert world.all(w.db, "rows") == []
  assert world.all(w.db, "beside") == ["x"]
}

/// The same verdict on the same showing again: `Ok`, and the host's rows
/// are not written twice.
pub fn a_repeated_verdict_writes_the_rows_once_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  let assert Ok(card) =
    world.in_tx(w, fn(tx) {
      decisions.open(desk(), tx, occurrence: id, by: world.caio, latest: fn(r) {
        r.revision
      })
    })
  let ticket = decisions.ticket(card)
  let once = fn() {
    decisions.give(
      desk(),
      in: world.in_tx(w, _),
      lift: fn(e) { e },
      act: fn(tx) {
        world.push(tx, "rows", "x")
        use card <- result.map(decisions.resume(
          desk(),
          tx,
          ticket,
          by: world.caio,
        ))
        decisions.with_verdict(card, Approve)
      },
    )
  }
  let assert Ok(first) = once()
  let assert Ok(again) = once()
  assert first == again
  assert world.all(w.db, "rows") == ["x"]
}

/// The moderation desk: the refusal, the withdrawal of the card and the
/// release of the claim are one commit, and all go when that work fails.
pub fn the_host_follows_a_refusal_in_the_same_commit_test() {
  let following = fn(w, follow) {
    give(
      desk(),
      fn(body) {
        world.in_tx(w, fn(tx) {
          use given <- result.try(body(tx))
          use Nil <- result.map(case decisions.turned_down(given) {
            Some(_) -> follow(tx)
            None -> Ok(Nil)
          })
          given
        })
      },
      _,
      Approve,
    )
  }
  let w = world.new()
  let assert [id] = waiting(w, 1)
  close(w, "clinica-x")
  let assert Error(decisions.StoreFailed(_)) =
    following(w, fn(_) { Error(decisions.StoreFailed(store.Contended("x"))) })(
      id,
    )
  assert refusals(w, id) == 0
  let assert Error(decisions.ToolRefused(..)) =
    following(w, fn(tx) { Ok(world.push(tx, "claims", "released")) })(id)
  assert refusals(w, id) == 1
  assert world.all(w.db, "claims") == ["released"]
}

/// A rejection is taken, though nothing is released.
pub fn a_rejection_is_taken_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  close(w, "clinica-x")
  let assert Ok(rejected) =
    give(
      desk(),
      world.in_tx(w, _),
      id,
      Reject(Reason(category: "wrong", note: None)),
    )
  let assert occurrence.Rejected(..) = rejected.status
  assert list.length(world.all(w.db, "rows")) == 1
}

/// Writing the refusal fails: nothing stays, and it can be tried again.
pub fn a_refusal_that_cannot_be_recorded_leaves_nothing_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  close(w, "clinica-x")
  let real = memory.port()
  let failing =
    desk_over(
      store.Port(..real, append: fn(tx, key, head, entries) {
        case
          list.any(entries, fn(one: store.Stored) {
            one.kind == "verdict_refused"
          })
        {
          // The store wrote, and fails after it.
          True -> {
            use Nil <- result.try(real.append(tx, key, head, entries))
            Error(store.Contended("the record"))
          }
          False -> real.append(tx, key, head, entries)
        }
      }),
    )
  let assert Error(decisions.StoreFailed(store.Contended(_))) =
    give(failing, beside(w), id, Approve)
  assert world.all(w.db, "rows") == []
  assert world.all(w.db, "beside") == ["x"]
  assert refusals(w, id) == 0
  let assert Error(decisions.ToolRefused(..)) =
    give(desk(), world.in_tx(w, _), id, Approve)
  assert refusals(w, id) == 1
}

/// `act` raises in a host that catches it and goes on: nothing of the act
/// stays, and the host's own row does.
pub fn an_act_that_raises_leaves_nothing_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  let assert Ok(Error(_)) =
    world.in_tx(w, fn(tx) {
      world.push(tx, "beside", "x")
      let raised = fn() {
        decisions.give(
          desk(),
          in: fn(body) { body(tx) },
          lift: fn(e) { e },
          act: fn(tx) {
            let assert Ok(_) = act(desk(), id, Approve)(tx)
            panic as "the host raised"
          },
        )
      }
      Ok(rescue.rescue(raised))
    })
  assert world.all(w.db, "rows") == []
  assert world.all(w.db, "beside") == ["x"]
  let assert Ok(_) = give(desk(), world.in_tx(w, _), id, Approve)
}

/// The first of two approvals is taken and releases nothing: the host's
/// rows stay. The second releases.
pub fn the_first_of_two_approvals_is_taken_test() {
  let w = world.new()
  let two =
    desk_under(
      classify.point(),
      policies.checked(
        version: 1,
        rules: [],
        otherwise: policy.Several(2, policy.AnyoneHolding("finance")),
      ),
      memory.port(),
    )
  let assert [id] = waiting_at(two, w, 1)
  let assert Ok(first) = give(two, world.in_tx(w, _), id, Approve)
  let assert occurrence.Awaiting(_) = first.status
  assert list.length(world.all(w.db, "rows")) == 1
  assert classify.classes(w) == []
  let assert Ok(second) =
    decisions.give(two, in: world.in_tx(w, _), lift: fn(e) { e }, act: fn(tx) {
      use card <- result.map(
        decisions.open(two, tx, occurrence: id, by: world.bia, latest: fn(ref) {
          ref.revision
        }),
      )
      decisions.with_verdict(card, Approve)
    })
  let assert occurrence.Released(..) = second.status
}

/// An approval that starts a hold is taken: the host's rows stay, before
/// any tool ran. The tool refuses when the hold ends, and they still stay.
pub fn an_approval_that_starts_a_hold_is_taken_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  let held =
    desk_under(
      classify.point() |> decisions.with_hold(duration.minutes(5)),
      classify.always_ask(),
      memory.port(),
    )
  let assert Ok(taken) = give(held, world.in_tx(w, _), id, Approve)
  let assert occurrence.Held(..) = taken.status
  close(w, "clinica-x")
  world.at(w, duration.minutes(6))
  let _ = world.deliver_due(w, [decisions.waker(held)])
  assert classify.classes(w) == []
  assert list.length(world.all(w.db, "rows")) == 1
}

/// A verdict given inside the act of another. When the outer one ends in the
/// inner refusal, the refusal goes with everything else. When it goes on,
/// both are on the record.
pub fn a_verdict_inside_an_act_test() {
  let w = world.new()
  let assert [outer, inner] = waiting(w, 2)
  // Only the inner one is refused.
  let refusing =
    decisions.desk(
      classify.point(),
      drives: fn(_) {
        Gated(..classify.store_class(), guard: fn(_, _) {
          Error(vocabulary.Refuse("no"))
        })
      },
      under: fn(_) { Ok(classify.always_ask()) },
      over: memory.port(),
    )
  let nested = fn(then) {
    decisions.give(desk(), in: beside(w), lift: fn(e) { e }, act: fn(tx) {
      let ran = give(refusing, fn(body) { body(tx) }, inner, Approve)
      use Nil <- result.try(then(ran))
      act(desk(), outer, Approve)(tx)
    })
  }
  let assert Error(decisions.ToolRefused(..)) =
    nested(fn(ran) { result.replace(ran, Nil) })
  assert #(refusals(w, inner), refusals(w, outer)) == #(0, 0)
  assert world.all(w.db, "rows") == []
  let assert Ok(_) = nested(fn(_) { Ok(Nil) })
  assert #(refusals(w, inner), refusals(w, outer)) == #(1, 0)
  assert world.all(w.db, "rows") == [decisions.key_to_string(outer)]
}

/// A card opened in `act` is undone with it. The refusal is recorded with
/// that showing again, so its ticket resumes, and the record is one the
/// invariants accept.
pub fn a_card_opened_in_the_act_stays_shown_after_a_refusal_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  close(w, "clinica-x")
  let give_there = fn() {
    decisions.give(
      desk(),
      in: world.in_tx(w, _),
      lift: fn(e) { e },
      act: fn(tx) {
        use card <- result.map(
          decisions.open(
            desk(),
            tx,
            occurrence: id,
            by: world.caio,
            latest: fn(_) { "newer" },
          ),
        )
        decisions.with_verdict(card, Approve)
      },
    )
  }
  let assert Error(decisions.ToolRefused(..)) = give_there()
  let known = world.read(w, desk(), id)
  let assert [
    entry.Entry(seq: seen, event: entry.Opened(..), ..),
    entry.Entry(event: entry.VerdictRefused(seen: on, ..), ..),
  ] = list.drop(known.entries, list.length(known.entries) - 2)
  assert on == seen
  let assert Ok(_) =
    world.in_tx(w, decisions.resume(
      desk(),
      _,
      decisions.Ticket(occurrence: id, seen:),
      by: world.caio,
    ))
  world.invariants_hold(w, [testing.audit_record(desk())])
}

/// Someone else corrects the output after the undo gave the record's lock
/// back. The refusal of a card that was opened in `act` is then not put on a
/// record its holder never saw: it is an error, and can be given again.
pub fn a_record_changed_after_the_undo_takes_no_showing_test() {
  let w = world.new()
  let assert [id] = waiting(w, 1)
  close(w, "clinica-x")
  let real = memory.port()
  let between =
    desk_over(
      store.Port(..real, savepoint: fn(tx) {
        use mark <- result.map(real.savepoint(tx))
        store.Savepoint(..mark, undo: fn() {
          use Nil <- result.try(mark.undo())
          let assert Ok(_) =
            decisions.open(
              desk(),
              tx,
              occurrence: id,
              by: world.bia,
              latest: fn(ref) { ref.revision },
            )
          Ok(Nil)
        })
      }),
    )
  let assert Ok(Error(decisions.StoreFailed(store.Contended(_)))) =
    world.in_tx(w, fn(tx) {
      Ok(give(between, fn(body) { body(tx) }, id, Approve))
    })
  assert refusals(w, id) == 0
  let assert Error(decisions.ToolRefused(..)) =
    give(desk(), world.in_tx(w, _), id, Approve)
  assert refusals(w, id) == 1
}

/// A record made in the act is undone with it, so there is nothing to put
/// the refusal on. Giving it again would end the same way, so the answer is
/// not a store failure, which says to try again.
pub fn a_record_made_in_the_act_has_no_place_for_a_refusal_test() {
  let w = world.new()
  close(w, "clinica-x")
  let answer =
    decisions.give(desk(), in: beside(w), lift: fn(e) { e }, act: fn(tx) {
      use made <- result.try(proposing.recommend(
        desk(),
        tx,
        proposing.proposal(
          trigger: Trigger(kind: "transaction", id: "1"),
          about: world.clinica,
          context: Manifest(refs: [], renderer: "classify-1"),
          recommending: Recommendation(
            output: "supplier",
            by: Rules("fee-rules", "v1"),
            explanation: RuleFired("n/a"),
            signals: [],
            reads: vocabulary.no_reads,
          ),
        ),
      ))
      act(desk(), made.id, Approve)(tx)
    })
  assert answer == Error(decisions.UnknownOccurrence)
  assert decisions.disposition(decisions.UnknownOccurrence) == decisions.Drop
  assert world.all(w.db, "rows") == []
  assert world.all(w.db, "beside") == ["x"]
}
