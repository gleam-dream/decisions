//// The record's rules are the database's rules: SQL that bypasses the
//// port cannot repeat a sequence number, leave a gap, release twice, store
//// an unknown entry kind, or change or remove an entry, and the port
//// cannot store a pending head without a due time, a head with fewer
//// than no failed attempts, an ending on a head that is not expired (or
//// none on one that is), or a last failure without failed attempts (or
//// failed attempts without one).

import decisions/model
import decisions/store.{Head, Stored}
import decisions/wire
import decisions_postgres
import gleam/option.{None, Some}
import gleam/string
import kit
import pog

fn first(env: kit.Env) -> String {
  let id = kit.tag("raw")
  let head =
    Head(
      point: kit.tag("raw_point"),
      subject: kit.ana,
      status: store.Recommended,
      awaiting: [],
      due: None,
      arrived: wire.from_milliseconds(1_800_000_000_000),
      approved: [],
      may_not_decide: [],
      review_pending: False,
      failures: None,
    )
  let port = decisions_postgres.port(env.store)
  let assert Ok(Nil) =
    kit.within(
      env,
      port.append(_, kit.key_of(id), head, [
        Stored(
          1,
          wire.from_milliseconds(1_800_000_000_000),
          "recommended",
          "{\"trigger\":{\"kind\":\"t\",\"id\":\"t\"}}",
        ),
        Stored(2, wire.from_milliseconds(1_800_000_000_001), "released", "{}"),
      ]),
    )
  id
}

fn insert(env: kit.Env, id: String, seq: Int, kind: String) -> String {
  case
    pog.query(
      "INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event)
       VALUES ($1, $2, clock_timestamp(), $3, '{}')",
    )
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.int(seq))
    |> pog.parameter(pog.text(kind))
    |> pog.execute(env.db)
  {
    Ok(_) -> "accepted"
    Error(pog.ConstraintViolated(constraint:, ..)) -> constraint
    Error(error) -> string.inspect(error)
  }
}

fn statement(env: kit.Env, sql: String, id: String) -> String {
  case pog.query(sql) |> pog.parameter(pog.text(id)) |> pog.execute(env.db) {
    Ok(_) -> "accepted"
    Error(pog.ConstraintViolated(constraint:, ..)) -> constraint
    Error(pog.PostgresqlError(code:, message:, ..)) -> code <> " " <> message
    Error(error) -> string.inspect(error)
  }
}

pub fn the_database_refuses_what_breaks_the_record_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = first(env)
  assert insert(env, id, 2, "noted") == "decisions_entries_pkey"
  assert insert(env, id, 4, "noted") == "decisions_entries_no_gap"
  assert insert(env, id, 3, "released") == "decisions_entries_one_release"
  assert insert(env, id, 3, "shadowed") == "decisions_entries_kind"
  assert insert(env, id, 3, "noted") == "accepted"
  assert statement(
      env,
      "UPDATE decisions_entries SET event = '{\"x\":1}' WHERE occurrence_id = $1",
      id,
    )
    == "23001 decisions_entries is append-only"
  assert statement(
      env,
      "DELETE FROM decisions_entries WHERE occurrence_id = $1",
      id,
    )
    == "23001 decisions_entries is append-only"
}

/// `head` appended as a record's first entry, as the port appends it: the
/// constraint that refused it, or "accepted".
fn append_head(env: kit.Env, id: String, head: store.Head) -> String {
  let port = decisions_postgres.port(env.store)
  let at = wire.from_milliseconds(1_800_000_000_000)
  case
    kit.own(
      env,
      port.append(_, kit.key_of(id), head, [
        Stored(1, at, "expected", "{\"trigger\":{\"kind\":\"t\",\"id\":\"t\"}}"),
      ]),
    )
  {
    Ok(Nil) -> "accepted"
    Error(decisions_postgres.OwnFailed(store.Conflict(reason))) ->
      case string.split(reason, ":") {
        ["constraint " <> constraint, ..] -> constraint
        _ -> reason
      }
    Error(error) -> string.inspect(error)
  }
}

pub fn the_port_refuses_a_head_that_breaks_the_record_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let at = wire.from_milliseconds(1_800_000_000_000)
  let pending =
    Head(
      point: kit.tag("head_point"),
      subject: kit.ana,
      status: store.Pending,
      awaiting: [],
      due: Some(at),
      arrived: at,
      approved: [],
      may_not_decide: [],
      review_pending: False,
      failures: None,
    )
  let undue = kit.tag("undue")
  assert append_head(env, undue, Head(..pending, due: None))
    == "decisions_occurrences_pending_due"
  assert decisions_postgres.head(env.pool, kit.key_of(undue)) == Ok(None)
  // The port cannot write a count below one (`store.failures` refuses
  // it), so the database's own checks on the count are reached by SQL.
  let negative = kit.tag("negative")
  let assert Ok(failed) = store.failures(count: 1, last: model.Raised("down"))
  assert append_head(env, negative, Head(..pending, failures: Some(failed)))
    == "accepted"
  assert statement(
      env,
      "UPDATE decisions_occurrences SET attempts = -1 WHERE id = $1",
      negative,
    )
    == "decisions_occurrences_attempts_check"
  // The port cannot write an ending apart from an expired status, so the
  // database's own check is reached by SQL.
  let ended = kit.tag("ended")
  assert append_head(env, ended, pending) == "accepted"
  assert statement(
      env,
      "UPDATE decisions_occurrences SET status = 'expired', due = NULL
       WHERE id = $1",
      ended,
    )
    == "decisions_occurrences_ended"
  assert statement(
      env,
      "UPDATE decisions_occurrences
       SET ended = '{\"stage\":\"expectation\"}'
       WHERE id = $1",
      ended,
    )
    == "decisions_occurrences_ended"
  // Nor a count without a cause: the database refuses that too.
  let uncaused = kit.tag("uncaused")
  assert append_head(env, uncaused, pending) == "accepted"
  assert statement(
      env,
      "UPDATE decisions_occurrences SET attempts = 1 WHERE id = $1",
      uncaused,
    )
    == "decisions_occurrences_last_failure"
  // Nor a cause without a count.
  assert statement(
      env,
      "UPDATE decisions_occurrences SET attempts = 0 WHERE id = $1",
      negative,
    )
    == "decisions_occurrences_last_failure"
  let untriggered = kit.tag("untriggered")
  let port = decisions_postgres.port(env.store)
  assert kit.own(
      env,
      port.append(_, kit.key_of(untriggered), pending, [
        Stored(1, at, "expected", "{}"),
      ]),
    )
    == Error(
      decisions_postgres.OwnFailed(store.Conflict(
        "the record's first entry holds no trigger",
      )),
    )
  assert decisions_postgres.head(env.pool, kit.key_of(untriggered)) == Ok(None)
  let valid = kit.tag("valid")
  assert append_head(env, valid, pending) == "accepted"
  assert decisions_postgres.head(env.pool, kit.key_of(valid))
    == Ok(Some(pending))
}
