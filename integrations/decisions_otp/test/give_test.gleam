//// `give` over the in-memory store of this package. Each host's transaction
//// commits something beside the answer, so what is gone was undone by `give`.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/entry
import decisions/occurrence
import decisions/store as port_types
import decisions/testing
import decisions/vocabulary.{Approve, Person, Refuse, Validator}
import decisions_otp/store.{type Store, type Tx}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import support/lab

@external(erlang, "decisions_rescue_ffi", "rescue")
fn rescue(body: fn() -> a) -> Result(a, String)

fn desk(
  name: String,
  port: port_types.Port(Tx),
  tool: fn(Tx) -> Result(Nil, vocabulary.Stop),
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    lab.point(name, None),
    drives: fn(_) {
      Gated(name:, guard: fn(_, _) { Ok([]) }, execute: fn(tx, _) {
        store.add(tx, "effects", "written")
        tool(tx)
      })
    },
    under: fn(_) { Ok(lab.asking("finance")) },
    over: port,
  )
}

fn works(name: String) {
  desk(name, store.port(), fn(_) { Ok(Nil) })
}

fn refuses(name: String) {
  desk(name, store.port(), fn(_) { Error(Refuse("no")) })
}

fn ticketed(s: Store, name: String, id: String) -> decisions.Ticket {
  let desk = works(name)
  let assert Ok(ticket) =
    store.transaction(s, fn(tx) {
      use _ <- result.try(lab.recommend(
        desk,
        tx,
        id,
        about: lab.clinica,
        output: "a",
        by: Person("ana"),
        score: 1.0,
      ))
      decisions.open(
        desk,
        tx,
        occurrence: lab.key_of(id),
        by: lab.bia,
        latest: fn(ref) { ref.revision },
      )
      |> result.map(decisions.ticket)
    })
  ticket
}

/// Give an approval, with a row of the host's, in the transaction `tx`.
fn give(desk, tx, ticket) {
  decisions.give(
    desk,
    in: fn(body) { body(tx) },
    lift: fn(e) { e },
    act: fn(tx) {
      store.add(tx, "rows", "mine")
      use card <- result.map(decisions.resume(desk, tx, ticket, by: lab.bia))
      decisions.with_verdict(card, Approve)
    },
  )
}

/// In a transaction that commits whatever became of it.
fn beside(s: Store, body: fn(Tx) -> a) -> a {
  use tx <- lab.within(s)
  store.add(tx, "beside", "x")
  body(tx)
}

fn count(s: Store, table: String) -> Int {
  lab.within(s, store.count(_, table))
}

fn refusals(s: Store, name: String, id: String) -> Int {
  let assert Ok(known) =
    store.transaction(s, decisions.read(
      works(name),
      _,
      occurrence: lab.key_of(id),
    ))
  list.count(known.entries, fn(e) { entry.kind(e.event) == "verdict_refused" })
}

/// A refusal is on the record once, also when it is given again, and what
/// the host and the tool wrote is gone. The same ticket then releases, and a
/// repeat writes nothing twice.
pub fn a_refusal_is_recorded_and_undone_test() {
  let s = lab.start()
  let ticket = ticketed(s, "give", "one")
  let refused = fn() { beside(s, give(refuses("give"), _, ticket)) }
  let assert Error(decisions.ToolRefused(..)) = refused()
  let assert Error(decisions.ToolRefused(..)) = refused()
  assert refusals(s, "give", "one") == 1
  assert #(count(s, "rows"), count(s, "effects"), count(s, "beside"))
    == #(0, 0, 2)
  let released = fn() { beside(s, give(works("give"), _, ticket)) }
  let assert Ok(first) = released()
  let assert occurrence.Released(..) = first.status
  let assert Ok(_) = released()
  assert #(count(s, "rows"), count(s, "effects")) == #(1, 1)
}

/// Three verdicts in one transaction, the second refused.
pub fn a_batch_that_goes_on_keeps_the_others_test() {
  let s = lab.start()
  let tickets = list.map(["a", "b", "c"], ticketed(s, "batch", _))
  let assert [works, refuses, _] as desks = [
    works("batch"),
    refuses("batch"),
    works("batch"),
  ]
  let assert [Ok(_), Error(decisions.ToolRefused(..)), Ok(_)] =
    beside(s, fn(tx) {
      list.map2(desks, tickets, fn(desk, ticket) { give(desk, tx, ticket) })
    })
  assert #(count(s, "rows"), count(s, "effects")) == #(2, 2)
  assert refusals(s, "batch", "b") == 1
  // `try_map` leaves nothing, the refusal included.
  let more = list.map(["d", "e"], ticketed(s, "batch", _))
  let assert Error(decisions.ToolRefused(..)) =
    store.transaction(s, fn(tx) {
      list.try_map(list.zip([works, refuses], more), fn(one) {
        give(one.0, tx, one.1)
      })
    })
  assert #(count(s, "rows"), count(s, "effects")) == #(2, 2)
  assert refusals(s, "batch", "e") == 0
}

/// A failure after the verdict was appended, and a raise in the tool: no
/// half verdict stays.
pub fn an_error_or_a_raise_leaves_nothing_test() {
  let s = lab.start()
  let ticket = ticketed(s, "late", "one")
  let real = store.port()
  let late =
    desk(
      "late",
      port_types.Port(..real, settled: fn(_, _, _) {
        Error(port_types.Contended("the notice"))
      }),
      fn(_) { Ok(Nil) },
    )
  let raises = desk("late", real, fn(_) { panic as "the tool raised" })
  let assert Error(decisions.StoreFailed(_)) = beside(s, give(late, _, ticket))
  let assert Error(_) =
    beside(s, fn(tx) { rescue(fn() { give(raises, tx, ticket) }) })
  assert #(count(s, "rows"), count(s, "effects"), count(s, "beside"))
    == #(0, 0, 2)
  assert refusals(s, "late", "one") == 0
  let assert Ok(_) = beside(s, give(works("late"), _, ticket))
}

/// The refusal cannot be written: the caller hears a store failure, nothing
/// of the answer stays, and what the host wrote beside it does.
pub fn a_refusal_that_cannot_be_written_test() {
  let s = lab.start()
  let ticket = ticketed(s, "blocked", "one")
  let real = store.port()
  let blocked =
    desk(
      "blocked",
      port_types.Port(..real, append: fn(tx, key, head, entries) {
        case
          list.any(entries, fn(one: port_types.Stored) {
            one.kind == "verdict_refused"
          })
        {
          True -> Error(port_types.Contended("the record"))
          False -> real.append(tx, key, head, entries)
        }
      }),
      fn(_) { Error(Refuse("no")) },
    )
  let assert Error(decisions.StoreFailed(port_types.Contended(_))) =
    beside(s, give(blocked, _, ticket))
  assert #(count(s, "rows"), count(s, "beside")) == #(0, 1)
  assert refusals(s, "blocked", "one") == 0
}

/// Work of the host's that follows a refusal commits with it, or both go.
pub fn the_host_follows_a_refusal_in_the_same_commit_test() {
  let s = lab.start()
  let ticket = ticketed(s, "follow", "one")
  let desk = refuses("follow")
  let following = fn(follow) {
    decisions.give(
      desk,
      in: fn(body) {
        use tx <- store.transaction(s)
        use answered <- result.try(body(tx))
        use Nil <- result.map(case decisions.turned_down(answered) {
          Some(_) -> follow(tx)
          None -> Ok(Nil)
        })
        answered
      },
      lift: fn(e) { e },
      act: fn(tx) {
        use card <- result.map(decisions.resume(desk, tx, ticket, by: lab.bia))
        decisions.with_verdict(card, Approve)
      },
    )
  }
  let assert Error(decisions.StoreFailed(_)) =
    following(fn(_) { Error(decisions.StoreFailed(port_types.Contended("x"))) })
  assert refusals(s, "follow", "one") == 0
  let assert Error(decisions.ToolRefused(..)) =
    following(fn(tx) { Ok(store.add(tx, "claims", "released")) })
  assert #(refusals(s, "follow", "one"), count(s, "claims")) == #(1, 1)
}

/// A card opened in `act` is undone with it, and its showing is recorded
/// again with the refusal.
pub fn a_card_opened_in_the_act_stays_shown_after_a_refusal_test() {
  let s = lab.start()
  let _ = ticketed(s, "shown", "one")
  let desk = refuses("shown")
  let key = lab.key_of("one")
  let rui = Validator("rui", ["finance"])
  let assert Error(decisions.ToolRefused(..)) =
    decisions.give(
      desk,
      in: store.transaction(s, _),
      lift: fn(e) { e },
      act: fn(tx) {
        decisions.open(desk, tx, occurrence: key, by: rui, latest: fn(ref) {
          ref.revision
        })
        |> result.map(decisions.with_verdict(_, Approve))
      },
    )
  let assert Ok(known) =
    store.transaction(s, decisions.read(desk, _, occurrence: key))
  let assert [
    entry.Entry(event: entry.VerdictRefused(seen:, by:, ..), ..),
    entry.Entry(seq: shown, event: entry.Opened(by: shown_to, ..), ..),
    ..
  ] = list.reverse(known.entries)
  assert #(seen, by) == #(shown, shown_to)
  let assert Ok(_) =
    lab.within(
      s,
      testing.check(_, store.inspection(), [
        testing.audit_record(desk),
      ]),
    )
}
