//// The in-memory store passes the storage port's conformance suite, and
//// the suite catches a broken adapter for every clause it claims to check.

import decisions
import decisions/conformance.{type Adapter}
import decisions/memory.{type Memory, type Tx}
import decisions/store.{Conflict, Stored}
import decisions/vocabulary
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/world

/// A change to the adapter over a fresh store, which it may also read and
/// write outside the port.
type Change =
  fn(Memory, Adapter(Tx)) -> Adapter(Tx)

fn fresh(change: Change) {
  fn() {
    let db = memory.new()
    memory.set_clock(db, world.t0())
    Ok(change(db, world.adapter(db)))
  }
}

fn failed(change: Change) -> List(String) {
  case conformance.run(fresh(change)) {
    Ok(Nil) -> []
    Error(unmet) ->
      list.map(unmet, fn(one) {
        case one {
          conformance.CheckFailed(check:, ..) -> check
          conformance.SetupFailed(reason:) -> reason
        }
      })
  }
}

fn port(change: fn(store.Port(Tx)) -> store.Port(Tx)) -> Change {
  on_store(fn(_, p) { change(p) })
}

fn on_store(change: fn(Memory, store.Port(Tx)) -> store.Port(Tx)) -> Change {
  fn(db, adapter: Adapter(Tx)) {
    conformance.Adapter(..adapter, port: change(db, adapter.port))
  }
}

/// An adapter whose transaction commits what its body wrote whatever the
/// body returned.
fn never_rolls_back(_db: Memory, adapter: Adapter(Tx)) -> Adapter(Tx) {
  conformance.Adapter(..adapter, transaction: fn(body) {
    let ran =
      adapter.transaction(fn(tx) {
        case body(tx) {
          Ok(text) -> Ok("ok:" <> text)
          Error(reason) -> Ok("error:" <> reason)
        }
      })
    case ran {
      Ok("ok:" <> text) -> Ok(text)
      Ok("error:" <> reason) -> Error(reason)
      other -> other
    }
  })
}

pub fn the_memory_store_conforms_test() {
  assert failed(fn(_, adapter) { adapter }) == []
}

/// The suite assumes nothing about the clock between two reads: an
/// adapter whose clock advances on every read passes.
pub fn a_clock_that_moves_on_every_read_passes_test() {
  assert failed(
      on_store(fn(db, p) {
        store.Port(..p, now: fn(_) {
          memory.set_clock(
            db,
            timestamp.add(memory.now(db), duration.milliseconds(7)),
          )
          Ok(memory.now(db))
        })
      }),
    )
    == []
}

/// For every clause, an adapter broken in that clause alone fails the
/// check that names it.
pub fn each_check_catches_its_broken_adapter_test() {
  let fake = Stored(seq: 1, at: world.t0(), kind: "recommended", event: "{}")
  let lenient =
    port(fn(p) {
      store.Port(..p, append: fn(tx, id, head, entries) {
        case p.append(tx, id, head, entries) {
          Error(Conflict(_)) -> Ok(Nil)
          other -> other
        }
      })
    })
  let no_savepoint =
    port(fn(p) {
      store.Port(..p, savepoint: fn(_) {
        Ok(store.Savepoint(undo: fn() { Ok(Nil) }, release: fn() { Ok(Nil) }))
      })
    })
  let broken = [
    #(
      "an absent id loads empty",
      port(fn(p) {
        store.Port(..p, load: fn(tx, id) {
          case p.load(tx, id) {
            Ok([]) -> Ok([fake])
            other -> other
          }
        })
      }),
    ),
    #("an absent id takes its first entry once", lenient),
    #(
      "entries come back in order and unchanged",
      port(fn(p) {
        store.Port(..p, load: fn(tx, id) {
          case p.load(tx, id) {
            Ok(entries) -> Ok(list.reverse(entries))
            other -> other
          }
        })
      }),
    ),
    #("a repeated sequence number is refused", lenient),
    #("a gap in sequence numbers is refused", lenient),
    #("a second release is refused", lenient),
    #("a rolled-back transaction leaves nothing", never_rolls_back),
    #("a savepoint rolls back alone", no_savepoint),
    #(
      "a savepoint keeps what succeeded",
      port(fn(p) {
        // Everything the body wrote is undone, whatever it returned.
        store.Port(..p, savepoint: fn(tx) {
          use mark <- result.map(p.savepoint(tx))
          store.Savepoint(..mark, release: mark.undo)
        })
      }),
    ),
    #("a savepoint whose body raises rolls back alone", no_savepoint),
    #(
      "a savepoint inside a rolled-back transaction leaves nothing",
      never_rolls_back,
    ),
    #(
      "the head comes back as written",
      port(fn(p) {
        store.Port(..p, append: fn(tx, id, head, entries) {
          p.append(tx, id, store.Head(..head, approved: []), entries)
        })
      }),
    ),
    #(
      "a pending head keeps its due time and its wake-up",
      port(fn(p) {
        store.Port(..p, append: fn(tx, id, head: store.Head, entries) {
          // An adapter that keeps a due time only for an occurrence.
          let head = case head.status {
            store.Pending -> store.Head(..head, due: option.None)
            _ -> head
          }
          p.append(tx, id, head, entries)
        })
      }),
    ),
    #(
      "waiting filters by point, subject and status, in id order",
      on_store(fn(db, p) {
        store.Port(..p, waiting: fn(_, point, subject) {
          memory.heads(db)
          |> list.filter(fn(pair) {
            { pair.1 }.point == point
            && { pair.1 }.subject == subject
            && { pair.1 }.status != store.Released
          })
          |> list.map(fn(pair) { decisions.key_to_string(pair.0) })
          |> list.sort(string.compare)
          |> Ok
        })
      }),
    ),
    #(
      "wake-ups are replaced and cancelled",
      port(fn(p) {
        store.Port(..p, schedule: fn(tx, point, id, at) {
          case at {
            [] -> Ok(Nil)
            _ -> p.schedule(tx, point, id, at)
          }
        })
      }),
    ),
    #(
      "settlement notices are admitted in order",
      port(fn(p) { store.Port(..p, settled: fn(_, _, _) { Ok(Nil) }) }),
    ),
    #(
      "new ids are unique",
      port(fn(p) { store.Port(..p, new_id: fn(_) { "occ-1" }) }),
    ),
    #(
      "a desk keeps every invariant over the adapter",
      port(fn(p) {
        store.Port(..p, settled: fn(tx, point, id) {
          let _ = p.settled(tx, point, id)
          p.settled(tx, point, id)
        })
      }),
    ),
    #(
      "a recommendation comes back from the store as it was returned",
      // Drops the reads of the cascade stages that abstained.
      port(fn(p) {
        store.Port(..p, append: fn(tx, id, head, entries) {
          p.append(
            tx,
            id,
            head,
            list.map(entries, fn(stored) {
              Stored(
                ..stored,
                event: string.replace(
                  stored.event,
                  "\"abstained\":[{\"reads\":[{",
                  "\"abstained\":[{\"reads\":[],\"dropped\":[{",
                ),
              )
            }),
          )
        })
      }),
    ),
    #("a refused release leaves nothing behind", no_savepoint),
    #(
      "a wake-up that is early says when to come back",
      port(fn(p) { store.Port(..p, schedule: fn(_, _, _, _) { Ok(Nil) }) }),
    ),
    #(
      "a desk schedules its deadline and policy steps and cancels them",
      port(fn(p) {
        store.Port(..p, schedule: fn(tx, point, id, at) {
          p.schedule(tx, point, id, list.take(at, 1))
        })
      }),
    ),
    #(
      "a subject lock stores nothing and orders two admissions",
      port(fn(p) {
        // Loading an id with no entry creates a row for it.
        store.Port(..p, load: fn(tx, id) {
          case p.load(tx, id) {
            Ok([]) ->
              case
                string.starts_with(
                  decisions.key_to_string(id),
                  decisions.subject_lock_prefix,
                )
              {
                True -> {
                  let assert Ok(Nil) =
                    p.append(
                      tx,
                      id,
                      store.Head(
                        point: "",
                        subject: vocabulary.Subject("", ""),
                        status: store.Pending,
                        awaiting: [],
                        due: option.None,
                        arrived: world.t0(),
                        approved: [],
                        may_not_decide: [],
                        review_pending: False,
                        failures: None,
                      ),
                      [fake],
                    )
                  Ok([])
                }
                False -> Ok([])
              }
            other -> other
          }
        })
      }),
    ),
  ]
  // Every check has a broken adapter here.
  assert list.sort(list.map(broken, fn(pair) { pair.0 }), string.compare)
    == list.sort(conformance.names(), string.compare)
  list.each(broken, fn(pair) {
    let #(check, change) = pair
    let failing = failed(change)
    case list.contains(failing, check) {
      True -> Nil
      False ->
        panic as {
          "the check \""
          <> check
          <> "\" passed a broken adapter; failing: "
          <> string.inspect(failing)
        }
    }
  })
}

/// A store must give back how a record ended, its failed attempts and the
/// last one's cause as written: an adapter that drops any of them fails
/// the head check.
pub fn an_adapter_that_drops_how_a_record_ended_fails_the_head_check_test() {
  let dropping = [
    fn(head: store.Head) {
      case head.status {
        store.Expired(_) -> store.Head(..head, status: store.Rejected)
        _ -> head
      }
    },
    fn(head: store.Head) { store.Head(..head, failures: None) },
    fn(head: store.Head) {
      store.Head(
        ..head,
        failures: option.then(head.failures, fn(failures) {
          store.failures(
            count: store.failure_count(failures) + 1,
            last: store.last_failure(failures),
          )
          |> option.from_result
        }),
      )
    },
  ]
  list.each(dropping, fn(drop) {
    let failing =
      failed(
        port(fn(p) {
          store.Port(..p, append: fn(tx, id, head, entries) {
            p.append(tx, id, drop(head), entries)
          })
        }),
      )
    assert list.contains(failing, "the head comes back as written")
  })
}
