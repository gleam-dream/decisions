//// S22: expectations against PostgreSQL beyond the
//// shared S21 scenarios. Grind's wake worker (and `deliver_due`) expiring
//// a lapsed record while settles commit at recommend_by; and `sweep`
//// re-admitting a lost wake-up of an expectation (ADR 0045: a pending row
//// always has a job).

import decisions
import decisions/ending
import decisions/entry
import decisions/model
import decisions/occurrence
import decisions/page
import decisions/store
import decisions/vocabulary.{
  Manifest, Recommendation, RuleFired, Rules, Subject, Trigger,
}
import decisions/wire
import decisions_postgres
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import grind
import kit
import pog

fn expectation(key: String, by: decisions.Deadline) -> decisions.Expectation {
  decisions.expectation(
    trigger: Trigger("s22", key),
    about: Subject("person", key),
    recommend_by: by,
    tries: kit.tries(20),
  )
}

fn proposal(point: String, key: String, n: Int) -> kit.Proposed(String) {
  kit.propose(
    trigger: Trigger("s22", key),
    about: Subject("person", key),
    context: Manifest(refs: [], renderer: "s22-1"),
    recommending: Recommendation(
      output: point <> "@out-" <> int.to_string(n),
      by: Rules("s22", "1"),
      explanation: RuleFired("s22"),
      signals: [],
      reads: vocabulary.no_reads,
    ),
  )
}

fn failure(worker: Int, number: Int) -> model.Failure {
  model.failure(model.Raised(
    "w" <> int.to_string(worker) <> " #" <> int.to_string(number),
  ))
}

/// `kit.run` with the package's tables in a schema of their own: `sweep`
/// and the inspection's `wakes` read every row of the tables, and the
/// shared tables hold other tests' rows, whose jobs live in other Grind
/// schemas.
fn own_tables(
  name: process.Name(grind.Message),
  pg: decisions_postgres.Store,
  options: kit.Options,
  wakers: List(decisions_postgres.Waker),
  body: fn(kit.Env) -> Nil,
) -> Nil {
  let env =
    kit.start_with(
      name,
      pg,
      "s22_" <> int.to_string(kit.unique()),
      options,
      wakers,
      [],
    )
  body(env)
  kit.stop(env)
}

fn ms(at: timestamp.Timestamp) -> Int {
  wire.milliseconds(at)
}

/// What a key's record came to, after the audit.
type Came {
  OnTime
  /// Recommended after the expectation ended (lapsed, abandoned or
  /// gave up); the occurrence starts `Expired(cause)`.
  Late(ending.ExpiryCause)
  /// Ended with nothing recommended.
  Ended(ending.ExpiryCause)
}

/// Every entry decodes, the record folds, the i-th attempt_failed was
/// written by a holder of Attempt i, at most one ending, the last entry
/// before the recommendation, and only a lapse, an abandon or a give-up
/// followed by one (late, starting `Expired(cause)`), exactly one
/// `recommended` when any, at most one notice and exactly one once ended,
/// and no wake-up row left once ended.
fn audit(
  env: kit.Env,
  desk: decisions.Desk(String, decisions.Ordinary, decisions_postgres.Tx),
  key: String,
) -> Result(#(Came, Int), String) {
  let port = decisions_postgres.port(env.store)
  let inspection = decisions_postgres.inspection()
  let assert Ok(stored) = kit.within(env, port.load(_, kit.key_of(key)))
  use entries <- result.try(
    list.try_map(stored, entry.from_stored(_, wire.text()))
    |> result.map_error(fn(e) { key <> " does not decode: " <> e }),
  )
  use record <- result.try(
    kit.tx(env, decisions.read_record(desk, _, key: kit.key_of(key)))
    |> result.map_error(fn(e) { key <> " does not fold: " <> string.inspect(e) }),
  )
  let kinds = list.map(entries, fn(e) { entry.kind(e.event) })
  let marks =
    list.filter_map(entries, fn(e) {
      case e.event {
        entry.AttemptFailed(failure:, ..) -> Ok(string.inspect(failure.cause))
        _ -> Error(Nil)
      }
    })
  use Nil <- result.try(
    list.index_map(marks, fn(m, i) { #(m, i + 1) })
    |> list.try_each(fn(pair) {
      case string.contains(pair.0, " #" <> int.to_string(pair.1) <> "\"") {
        True -> Ok(Nil)
        False -> Error(key <> ": misnumbered " <> string.inspect(marks))
      }
    }),
  )
  let #(before, after) =
    list.split_while(entries, fn(e) { entry.kind(e.event) != "recommended" })
  let causes =
    list.filter_map(before, fn(e) {
      case e.event {
        entry.Expired(cause) -> Ok(cause)
        _ -> Error(Nil)
      }
    })
  let last = list.last(before) |> result.map(fn(e) { entry.kind(e.event) })
  let late_allowed = fn(cause) {
    case cause {
      ending.DeadlinePassed | ending.Abandoned(_) | ending.GaveUp(_) -> True
      _ -> False
    }
  }
  use Nil <- result.try(
    case list.count(kinds, fn(k) { k == "recommended" }) <= 1 {
      True -> Ok(Nil)
      False -> Error(key <> ": two recommendations: " <> string.inspect(kinds))
    },
  )
  use came <- result.try(case causes, after, record {
    [], [_, ..], decisions.Begun(_) -> Ok(OnTime)
    [cause], [], decisions.NotBegun(_) if last == Ok("expired") ->
      Ok(Ended(cause))
    [cause], [_, ..], decisions.Begun(known) if last == Ok("expired") ->
      case late_allowed(cause), known.status == occurrence.Expired(cause) {
        True, True -> Ok(Late(cause))
        _, _ -> Error(key <> ": late but " <> string.inspect(known.status))
      }
    _, _, _ -> Error(key <> ": record " <> string.inspect(kinds))
  })
  let assert Ok(notices) = kit.within(env, inspection.notices)
  let noticed = list.count(notices, fn(n: store.Notice) { n.occurrence == key })
  let assert Ok(wakes) = kit.within(env, inspection.wakes)
  let waking = list.count(wakes, fn(w: store.Wake) { w.occurrence == key })
  let notice_due = case came {
    OnTime -> 0
    _ -> 1
  }
  case noticed == notice_due && waking == 0 {
    True -> Ok(#(came, list.length(marks)))
    False ->
      Error(
        key
        <> ": "
        <> int.to_string(noticed)
        <> " notices, "
        <> int.to_string(waking)
        <> " wake-ups left for "
        <> string.inspect(kinds),
      )
  }
}

/// Twenty-four keys expected with recommend_by a second or two ahead.
/// Grind's wake worker delivers each wake-up on its own; around each
/// deadline (from 80 ms before to 80 ms after it) racers settle the key's
/// first Attempt with a recommendation, a failure or a give-up, abandon
/// it, take an attempt, and run `deliver_due`. Every record ends once and
/// holds its recommendation: on time, or late after the lapse, the
/// abandon or the give-up, starting expired; never two expiries, a
/// failure after the expiry, two notices, or a wake-up row left behind.
pub fn s22_wake_worker_races_settles_at_recommend_by_test() {
  let #(name, pg) = kit.store()
  let spec = kit.spec("s22wake")
  let desk = kit.desk(pg, spec)
  let wakers = [decisions.waker(desk)]
  let options = kit.Options(..kit.delivering(), pool_size: 60)
  use env <- own_tables(name, pg, options, wakers)
  let keys = list.map(kit.int_range(24), fn(i) { #(i, kit.tag("k")) })
  let start = kit.now(env)
  let opened =
    list.map(keys, fn(pair) {
      let #(i, key) = pair
      let at =
        timestamp.add(start, duration.milliseconds(1500 + i * 60))
        |> wire.milliseconds
        |> wire.from_milliseconds
      let assert Ok(decisions.Open(attempt)) =
        kit.tx(env, decisions.expect(
          desk,
          _,
          key: kit.key_of(key),
          expectation: expectation(key, decisions.At(at)),
        ))
      #(key, at, attempt)
    })
  let done = process.new_subject()
  list.index_map(opened, fn(item, i) { #(i, item) })
  |> list.each(fn(indexed) {
    let #(i, #(key, at, attempt)) = indexed
    list.each(kit.int_range(11), fn(r) {
      process.spawn(fn() {
        // Even keys: racers from 80 ms before the deadline to 80 ms
        // after; odd keys: all after it, racing the worker's delivery.
        let offset = case int.is_even(i) {
          True -> int.random(161) - 80
          False -> int.random(121)
        }
        let wait = ms(at) + offset - ms(kit.now(env))
        case wait > 0 {
          True -> process.sleep(wait)
          False -> Nil
        }
        let answer = case r {
          0 | 1 | 2 ->
            kit.tx(env, decisions.settle(
              desk,
              _,
              attempt:,
              with: decisions.Recommend(kit.bare(proposal(spec.name, key, r))),
            ))
            |> result.map(fn(standing) {
              case standing {
                decisions.Recommended(known) ->
                  "recommended:" <> decisions.key_to_string(known.id)
                other -> string.inspect(other)
              }
            })
            |> result.map_error(string.inspect)
          3 | 4 | 5 ->
            kit.tx(env, decisions.settle(
              desk,
              _,
              attempt:,
              with: decisions.Failed(failure(r, 1)),
            ))
            |> result.map(string.inspect)
            |> result.map_error(string.inspect)
          9 ->
            kit.tx(env, decisions.settle(
              desk,
              _,
              attempt:,
              with: decisions.GaveUp(failure(r, 1)),
            ))
            |> result.map(fn(standing) {
              case standing {
                decisions.Open(_) -> "OPEN"
                other -> string.inspect(other)
              }
            })
            |> result.map_error(string.inspect)
          10 ->
            kit.tx(env, decisions.abandon(
              desk,
              _,
              key: kit.key_of(key),
              reason: "abandoned in the race",
            ))
            |> result.map(string.inspect)
            |> result.map_error(string.inspect)
          6 ->
            kit.tx(env, decisions.attempt(desk, _, key: kit.key_of(key)))
            |> result.map(string.inspect)
            |> result.map_error(string.inspect)
          _ ->
            decisions_postgres.deliver_due(
              pg,
              env.pool,
              wakers,
              limit: page.size(100),
            )
            |> result.map(int.to_string)
            |> result.map_error(string.inspect)
        }
        process.send(done, #(key, r, answer))
      })
    })
  })
  let answers =
    list.map(kit.int_range(24 * 11), fn(_) {
      let assert Ok(answer) = process.receive(done, 30_000)
      answer
    })
  let refused = list.filter(answers, fn(a) { result.is_error(a.2) })
  assert refused == []
  // Let the worker deliver what is due.
  let assert True =
    kit.eventually(20_000, fn() {
      let assert Ok(wakes) =
        kit.within(env, decisions_postgres.inspection().wakes)
      wakes == []
    })
  let jobs = kit.finished_jobs(env, "decisions.wake")
  assert list.all(jobs, fn(job) { job.0 == "succeeded" })
  let came =
    list.map(opened, fn(item) {
      case audit(env, desk, item.0) {
        Ok(came) -> came
        Error(reason) -> panic as reason
      }
    })
  assert list.all(came, fn(c) { c.1 <= 1 })
  // The tally's `B2` is a recommendation settled and not the one on the
  // record, and its `B3` a give-up that left the key open: both 0.
  let ids =
    list.map(opened, fn(item) {
      case
        kit.tx(env, decisions.read_record(desk, _, key: kit.key_of(item.0)))
      {
        Ok(decisions.Begun(known)) -> #(
          item.0,
          "recommended:" <> decisions.key_to_string(known.id),
        )
        _ -> #(item.0, "none")
      }
    })
  let b2 =
    list.count(answers, fn(a) {
      a.1 <= 2 && Ok(a.2) != result.map(list.key_find(ids, a.0), Ok)
    })
  let b3 = list.count(answers, fn(a) { a.1 == 9 && a.2 == Ok("OPEN") })
  let name = fn(c: #(Came, Int)) {
    case c.0 {
      OnTime -> "on_time"
      Late(cause) -> "late_after_" <> cause_name(cause)
      Ended(cause) -> "ended_" <> cause_name(cause)
    }
  }
  let tally =
    list.map(came, name)
    |> list.sort(string.compare)
    |> list.chunk(fn(x) { x })
    |> list.map(fn(group) {
      let assert [first, ..] = group
      first <> "=" <> int.to_string(list.length(group))
    })
    |> string.join(" ")
  io.println(
    "\nTALLY S22 wake race: keys=24 B2="
    <> int.to_string(b2)
    <> " B3="
    <> int.to_string(b3)
    <> " failed_recorded="
    <> int.to_string(list.count(came, fn(c) { c.1 == 1 }))
    <> " jobs="
    <> int.to_string(list.length(jobs))
    <> " "
    <> tally,
  )
  assert b2 == 0
  assert b3 == 0
  // Every key holds its recommendation, on time or late.
  assert list.all(came, fn(c) {
    case c.0 {
      OnTime | Late(_) -> True
      Ended(_) -> False
    }
  })
  // Odd keys' racers all came after the deadline.
  assert list.count(came, fn(c) { c.0 == Late(ending.DeadlinePassed) }) >= 12
  kit.check(env, [desk])
  Nil
}

fn job_of(env: kit.Env, key: String) -> List(Option(Int)) {
  let assert Ok(returned) =
    pog.query(
      "SELECT job_id FROM decisions_wakes
       WHERE occurrence_id = $1 AND set_aside_at IS NULL ORDER BY id",
    )
    |> pog.parameter(pog.text(key))
    |> pog.returning(decode.at([0], decode.optional(decode.int)))
    |> pog.execute(env.db)
  returned.rows
}

fn lose_job(env: kit.Env, key: String) -> Nil {
  let assert Ok(_) =
    pog.query(
      "UPDATE decisions_wakes SET job_id = NULL WHERE occurrence_id = $1",
    )
    |> pog.parameter(pog.text(key))
    |> pog.execute(env.db)
  Nil
}

fn swept(env: kit.Env) -> Int {
  let assert Ok(swept) = decisions_postgres.sweep(env.store, env.pool)
  swept.wakes
}

/// ADR 0045 for expectations: an expectation's wake-up row whose job was
/// lost gets a job from `sweep`, once; a failed attempt keeps the row and
/// its job; an earlier deadline replaces the row (one row, with a job);
/// an abandon removes it. A lost wake-up whose deadline passed: the
/// sweep re-admits it, `attempt` lapses the record first (one notice, row
/// gone), and the re-admitted delivery finds nothing.
pub fn s22_sweep_readmits_a_lost_expectation_wake_up_test() {
  let #(name, pg) = kit.store()
  let spec = kit.spec("s22sweep")
  let desk = kit.desk(pg, spec)
  let wakers = [decisions.waker(desk)]
  use env <- own_tables(name, pg, kit.options(), wakers)
  let a = kit.tag("a")
  let assert Ok(decisions.Open(first)) =
    kit.tx(env, decisions.expect(
      desk,
      _,
      key: kit.key_of(a),
      expectation: expectation(a, decisions.Within(duration.hours(1))),
    ))
  let assert [Some(job)] = job_of(env, a)
  assert swept(env) == 0
  lose_job(env, a)
  assert job_of(env, a) == [None]
  assert swept(env) == 1
  let assert [Some(readmitted)] = job_of(env, a)
  assert readmitted != job
  assert swept(env) == 0
  // A failed attempt keeps the wake-up and its job.
  let assert Ok(decisions.Open(_)) =
    kit.tx(env, decisions.settle(
      desk,
      _,
      attempt: first,
      with: decisions.Failed(failure(1, 1)),
    ))
  assert job_of(env, a) == [Some(readmitted)]
  // An earlier deadline replaces the row: one row, with a job of its own.
  let assert Ok(decisions.Open(_)) =
    kit.tx(env, decisions.expect(
      desk,
      _,
      key: kit.key_of(a),
      expectation: expectation(a, decisions.Within(duration.minutes(30))),
    ))
  let assert [Some(moved)] = job_of(env, a)
  assert moved != readmitted
  assert swept(env) == 0
  // An abandon removes it.
  let assert Ok(decisions.Ended(ending.Abandoned("done"))) =
    kit.tx(env, decisions.abandon(desk, _, key: kit.key_of(a), reason: "done"))
  assert job_of(env, a) == []
  assert swept(env) == 0
  let assert Ok(#(Ended(ending.Abandoned("done")), 1)) = audit(env, desk, a)
  // A lost wake-up past its deadline.
  let b = kit.tag("b")
  let deadline =
    timestamp.add(kit.now(env), duration.milliseconds(300))
    |> wire.milliseconds
    |> wire.from_milliseconds
  let assert Ok(decisions.Open(_)) =
    kit.tx(env, decisions.expect(
      desk,
      _,
      key: kit.key_of(b),
      expectation: expectation(b, decisions.At(deadline)),
    ))
  lose_job(env, b)
  kit.wait_for_store_clock(env, deadline)
  assert swept(env) == 1
  let assert Ok(decisions.Ended(ending.DeadlinePassed)) =
    kit.tx(env, decisions.attempt(desk, _, key: kit.key_of(b)))
  assert job_of(env, b) == []
  let assert Ok(0) =
    decisions_postgres.deliver_due(pg, env.pool, wakers, limit: page.size(10))
  let assert Ok(#(Ended(ending.DeadlinePassed), 0)) = audit(env, desk, b)
  let assert Ok(decisions.NothingDue) =
    kit.tx(env, decisions.wake(desk, _, occurrence: kit.key_of(b)))
  // ADR 0045 over the whole schema: no pending row without a job.
  assert kit.scalar(
      env.db,
      "SELECT count(*) FROM decisions_occurrences o
       WHERE o.status = 'pending' AND o.due IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM decisions_wakes w WHERE w.occurrence_id = o.id
           AND w.set_aside_at IS NULL AND w.job_id IS NOT NULL)",
      [],
      decode.int,
    )
    == 0
  kit.check(env, [desk])
  Nil
}

fn cause_name(cause: ending.ExpiryCause) -> String {
  case cause {
    ending.DeadlinePassed -> "deadline"
    ending.Abandoned(_) -> "abandoned"
    ending.GaveUp(_) -> "gave_up"
    ending.Superseded(_) -> "superseded"
    ending.Recalled -> "recalled"
  }
}
