import decisions
import decisions/entry
import decisions/occurrence
import decisions/policy
import decisions/store
import decisions/vocabulary.{Approve}
import decisions_postgres
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kit
import pog
import support/policies

fn own_row(tx) {
  pog.query("INSERT INTO give_rows (note) VALUES ('mine')")
  |> pog.execute(decisions_postgres.connection(tx))
  |> result.replace(Nil)
  |> result.map_error(fn(e) { decisions.ToolUnsure(string.inspect(e)) })
}

/// Give a verdict three times on one ticket with a tool that acts as
/// `execute`; answers what the first two came to, then with the tool well.
fn giving(tag, execute, check: fn(kit.Env, Int, Int, _) -> Nil) {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let spec =
    kit.Spec(..kit.spec(tag), execute: fn(tx, released) {
      execute(env, tx, released)
    })
  let desk = kit.desk(store, spec)
  let _ =
    pog.query("CREATE TABLE IF NOT EXISTS give_rows (note text)")
    |> pog.execute(env.db)
  let _ =
    pog.query("CREATE TABLE IF NOT EXISTS give_beside (note text)")
    |> pog.execute(env.db)
  let _ = pog.query("DELETE FROM give_beside") |> pog.execute(env.db)
  let _ = pog.query("DELETE FROM give_rows") |> pog.execute(env.db)
  let bia = kit.finance("bia")
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(ticket) =
    kit.tx(env, fn(tx) {
      decisions.open(desk, tx, occurrence: waiting.id, by: bia, latest: fn(ref) {
        ref.revision
      })
      |> result.map(decisions.ticket)
    })
  // The host's transaction commits whatever became of the answer, beside a
  // row of its own, so what is gone afterwards was undone by `give`.
  let go_on = fn(body) {
    let ended =
      decisions_postgres.transaction(env.pool, fn(tx) {
        let assert Ok(_) =
          pog.query("INSERT INTO give_beside (note) VALUES ('beside')")
          |> pog.execute(decisions_postgres.connection(tx))
        Ok(kit.rescue(fn() { body(tx) }))
      })
    case ended {
      Ok(Ok(answered)) -> answered
      Ok(Error(raised)) -> panic as raised
      Error(refusal) -> Error(refusal)
    }
  }
  let beside = fn() {
    kit.scalar(env.db, "SELECT count(*) FROM give_beside", [], decode.int)
  }
  let give = fn(desk) {
    kit.rescue(fn() {
      decisions.give(desk, in: go_on, lift: fn(e) { e }, act: fn(tx) {
        use Nil <- result.try(own_row(tx))
        use card <- result.map(decisions.resume(desk, tx, ticket, by: bia))
        decisions.with_verdict(card, Approve)
      })
    })
  }
  let refusals = fn() {
    let assert Ok(known) =
      kit.tx(env, decisions.read(desk, _, occurrence: waiting.id))
    let assert occurrence.Awaiting(_) = known.status
    list.count(known.entries, fn(e) { entry.kind(e.event) == "verdict_refused" })
  }
  let first = give(desk)
  let once = refusals()
  let _ = give(desk)
  let twice = refusals()
  assert kit.effects_of(env.db, decisions.key_to_string(waiting.id)) == 0
  let assert Ok(pog.Returned(rows: [], ..)) =
    pog.query("SELECT 1 FROM give_rows") |> pog.execute(env.db)
  // Both transactions committed, unless the connection was lost.
  let lost = case first {
    Ok(Error(decisions.StoreFailed(store.Unavailable(..)))) -> True
    _ -> False
  }
  assert beside()
    == case lost {
      True -> 0
      False -> 2
    }
  check(env, once, twice, first)
  // The same ticket, with a tool that works.
  let well = kit.desk(store, kit.Spec(..spec, execute: kit.record_effect))
  let assert Ok(Ok(released)) = give(well)
  let assert occurrence.Released(..) = released.status
  assert kit.effects_of(env.db, decisions.key_to_string(waiting.id)) == 1
  kit.check(env, [well])
}

pub fn a_tool_refuses_test() {
  use _, once, twice, first <- giving("g_refuses", fn(_, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    Error(vocabulary.Refuse("the registry refuses"))
  })
  let assert Ok(Error(decisions.ToolRefused(..))) = first
  assert #(once, twice) == #(1, 1)
}

/// A statement of the tool's fails, which aborts the transaction up to the
/// savepoint, and the tool calls that a refusal.
pub fn a_tool_whose_statement_fails_refuses_test() {
  use _, once, twice, first <- giving("g_sql", fn(_, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    let assert Error(_) =
      pog.query("SELECT 1/0") |> pog.execute(decisions_postgres.connection(tx))
    Error(vocabulary.Refuse("a constraint says no"))
  })
  let assert Ok(Error(decisions.ToolRefused(..))) = first
  assert #(once, twice) == #(1, 1)
}

pub fn a_tool_cannot_tell_test() {
  use _, once, twice, first <- giving("g_unsure", fn(_, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    Error(vocabulary.Unsure("timeout"))
  })
  let assert Ok(Error(decisions.ToolUnsure(..))) = first
  assert #(once, twice) == #(0, 0)
}

pub fn a_tool_raises_test() {
  use _, once, twice, first <- giving("g_raises", fn(_, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    panic as "the tool raised"
  })
  let assert Error(_) = first
  assert #(once, twice) == #(0, 0)
}

/// The connection dies while the tool runs, and the tool, which cannot know,
/// answers a refusal.
pub fn the_connection_dies_inside_the_savepoint_test() {
  use _, once, twice, first <- giving("g_lost", fn(_, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    let _ =
      pog.query("SELECT pg_terminate_backend(pg_backend_pid())")
      |> pog.execute(decisions_postgres.connection(tx))
    Error(vocabulary.Refuse("the registry refuses"))
  })
  let assert Ok(Error(decisions.StoreFailed(store.Unavailable(..)))) = first
  assert #(once, twice) == #(0, 0)
}

/// The tool loses a deadlock and gets 40P01.
fn deadlocked(env: kit.Env, tx) -> pog.QueryError {
  let run = fn(text, on) { pog.query(text) |> pog.execute(on) }
  let _ =
    run(
      "CREATE TABLE IF NOT EXISTS give_locks (id int primary key, n int)",
      env.db,
    )
  let _ =
    run(
      "INSERT INTO give_locks VALUES (1,0),(2,0) ON CONFLICT DO NOTHING",
      env.db,
    )
  let mine = decisions_postgres.connection(tx)
  let assert Ok(_) = run("UPDATE give_locks SET n = n + 1 WHERE id = 1", mine)
  process.spawn_unlinked(fn() {
    decisions_postgres.transaction(env.pool, fn(other) {
      let other = decisions_postgres.connection(other)
      let _ = run("UPDATE give_locks SET n = n + 1 WHERE id = 2", other)
      let _ = run("UPDATE give_locks SET n = n + 1 WHERE id = 1", other)
      Ok(Nil)
    })
  })
  // The other one has looked for a deadlock by now, so this one finds it.
  process.sleep(1600)
  let assert Error(error) =
    run("UPDATE give_locks SET n = n + 1 WHERE id = 2", mine)
  let assert pog.PostgresqlError(code: "40P01", ..) = error
  error
}

pub fn a_tool_calls_a_deadlock_a_refusal_test() {
  use _, once, twice, first <- giving("g_dead", fn(env, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    Error(vocabulary.Refuse(string.inspect(deadlocked(env, tx))))
  })
  let assert Ok(Error(decisions.ToolRefused(..))) = first
  assert #(once, twice) == #(1, 1)
}

pub fn a_tool_calls_a_deadlock_contention_test() {
  use _, once, twice, first <- giving("g_cont", fn(env, tx, released) {
    use Nil <- result.try(kit.record_effect(tx, released))
    Error(vocabulary.Contended(string.inspect(deadlocked(env, tx))))
  })
  let assert Ok(Error(decisions.StoreFailed(store.Contended(..)))) = first
  assert #(once, twice) == #(0, 0)
}

/// 200 verdicts in one transaction, number 77 refused: `try_map` commits
/// nothing, and a host that goes on keeps the other 199 and the refusal.
pub fn a_batch_of_200_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("g_batch"), execute: fn(tx, released) {
      use Nil <- result.try(kit.record_effect(tx, released))
      case string.contains(decisions.output(released), "@bad@") {
        True -> Error(vocabulary.Refuse("no"))
        False -> Ok(Nil)
      }
    })
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let bia = kit.finance("bia")
  let ids =
    list.repeat(Nil, 200)
    |> list.index_map(fn(_, index) {
      let output = case index {
        76 -> "@bad"
        _ -> "@good"
      }
      let proposed = kit.proposal(spec.name <> output, kit.ana)
      let assert Ok(waiting) = kit.tx(env, kit.recommend(desk, _, proposed))
      waiting.id
    })
  let assert Ok(tickets) =
    kit.tx(env, fn(tx) {
      list.try_map(ids, fn(id) {
        decisions.open(desk, tx, occurrence: id, by: bia, latest: fn(ref) {
          ref.revision
        })
        |> result.map(decisions.ticket)
      })
    })
  let give = fn(tx, ticket) {
    decisions.give(
      desk,
      in: fn(body) { body(tx) },
      lift: fn(e) { e },
      act: fn(tx) {
        use card <- result.map(decisions.resume(desk, tx, ticket, by: bia))
        decisions.with_verdict(card, Approve)
      },
    )
  }
  let released = fn() {
    list.count(ids, fn(id) {
      let assert Ok(known) =
        kit.tx(env, decisions.read(desk, _, occurrence: id))
      case known.status {
        occurrence.Released(..) -> True
        _ -> False
      }
    })
  }
  let refused = fn() {
    list.count(ids, fn(id) {
      let assert Ok(known) =
        kit.tx(env, decisions.read(desk, _, occurrence: id))
      list.any(known.entries, fn(e) { entry.kind(e.event) == "verdict_refused" })
    })
  }
  let assert Error(decisions.ToolRefused(..)) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      list.try_map(tickets, give(tx, _))
    })
  assert #(released(), refused()) == #(0, 0)
  let assert Ok(_) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      Ok(list.map(tickets, give(tx, _)))
    })
  assert #(released(), refused()) == #(199, 1)
  kit.check(env, [desk])
}

/// What going back to the savepoint does to an advisory lock and to a
/// setting that `act` took, both of which the tool could rely on.
pub fn a_refusal_gives_back_the_locks_of_act_test() {
  let #(name, store) = kit.store()
  let seen = process.new_subject()
  let look = fn(tx) {
    let assert Ok(pog.Returned(rows: [row], ..)) =
      pog.query(
        "SELECT count(*)::text || coalesce(current_setting('give.hold', true), '')
         FROM pg_locks WHERE locktype = 'advisory' AND objid = 4242
         AND pid = pg_backend_pid()",
      )
      |> pog.returning(decode.at([0], decode.string))
      |> pog.execute(decisions_postgres.connection(tx))
    process.send(seen, row)
  }
  let spec =
    kit.Spec(..kit.spec("g_locks"), execute: fn(tx, _) {
      look(tx)
      Error(vocabulary.Refuse("no"))
    })
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let bia = kit.finance("bia")
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Error(decisions.ToolRefused(..)) =
    decisions.give(
      desk,
      in: fn(body) {
        decisions_postgres.transaction(env.pool, fn(tx) {
          use given <- result.map(body(tx))
          look(tx)
          given
        })
      },
      lift: fn(e) { e },
      act: fn(tx) {
        let assert Ok(_) =
          pog.query(
            "SELECT pg_advisory_xact_lock(4242)::text, set_config('give.hold', 'x', true)",
          )
          |> pog.execute(decisions_postgres.connection(tx))
        use card <- result.map(
          decisions.open(
            desk,
            tx,
            occurrence: waiting.id,
            by: bia,
            latest: fn(ref) { ref.revision },
          ),
        )
        decisions.with_verdict(card, Approve)
      },
    )
  assert process.receive(seen, 0) == Ok("1x")
  assert process.receive(seen, 0) == Ok("0")
  // The card was opened in `act` too: its showing is recorded again with
  // the refusal, and the invariants hold.
  let assert Ok(known) =
    kit.tx(env, decisions.read(desk, _, occurrence: waiting.id))
  let assert [
    entry.Entry(event: entry.VerdictRefused(seen:, ..), ..),
    entry.Entry(seq: shown, event: entry.Opened(..), ..),
    ..
  ] = list.reverse(known.entries)
  assert seen == shown
  kit.check(env, [desk])
}

/// Three verdicts in one transaction of a host that goes on. The tool
/// refuses the second. Going back to the savepoint gives back the record's
/// lock, and another transaction takes it, so the refusal cannot be written.
/// The caller hears that the store failed, not that a refusal is on the
/// record, and the verdicts beside it commit.
pub fn a_refusal_that_cannot_be_written_harms_no_other_verdict_test() {
  let #(name, store) = kit.store()
  let short =
    decisions_postgres.with_lock_timeout(store, Some(kit.lock_timeout(100)))
  use env <- kit.run(name, store, kit.options(), [], [])
  let tag = kit.tag("g_blocked")
  let undos = process.new_subject()
  let spec =
    kit.Spec(..kit.spec(tag), execute: fn(tx, released) {
      use Nil <- result.try(kit.record_effect(tx, released))
      case string.contains(decisions.output(released), "@bad@") {
        True -> {
          // The tool's own savepoint is undone first, then `give`'s.
          process.send(undos, None)
          process.send(
            undos,
            Some(decisions.key_to_string(decisions.occurrence_of(released))),
          )
          Error(vocabulary.Refuse("the registry refuses"))
        }
        False -> Ok(Nil)
      }
    })
  let port = decisions_postgres.port(short)
  let blocked =
    kit.desk_over(
      store.Port(..port, savepoint: fn(tx) {
        use mark <- result.map(port.savepoint(tx))
        store.Savepoint(..mark, undo: fn() {
          use Nil <- result.map(mark.undo())
          case process.receive(undos, 0) {
            Ok(Some(id)) ->
              kit.hold_row(
                env,
                "decisions_occurrences",
                pog.text(id),
                seconds: 1,
              )
            _ -> Nil
          }
        })
      }),
      spec,
    )
  let desk = kit.desk(store, spec)
  let bia = kit.finance("bia")
  let waiting = fn(output) {
    let assert Ok(waiting) =
      kit.tx(env, kit.recommend(
        desk,
        _,
        kit.proposal(spec.name <> output, kit.ana),
      ))
    let assert Ok(ticket) =
      kit.tx(env, fn(tx) {
        decisions.open(
          desk,
          tx,
          occurrence: waiting.id,
          by: bia,
          latest: fn(ref) { ref.revision },
        )
        |> result.map(decisions.ticket)
      })
    #(waiting.id, ticket)
  }
  let #(first, bad, last) = #(waiting("@one"), waiting("@bad"), waiting("@two"))
  let give = fn(desk, run, asked: #(decisions.Key, decisions.Ticket)) {
    decisions.give(desk, in: run, lift: fn(e) { e }, act: fn(tx) {
      use card <- result.map(decisions.resume(desk, tx, asked.1, by: bia))
      decisions.with_verdict(card, Approve)
    })
  }
  let assert Ok(answers) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      Ok(list.map([first, bad, last], give(blocked, fn(body) { body(tx) }, _)))
    })
  let read = fn(asked: #(decisions.Key, decisions.Ticket)) {
    let assert Ok(known) =
      kit.tx(env, decisions.read(desk, _, occurrence: asked.0))
    #(
      occurrence.is_settled(known.status),
      list.count(known.entries, fn(e) {
        entry.kind(e.event) == "verdict_refused"
      }),
    )
  }
  assert list.map([first, bad, last], read)
    == [#(True, 0), #(False, 0), #(True, 0)]
  let assert [
    Ok(_),
    Error(decisions.StoreFailed(store.Contended(detail:))),
    Ok(_),
  ] = answers
  assert string.contains(detail, "55P03")
  assert string.contains(detail, "the registry refuses")
  // Given again with nothing in the way, the refusal is on the record.
  let assert Error(decisions.ToolRefused(..)) =
    give(desk, decisions_postgres.transaction(env.pool, _), bad)
  assert read(bad) == #(False, 1)
  kit.check(env, [desk])
}

/// What another transaction does to the record in the gap: after `give`
/// went back to its savepoint, which gives back the record's lock, and
/// before the refusal is written.
type Gap {
  /// Dora corrects the output.
  Corrected
  /// An event ends the occurrence.
  Ended
}

/// Bia approves the output as recommended, as the second of two, and the tool refuses it. What
/// `gap` does is committed meanwhile. `check` gets a function that gives
/// Bia's approval on a card opened in the act or, with a ticket, on one shown
/// before, and the record as it is.
fn refused_in_a_gap(tag, gap: Gap, check) -> Nil {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let spec =
    kit.Spec(
      ..kit.spec(tag),
      policy: policies.checked(
        version: 1,
        rules: [],
        otherwise: policy.Several(2, policy.AnyoneHolding("finance")),
      ),
      superseded_by: ["closed"],
      allows: vocabulary.ApproveRejectOrCorrect,
      execute: fn(tx, released) {
        case string.ends_with(decisions.output(released), "@good") {
          True -> kit.record_effect(tx, released)
          False -> Error(vocabulary.Refuse("no"))
        }
      },
    )
  let desk = kit.desk(store, spec)
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let id = waiting.id
  let latest = fn(ref: vocabulary.Ref) { ref.revision }
  let bia = kit.finance("bia")
  let assert Ok(_) =
    kit.tx(env, kit.open_and_decide(
      desk,
      _,
      decisions.key_to_string(id),
      kit.finance("caio"),
      Approve,
    ))
  let undos = process.new_subject()
  // The tool's own savepoint is undone first, then `give`'s.
  process.send(undos, False)
  process.send(undos, True)
  let port = decisions_postgres.port(store)
  let raced =
    kit.desk_over(
      store.Port(..port, savepoint: fn(tx) {
        use mark <- result.map(port.savepoint(tx))
        store.Savepoint(..mark, undo: fn() {
          use Nil <- result.map(mark.undo())
          case process.receive(undos, 0), gap {
            Ok(True), Corrected -> {
              let assert Ok(_) =
                kit.tx(env, kit.open_and_decide(
                  desk,
                  _,
                  decisions.key_to_string(id),
                  kit.finance("dora"),
                  vocabulary.Correct(
                    spec.name <> "@good",
                    vocabulary.Reason("wrong", None),
                  ),
                ))
              Nil
            }
            Ok(True), Ended -> {
              let assert Ok(_) =
                kit.tx(env, decisions.happened(
                  desk,
                  _,
                  "closed",
                  about: kit.ana,
                ))
              Nil
            }
            _, _ -> Nil
          }
        })
      }),
      spec,
    )
  let give = fn(run, ticket) {
    decisions.give(raced, in: run, lift: fn(e) { e }, act: fn(tx) {
      use Nil <- result.try(own_row(tx))
      case ticket {
        None -> decisions.open(raced, tx, occurrence: id, by: bia, latest:)
        Some(ticket) -> decisions.resume(raced, tx, ticket, by: bia)
      }
      |> result.map(decisions.with_verdict(_, Approve))
    })
  }
  let shown = fn() {
    let assert Ok(card) =
      kit.tx(env, decisions.open(desk, _, occurrence: id, by: bia, latest:))
    decisions.ticket(card)
  }
  let read = fn() {
    let assert Ok(known) = kit.tx(env, decisions.read(desk, _, occurrence: id))
    known
  }
  let _ =
    pog.query("CREATE TABLE IF NOT EXISTS give_rows (note text)")
    |> pog.execute(env.db)
  let _ = pog.query("DELETE FROM give_rows") |> pog.execute(env.db)
  let rows = fn() {
    kit.scalar(env.db, "SELECT count(*) FROM give_rows", [], decode.int)
  }
  check(env, give, shown, read, rows)
  kit.check(env, [desk])
  Nil
}

/// Who gave a verdict or had one refused, or was shown a card.
fn acts_of(known: occurrence.Occurrence(String), who: String) -> List(String) {
  list.filter_map(known.entries, fn(one) {
    case one.event {
      entry.Opened(by:, ..)
        | entry.Decided(by:, ..)
        | entry.VerdictRefused(by:, ..)
        if by == who
      -> Ok(entry.kind(one.event))
      _ -> Error(Nil)
    }
  })
}

/// The record changed in the gap, and the card was opened in the act. The
/// caller gets an error, and its transaction, which the error ends, commits
/// nothing. Given again, the approval is of the output that stands now.
pub fn a_record_changed_in_the_gap_commits_nothing_test() {
  use env, give, _, read, rows <- refused_in_a_gap("g_gap", Corrected)
  let run = decisions_postgres.transaction(env.pool, _)
  let assert Error(decisions.StoreFailed(store.Contended(_))) = give(run, None)
  assert rows() == 0
  assert acts_of(read(), "bia") == []
  let assert Ok(again) = give(run, None)
  let assert occurrence.Released(final:, ..) = again.status
  assert string.ends_with(final, "@good")
}

/// The same in a transaction that goes on after the error and commits. What
/// `act` wrote, the showing, the verdict and the refusal are gone. A row the
/// host wrote outside `act` is its own, and stays.
pub fn a_record_changed_in_the_gap_keeps_only_the_hosts_own_row_test() {
  use env, give, _, read, rows <- refused_in_a_gap("g_gap_on", Corrected)
  let assert Ok(answer) =
    kit.tx(env, fn(tx) {
      use Nil <- result.map(own_row(tx))
      give(fn(body) { body(tx) }, None)
    })
  let assert Error(decisions.StoreFailed(store.Contended(_))) = answer
  assert rows() == 1
  assert acts_of(read(), "bia") == []
}

/// The occurrence ended in the gap. Given again, the verdict is refused, and
/// nothing is added to a record that is closed.
pub fn a_record_ended_in_the_gap_takes_no_second_verdict_test() {
  use env, give, _, read, rows <- refused_in_a_gap("g_gap_end", Ended)
  let run = decisions_postgres.transaction(env.pool, _)
  let assert Error(decisions.StoreFailed(store.Contended(_))) = give(run, None)
  let ended = read()
  assert give(run, None) == Error(decisions.NotAwaiting)
  assert read() == ended
  assert rows() == 0
}

/// A card shown before `give` is on the record, so the refusal of a verdict
/// on it is recorded, also after the record changed: the entry names the
/// showing it was given on. The caller gets that refusal, never `Ok`. Given
/// again on that ticket, it is refused, for the output is another one.
pub fn a_card_shown_before_the_gap_keeps_its_refusal_test() {
  use env, give, shown, read, rows <- refused_in_a_gap("g_gap_old", Corrected)
  let run = decisions_postgres.transaction(env.pool, _)
  let ticket = Some(shown())
  let assert Error(decisions.ToolRefused(..)) = give(run, ticket)
  assert acts_of(read(), "bia") == ["opened", "verdict_refused"]
  let after = read()
  assert give(run, ticket) == Error(decisions.OutputChanged)
  assert read() == after
  assert rows() == 0
}

/// The same when the occurrence ended in the gap.
pub fn a_card_shown_before_the_end_keeps_its_refusal_test() {
  use env, give, shown, read, _ <- refused_in_a_gap("g_gap_old_end", Ended)
  let run = decisions_postgres.transaction(env.pool, _)
  let ticket = Some(shown())
  let assert Error(decisions.ToolRefused(..)) = give(run, ticket)
  let after = read()
  assert acts_of(after, "bia") == ["opened", "verdict_refused"]
  assert give(run, ticket) == Error(decisions.NotAwaiting)
  assert read() == after
}

/// `give` learns the record from `act`, so the undo gives back a lock taken
/// there, and another transaction can change the record before the refusal
/// is written. A host that reads the record in `in`, before the body, keeps
/// the lock through the undo.
pub fn a_record_read_before_the_body_stays_locked_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let spec =
    kit.Spec(..kit.spec("g_kept"), execute: fn(_, _) {
      Error(vocabulary.Refuse("no"))
    })
  let desk = kit.desk(store, spec)
  let bia = kit.finance("bia")
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  // How many rows another transaction could lock after each undo.
  let free = process.new_subject()
  let port = decisions_postgres.port(store)
  let watched =
    kit.desk_over(
      store.Port(..port, savepoint: fn(tx) {
        use mark <- result.map(port.savepoint(tx))
        store.Savepoint(..mark, undo: fn() {
          use Nil <- result.map(mark.undo())
          kit.scalar(
            env.db,
            "SELECT count(*) FROM (SELECT 1 FROM decisions_occurrences
             WHERE id = $1 FOR UPDATE SKIP LOCKED) AS one",
            [pog.text(decisions.key_to_string(waiting.id))],
            decode.int,
          )
          |> process.send(free, _)
        })
      }),
      spec,
    )
  let give = fn(first) {
    let assert Error(decisions.ToolRefused(..)) =
      decisions.give(
        watched,
        in: fn(body) {
          use tx <- decisions_postgres.transaction(env.pool)
          use Nil <- result.try(first(tx))
          body(tx)
        },
        lift: fn(e) { e },
        act: fn(tx) {
          decisions.open(
            watched,
            tx,
            occurrence: waiting.id,
            by: bia,
            latest: fn(ref) { ref.revision },
          )
          |> result.map(decisions.with_verdict(_, Approve))
        },
      )
    // The tool's own savepoint is undone first, then `give`'s.
    let assert Ok(_) = process.receive(free, 0)
    let assert Ok(rows) = process.receive(free, 0)
    rows
  }
  assert give(fn(_) { Ok(Nil) }) == 1
  assert give(fn(tx) {
      decisions.read(watched, tx, occurrence: waiting.id)
      |> result.replace(Nil)
    })
    == 0
  kit.check(env, [desk])
}

/// A host whose transaction fails with a type of its own hears a refusal in
/// that type, and its own error as it is. Its transaction commits: neither
/// leaves a row of the act, and the refusal is on the record once.
pub fn a_host_fails_with_its_own_error_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(..kit.spec("g_own"), execute: fn(tx, released) {
      use Nil <- result.try(kit.record_effect(tx, released))
      Error(vocabulary.Refuse("no"))
    })
  let desk = kit.desk(store, spec)
  use env <- kit.run(name, store, kit.options(), [], [])
  let _ =
    pog.query("CREATE TABLE IF NOT EXISTS give_rows (note text)")
    |> pog.execute(env.db)
  let _ = pog.query("DELETE FROM give_rows") |> pog.execute(env.db)
  let rows = fn() {
    kit.scalar(env.db, "SELECT count(*) FROM give_rows", [], decode.int)
  }
  let bia = kit.finance("bia")
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let assert Ok(ticket) =
    kit.tx(env, fn(tx) {
      decisions.open(desk, tx, occurrence: waiting.id, by: bia, latest: fn(ref) {
        ref.revision
      })
      |> result.map(decisions.ticket)
    })
  // The error of this host is its own; `own` keeps it apart from the store's.
  let give = fn(then) {
    decisions.give(
      desk,
      in: fn(body) {
        let assert Ok(answered) =
          kit.own(env, fn(tx) {
            let assert Ok(Nil) = own_row(tx)
            Ok(body(tx))
          })
        answered
      },
      lift: fn(refusal) { HostRefused(refusal) },
      act: fn(tx) {
        let assert Ok(Nil) = own_row(tx)
        use Nil <- result.try(then)
        decisions.resume(desk, tx, ticket, by: bia)
        |> result.map(decisions.with_verdict(_, Approve))
        |> result.map_error(HostRefused)
      },
    )
  }
  let assert Error(HostRefused(decisions.ToolRefused(..))) = give(Ok(Nil))
  let assert Error(HostRefused(decisions.ToolRefused(..))) = give(Ok(Nil))
  // One row of each transaction, and none of the act's.
  assert rows() == 2
  let assert Ok(known) =
    kit.tx(env, decisions.read(desk, _, occurrence: waiting.id))
  assert list.count(known.entries, fn(e) {
      entry.kind(e.event) == "verdict_refused"
    })
    == 1
  assert give(Error(NoStock)) == Error(NoStock)
  assert rows() == 3
  kit.check(env, [desk])
}

/// What a host's own transaction fails with.
type Host {
  HostRefused(decisions.Refusal)
  NoStock
}
