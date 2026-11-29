//// Bundles over PostgreSQL: the members of a bundle settle from many
//// connections at once while the Grind settlement worker hands each
//// notice to the point's follower, and every bundle starts exactly one
//// follow-on, while a validator races an added member against the
//// bundle's close. The schema keeps a bundle's columns consistent, the port
//// bounds its key, and the version 1 append still writes for a node that
//// has not been upgraded yet.

import decisions.{type Composition, Gated}
import decisions/store.{Head, Stored}
import decisions/vocabulary.{Approve, Reason, Reject}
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

/// What follows a bundle: once its composition and every member have
/// settled, recommend the payout under a key derived from the bundle.
fn follow(
  items: decisions.Desk(String, decisions_postgres.Tx),
  payout: decisions.Desk(String, decisions_postgres.Tx),
  tx: decisions_postgres.Tx,
  report: String,
) -> Result(Nil, decisions.HandlerFailure) {
  use found <- result.try(
    decisions.members(items, tx, bundle: report)
    |> result.map_error(decisions.DeskRefused),
  )
  case decisions.is_complete(found) {
    False -> Ok(Nil)
    True ->
      decisions.recommend_once(
        payout,
        tx,
        key: "payout:" <> report,
        proposal: kit.proposal(
          decisions.name(decisions.point_of(payout)),
          kit.ana,
        ),
      )
      |> result.replace(Nil)
      |> result.map_error(decisions.DeskRefused)
  }
}

/// The line point's follower: a line names its bundle.
fn follower(
  items: decisions.Desk(String, decisions_postgres.Tx),
  payout: decisions.Desk(String, decisions_postgres.Tx),
) -> decisions_postgres.Follower {
  #(decisions.name(decisions.point_of(items)), fn(tx, id) {
    use known <- result.try(
      decisions.read(items, tx, occurrence: id)
      |> result.map_error(decisions.DeskRefused),
    )
    case known.bundle {
      None -> Ok(Nil)
      Some(bundle) -> follow(items, payout, tx, vocabulary.bundle_key(bundle))
    }
  })
}

/// The composition point's follower: a composition names its bundle too.
fn composition_follower(
  composing: decisions.Desk(Composition, decisions_postgres.Tx),
  items: decisions.Desk(String, decisions_postgres.Tx),
  payout: decisions.Desk(String, decisions_postgres.Tx),
) -> decisions_postgres.Follower {
  #(decisions.name(decisions.point_of(composing)), fn(tx, id) {
    use known <- result.try(
      decisions.read(composing, tx, occurrence: id)
      |> result.map_error(decisions.DeskRefused),
    )
    case known.bundle {
      None -> Ok(Nil)
      Some(bundle) -> follow(items, payout, tx, vocabulary.bundle_key(bundle))
    }
  })
}

fn composition_desk(
  store: decisions_postgres.Store,
  name: String,
) -> decisions.Desk(Composition, decisions_postgres.Tx) {
  decisions.desk(
    decisions.composition_point(name),
    drives: fn(_) {
      Gated(name: "reports", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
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

fn open_composition(composing, tx, report) {
  decisions.open(
    composing,
    tx,
    occurrence: decisions.composition_key(report),
    by: kit.finance("bia"),
    latest: fn(ref) { ref.revision },
  )
}

/// Every bundle's lines and composition settle from many connections at
/// once, and in every other bundle a validator races an added line
/// against the close.
pub fn each_bundle_starts_exactly_one_payout_test() {
  let #(name, store) = kit.store()
  let items = kit.spec("bundle_line")
  let payout = kit.Spec(..kit.spec("bundle_payout"), policy: kit.proceed())
  let report = kit.tag("bundle_report")
  let store =
    decisions_postgres.following(store, items.name)
    |> decisions_postgres.following(report)
  let composing = composition_desk(store, report)
  let item_desk = kit.desk(store, items)
  let payout_desk = kit.desk(store, payout)
  let options =
    kit.Options(
      ..kit.delivering(),
      concurrency: 20,
      pool_size: 40,
      deadline: duration.seconds(8),
    )
  use env <- kit.run(name, store, options, [], [
    follower(item_desk, payout_desk),
    composition_follower(composing, item_desk, payout_desk),
  ])
  let size = 5
  let bundles = list.map(kit.int_range(40), fn(_) { kit.tag("report") })
  let ids =
    list.flat_map(bundles, fn(bundle) {
      let assert Ok(admitted) =
        kit.tx(env, decisions.recommend_bundle(
          item_desk,
          _,
          bundle:,
          composed_at: composing,
          items: list.map(kit.int_range(size), fn(n) {
            #(item("l" <> int.to_string(n)), kit.proposal(items.name, kit.ana))
          }),
        ))
      list.map(admitted, fn(known) { known.id })
    })
  let decide =
    list.index_map(ids, fn(id, n) {
      fn() {
        let verdict = case n % 3 {
          0 -> Reject(Reason("no", None))
          _ -> Approve
        }
        decide_until_done(env, item_desk, id, verdict)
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
              use card <- result.try(open_composition(composing, tx, bundle))
              decisions.close_bundle(composing, tx, card)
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
              use card <- result.try(open_composition(composing, tx, pair.0))
              decisions.add_member(
                item_desk,
                tx,
                to: card,
                composed_at: composing,
                item: item("extra"),
                // The test tool reads its point from the output.
                output: items.name <> "@extra",
                signals: [],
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
          Ok(known) -> decide_until_done(env, item_desk, known.id, Approve)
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
        [
          pog.text(items.name),
          pog.text(decisions.name(decisions.point_of(composing))),
        ],
      )
      == 0
      && kit.effects(env.db, payout.name) == list.length(bundles)
    })
  // Exactly one payout per bundle, under its own key, each once the
  // bundle was complete.
  list.each(bundles, fn(bundle) {
    assert count(env, "SELECT count(*) FROM test_effects WHERE key = $1", [
        pog.text("release:payout:" <> bundle),
      ])
      == 1
    let assert Ok(found) = kit.tx(env, decisions.members(item_desk, _, bundle:))
    assert decisions.is_complete(found)
  })
  assert kit.effects(env.db, payout.name) == list.length(bundles)
  assert count(
      env,
      "SELECT count(*) FROM decisions_settled
       WHERE set_aside_at IS NOT NULL AND point IN ($1, $2, $3)",
      [
        pog.text(items.name),
        pog.text(payout.name),
        pog.text(decisions.name(decisions.point_of(composing))),
      ],
    )
    == 0
  kit.check(env, [item_desk, payout_desk])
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
      head(kit.tag("p"), Some(bundle_of(long, 1))),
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
      head(kit.tag("p"), Some(bundle_of(kit.tag("b"), 2))),
      recommended(),
    ))
  let violated = fn(sql) {
    case pog.query(sql) |> pog.parameter(pog.text(id)) |> pog.execute(env.db) {
      Ok(_) -> "accepted"
      Error(pog.ConstraintViolated(constraint:, ..)) -> constraint
      Error(error) -> string.inspect(error)
    }
  }
  assert violated(
      "UPDATE decisions_occurrences SET bundle_size = NULL WHERE id = $1",
    )
    == "decisions_occurrences_bundle"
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
  let bundle = bundle_of(kit.tag("b"), 3)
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

fn bundle_of(key: String, size: Int) -> vocabulary.Bundle {
  let assert Ok(made) = vocabulary.bundle(key:, size:)
  made
}

/// A bundle item from a name the test knows holds no slash.
fn item(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}
