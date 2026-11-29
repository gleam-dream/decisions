//// Bundles over PostgreSQL: the commands of many plans are decided, the
//// plans approved, and commands added, from many connections at once,
//// while the Grind settlement worker hands every notice to the library's
//// follower; each plan is released exactly once with the commands kept.
//// The schema keeps a head's bundle columns consistent and lets a new row
//// name its bundle by key alone, the port bounds its key, reads a record
//// without a lock, and the version 1 append still writes for a node that
//// has not been upgraded yet.

import decisions.{type BundleDesk, Gated}
import decisions/occurrence
import decisions/store.{Head, Stored}
import decisions/testing
import decisions/vocabulary.{type Item, Approve, Reason, Reject}
import decisions/wire
import decisions_postgres
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import kit
import pog

fn count(env: kit.Env, sql: String, params: List(pog.Value)) -> Int {
  kit.scalar(env.db, sql, params, decode.int)
}

type Plans =
  BundleDesk(List(#(Item, String)), decisions_postgres.Tx)

fn payload_text(payload: List(#(Item, String))) -> String {
  list.map(payload, fn(pair) { vocabulary.item_name(pair.0) <> ":" <> pair.1 })
  |> string.join(",")
}

/// A plan desk whose tool writes one effect row per release, its key the
/// release key followed by the commands it ran.
fn plan_desk(
  store: decisions_postgres.Store,
  name: String,
  items: String,
) -> Plans {
  decisions.plan_desk(
    decisions.bundle_point(name),
    items: decisions.point(items, wire.text()),
    items_under: fn(_) { Ok(kit.ask()) },
    drives: fn(_) {
      Gated(
        name: "plans",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          pog.query(
            "INSERT INTO test_effects (occurrence, key, point) VALUES ($1, $2, $3)",
          )
          |> pog.parameter(pog.text(decisions.occurrence_of(released)))
          |> pog.parameter(pog.text(
            decisions.key(released)
            <> "|"
            <> payload_text(decisions.output(released)),
          ))
          |> pog.parameter(pog.text(name))
          |> pog.execute(decisions_postgres.connection(tx))
          |> result.replace(Nil)
          |> result.map_error(fn(error) {
            vocabulary.Refuse(string.inspect(error))
          })
        },
      )
    },
    under: fn(_) { Ok(kit.ask()) },
    over: decisions_postgres.port(store),
  )
}

/// Run `body` until it is not contended; `done` says which refusals end
/// it as expected.
fn until_done(
  env: kit.Env,
  what: String,
  body: fn(decisions_postgres.Tx) -> Result(a, decisions.Refusal),
  done: fn(decisions.Refusal) -> Bool,
) -> Result(a, Nil) {
  case kit.tx(env, body) {
    Ok(value) -> Ok(value)
    Error(decisions_postgres.Contended(_)) -> until_done(env, what, body, done)
    Error(decisions_postgres.Refused(refusal)) ->
      case done(refusal) {
        True -> Error(Nil)
        False -> panic as { what <> ": " <> string.inspect(refusal) }
      }
    Error(other) -> panic as { what <> ": " <> string.inspect(other) }
  }
}

fn decide_until_done(env, desk, id, verdict) -> Nil {
  let _ =
    until_done(
      env,
      "deciding " <> id,
      kit.open_and_decide(desk, _, id, kit.finance("bia"), verdict),
      fn(_) { False },
    )
  Nil
}

fn open_plan(plans: Plans, tx, bundle) {
  decisions.open_plan(
    plans,
    tx,
    bundle:,
    by: kit.finance("bia"),
    latest: fn(ref) { ref.revision },
  )
}

/// Every plan's commands are decided, every plan approved, and in every
/// other plan a validator races an added command against the close, from
/// many connections at once; the settlement worker delivers every notice
/// to the library's follower.
pub fn each_plan_is_released_once_test() {
  let #(name, store) = kit.store()
  let items = kit.tag("plan_command")
  let plan = kit.tag("plan")
  let store =
    decisions_postgres.following(store, items)
    |> decisions_postgres.following(plan)
  let plans = plan_desk(store, plan, items)
  let commands = decisions.items_of(plans)
  let options =
    kit.Options(
      ..kit.delivering(),
      concurrency: 20,
      pool_size: 40,
      deadline: duration.seconds(8),
    )
  use env <- kit.run(name, store, options, [], [
    #(items, decisions.follower(plans)),
    #(plan, decisions.follower(plans)),
  ])
  let size = 5
  let bundles = list.map(kit.int_range(40), fn(_) { kit.tag("deploy") })
  let ids =
    list.flat_map(bundles, fn(bundle) {
      let assert Ok(_) =
        kit.tx(env, decisions.propose(
          plans,
          _,
          key: bundle,
          items: list.map(kit.int_range(size), fn(n) {
            #(item("c" <> int.to_string(n)), kit.proposal(items, kit.ana))
          }),
        ))
      list.map(kit.int_range(size), fn(n) { bundle <> "/c" <> int.to_string(n) })
    })
  let decide =
    list.index_map(ids, fn(id, n) {
      fn() {
        let verdict = case n % 3 {
          0 -> Reject(Reason("no", None))
          _ -> Approve
        }
        decide_until_done(env, commands, id, verdict)
      }
    })
  let close =
    list.map(bundles, fn(bundle) {
      fn() {
        let _ =
          until_done(
            env,
            "closing " <> bundle,
            fn(tx) {
              use card <- result.try(open_plan(plans, tx, bundle))
              decisions.close(plans, tx, card, decisions.ApprovePlan)
            },
            fn(_) { False },
          )
        Nil
      }
    })
  let add =
    list.index_map(bundles, fn(bundle, n) { #(bundle, n) })
    |> list.filter(fn(pair) { pair.1 % 2 == 0 })
    |> list.map(fn(pair) {
      fn() {
        let added =
          until_done(
            env,
            "adding to " <> pair.0,
            fn(tx) {
              use card <- result.try(open_plan(plans, tx, pair.0))
              decisions.revise(
                plans,
                tx,
                card,
                decisions.Add(
                  item("extra"),
                  at: decisions.AtEnd,
                  output: decisions.addition("extra command", signals: []),
                ),
              )
            },
            // Closed first: refused as closed, or the card no longer opens.
            fn(refusal) {
              case refusal {
                decisions.BadBundle(fault: decisions.Closed, ..)
                | decisions.NotAwaiting
                | decisions.AlreadyDecided(_) -> True
                _ -> False
              }
            },
          )
        case added {
          Ok(_) -> decide_until_done(env, commands, pair.0 <> "/extra", Approve)
          Error(Nil) -> Nil
        }
      }
    })
  let work = list.flatten([decide, close, add])
  let _ =
    kit.race(list.length(work), 120_000, fn(n) {
      let assert Ok(run) = list.drop(work, n) |> list.first
      process.sleep(int.random(200))
      run()
    })
  let assert True =
    kit.eventually(60_000, fn() {
      count(
        env,
        "SELECT count(*) FROM decisions_settled
         WHERE point IN ($1, $2) AND delivered_at IS NULL",
        [pog.text(items), pog.text(plan)],
      )
      == 0
      && kit.effects(env.db, plan) == list.length(bundles)
    })
  // Exactly one release per plan, with the commands its record kept.
  list.each(bundles, fn(bundle) {
    let assert Ok(expected) =
      kit.tx(env, fn(tx) {
        use read <- result.try(decisions.read_bundle(plans, tx, bundle:))
        use kept <- result.map(
          list.try_map(occurrence.standing(read.plan).0, fn(one) {
            use known <- result.map(decisions.read(
              commands,
              tx,
              occurrence: bundle <> "/" <> vocabulary.item_name(one),
            ))
            case known.status {
              occurrence.Released(final:, ..) -> [#(one, final)]
              _ -> []
            }
          }),
        )
        "release:"
        <> decisions.plan_key(bundle:)
        <> "|"
        <> payload_text(list.flatten(kept))
      })
    assert count(
        env,
        "SELECT count(*) FROM test_effects WHERE occurrence = $1",
        [
          pog.text(decisions.plan_key(bundle:)),
        ],
      )
      == 1
    assert count(env, "SELECT count(*) FROM test_effects WHERE key = $1", [
        pog.text(expected),
      ])
      == 1
  })
  assert count(
      env,
      "SELECT count(*) FROM decisions_settled
       WHERE set_aside_at IS NOT NULL AND point IN ($1, $2)",
      [pog.text(items), pog.text(plan)],
    )
    == 0
  let assert Ok(_) =
    decisions_postgres.transaction_with(env.pool, fn(tx) {
      testing.check(tx, decisions_postgres.inspection(), [
        testing.audit_plan(plans),
        testing.audit_record(commands),
      ])
      |> result.map_error(fn(violations) {
        decisions_postgres.Own(string.inspect(violations))
      })
    })
}

/// A transaction holding a record's lock does not block `entries`.
pub fn entries_reads_past_a_held_lock_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let port = decisions_postgres.port(env.store)
  let id = kit.tag("entries")
  let assert Ok(Nil) =
    kit.within(env, port.append(_, id, head(kit.tag("p"), None), recommended()))
  let holding = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      decisions_postgres.transaction(env.pool, fn(tx) {
        let assert Ok(_) = port.load(tx, id)
        process.send(holding, release)
        let _ = process.receive(release, 10_000)
        Ok(Nil)
      })
    Nil
  })
  let assert Ok(release) = process.receive(holding, 5000)
  let read = process.new_subject()
  process.spawn(fn() {
    process.send(read, kit.within(env, fn(tx) { port.entries(tx, id) }))
  })
  // The read finishes while the lock is still held.
  let found = process.receive(read, 2000)
  process.send(release, Nil)
  assert found == Ok(Ok(recommended()))
}

fn head(point: String, bundle: option.Option(vocabulary.Bundle)) -> store.Head {
  Head(
    point:,
    subject: kit.ana,
    status: store.Recommended,
    awaiting: [],
    due: None,
    arrived: wire.from_milliseconds(1_800_000_000_000),
    approved: [],
    may_not_decide: [],
    review_pending: False,
    bundle:,
  )
}

fn recommended() -> List(store.Stored) {
  [Stored(1, wire.from_milliseconds(1_800_000_000_000), "recommended", "{}")]
}

pub fn a_bundle_key_longer_than_an_id_is_refused_before_the_append_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let port = decisions_postgres.port(env.store)
  let long = string.repeat("k", decisions_postgres.max_name_bytes + 1)
  let id = kit.tag("long_bundle")
  let assert Error(store.Conflict(detail)) =
    kit.within(env, port.append(
      _,
      id,
      head(kit.tag("p"), Some(bundle_of(long))),
      recommended(),
    ))
  assert string.contains(detail, "the bundle key")
  assert count(env, "SELECT count(*) FROM decisions_occurrences WHERE id = $1", [
      pog.text(id),
    ])
    == 0
}

pub fn the_schema_keeps_a_bundle_whole_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let port = decisions_postgres.port(env.store)
  let id = kit.tag("raw_bundle")
  let assert Ok(Nil) =
    kit.within(env, port.append(
      _,
      id,
      head(kit.tag("p"), Some(bundle_of(kit.tag("b")))),
      recommended(),
    ))
  let violated = fn(sql) {
    case pog.query(sql) |> pog.parameter(pog.text(id)) |> pog.execute(env.db) {
      Ok(_) -> "accepted"
      Error(pog.ConstraintViolated(constraint:, ..)) -> constraint
      Error(error) -> string.inspect(error)
    }
  }
  // A key alone is a bundle as 0.4 writes it.
  assert violated(
      "UPDATE decisions_occurrences SET bundle_size = NULL WHERE id = $1",
    )
    == "accepted"
  assert violated(
      "UPDATE decisions_occurrences SET bundle_size = 2 WHERE id = $1",
    )
    == "accepted"
  assert violated(
      "UPDATE decisions_occurrences SET bundle_size = 0 WHERE id = $1",
    )
    == "decisions_occurrences_bundle"
  assert violated(
      "UPDATE decisions_occurrences SET bundle_key = NULL WHERE id = $1",
    )
    == "decisions_occurrences_bundle"
}

/// A node still on the previous release calls the version 1 append: it
/// still writes, and leaves the bundle columns empty.
pub fn the_version_1_append_still_writes_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let id = kit.tag("v1")
  let assert Ok(_) =
    pog.query(
      "SELECT decisions_append($1, 'v1.point', 'person', 'ana', 'recommended',
         '{}'::text[], '{}'::text[], '{}'::text[], NULL, 1800000000000, false,
         ARRAY[1], ARRAY[1800000000000]::bigint[], ARRAY['recommended'],
         ARRAY['{}'])",
    )
    |> pog.parameter(pog.text(id))
    |> pog.execute(env.db)
  let assert Ok(Some(written)) =
    kit.within(env, decisions_postgres.inspection().head(_, id))
  assert written.bundle == None
  assert written.status == store.Recommended
}

pub fn members_reads_a_bundle_in_id_order_across_points_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let port = decisions_postgres.port(env.store)
  let bundle = bundle_of(kit.tag("b"))
  let ids = [kit.tag("m-c"), kit.tag("m-a"), kit.tag("m-b")]
  list.index_map(ids, fn(id, n) {
    let assert Ok(Nil) =
      kit.within(env, port.append(
        _,
        id,
        head("point-" <> int.to_string(n % 2), Some(bundle)),
        recommended(),
      ))
  })
  let assert Ok(Nil) =
    kit.within(env, port.append(
      _,
      kit.tag("other"),
      head("point-0", None),
      recommended(),
    ))
  let assert Ok(found) =
    kit.within(env, port.members(_, vocabulary.bundle_key(bundle)))
  assert list.map(found, fn(pair) { pair.0 }) == list.sort(ids, string.compare)
  assert list.all(found, fn(pair) { { pair.1 }.bundle == Some(bundle) })
}

fn bundle_of(key: String) -> vocabulary.Bundle {
  let assert Ok(made) = vocabulary.bundle(key:)
  made
}

/// A bundle item from a name the test knows holds no slash.
fn item(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}
