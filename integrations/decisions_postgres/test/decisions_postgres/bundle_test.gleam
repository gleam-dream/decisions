//// A bundle over PostgreSQL: an occurrence whose output is an ordered list
//// of named commands is recommended, judged with `decide_bundle` and
//// released through the real store, so the bundle codec and the item
//// reasons of the `decided` entry are written and read back there. The
//// store writes at schema version 2 as at version 3, and migration 3 keeps
//// a head a 0.3 node wrote with its bundle columns set.

import decisions.{type Bundled, type Desk, Gated}
import decisions/bundle.{type Bundle}
import decisions/entry
import decisions/occurrence
import decisions/testing
import decisions/vocabulary.{
  Manifest, Reason, Recommendation, RuleFired, Rules, Trigger,
}
import decisions/wire
import decisions_postgres.{type Tx}
import decisions_postgres/internal/migrations
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kit
import pog

fn named(name: String) -> vocabulary.Item {
  let assert Ok(item) = vocabulary.item(name:)
  item
}

fn plan(items: List(#(String, String))) -> Bundle(String) {
  let assert Ok(made) =
    bundle.new(list.map(items, fn(pair) { #(named(pair.0), pair.1) }))
  made
}

/// A bundle point that asks finance; its tool records the released list
/// as one effect row.
fn desk(env: kit.Env, name: String) -> Desk(Bundle(String), Bundled, Tx) {
  decisions.desk(
    decisions.bundle_point(name, of: wire.text()),
    drives: fn(_) {
      Gated(
        name: "deployer",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          let listed =
            bundle.items(decisions.output(released))
            |> list.map(fn(item) {
              vocabulary.item_name(item.0) <> "=" <> item.1
            })
            |> string.join(",")
          pog.query(
            "INSERT INTO test_effects (occurrence, key, point) VALUES ($1, $2, $3)",
          )
          |> pog.parameter(pog.text(decisions.occurrence_of(released)))
          |> pog.parameter(pog.text(listed))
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
    over: decisions_postgres.port(env.store),
  )
}

fn proposal(output: Bundle(String)) -> decisions.Proposal(Bundle(String)) {
  decisions.proposal(
    trigger: Trigger("build", kit.tag("build")),
    about: kit.ana,
    context: Manifest(refs: [], renderer: "deploy-1"),
    recommending: Recommendation(
      output:,
      by: Rules("deploy-model", "1"),
      explanation: RuleFired("plan"),
      signals: [],
      reads: [],
    ),
  )
}

fn judge(
  env: kit.Env,
  desk: Desk(Bundle(String), Bundled, Tx),
  id: String,
  final: Bundle(String),
  reasons: List(#(String, String)),
) {
  kit.tx(env, fn(tx) {
    use card <- result.try(
      decisions.open(
        desk,
        tx,
        occurrence: id,
        by: kit.finance("bia"),
        latest: fn(ref) { ref.revision },
      ),
    )
    decisions.decide_bundle(
      desk,
      tx,
      card,
      final:,
      reasons: list.map(reasons, fn(pair) {
        #(named(pair.0), Reason(pair.1, None))
      }),
    )
  })
}

fn invariants(env: kit.Env, desk: Desk(Bundle(String), Bundled, Tx)) -> Nil {
  let checked =
    decisions_postgres.transaction_with(env.pool, fn(tx) {
      testing.check(tx, decisions_postgres.inspection(), [
        testing.audit_record(desk),
      ])
      |> result.map_error(decisions_postgres.Own)
    })
  case checked {
    Ok(_) -> Nil
    Error(failed) -> panic as string.inspect(failed)
  }
}

pub fn a_bundle_round_trips_through_the_store_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let point = kit.tag("deploy_plan")
  let desk = desk(env, point)
  let id = kit.tag("deploy-9")
  let recommended =
    plan([#("migrate", "migrate"), #("build", "build"), #("deploy", "deploy")])
  let final =
    plan([
      #("migrate", "migrate"),
      #("build", "build --release"),
      #("smoke", "smoke"),
    ])
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(recommended),
    ))
  let assert Ok(_) =
    judge(env, desk, id, final, [
      #("build", "needs the release flag"),
      #("deploy", "deploys tomorrow"),
      #("smoke", "missed the smoke test"),
    ])
  // Read back from the database in a transaction of its own.
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, id))
  let assert occurrence.Released(final: released, ..) = known.status
  assert released == final
  assert known.recommendation.output == recommended
  assert occurrence.item_reasons(known)
    == [
      occurrence.ItemReason(
        "bia",
        named("build"),
        Reason("needs the release flag", None),
      ),
      occurrence.ItemReason(
        "bia",
        named("deploy"),
        Reason("deploys tomorrow", None),
      ),
      occurrence.ItemReason(
        "bia",
        named("smoke"),
        Reason("missed the smoke test", None),
      ),
    ]
  let assert [entry.Decided(reasons:, ..)] =
    list.filter_map(known.entries, fn(e) {
      case e.event {
        entry.Decided(..) -> Ok(e.event)
        _ -> Error(Nil)
      }
    })
  assert list.length(reasons) == 3
  // The tool received the final list, once.
  assert kit.scalar(
      env.db,
      "SELECT string_agg(key, ';') FROM test_effects WHERE occurrence = $1",
      [pog.text(id)],
      decode.string,
    )
    == "migrate=migrate,build=build --release,smoke=smoke"
  invariants(env, desk)
}

/// The store writes before and after migration 3, so every node is
/// upgraded first and the migration applied after. Here a database is put
/// back at version 2, an occurrence is recommended there and its head
/// given the bundle a 0.3 node would have written; after migration 3 the
/// head and the record are read and the occurrence is judged and released.
pub fn the_store_writes_at_schema_version_2_and_after_migration_3_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let assert Ok(third) =
    list.find(migrations.all(), fn(migration) { migration.version == 3 })
  let assert Ok(Nil) =
    pog.transaction(env.db, fn(tx) {
      list.try_each(third.down, fn(statement) {
        pog.query(statement) |> pog.execute(tx)
      })
    })
  let point = kit.tag("deploy_plan")
  let desk = desk(env, point)
  let id = kit.tag("deploy-old")
  let recommended = plan([#("build", "build")])
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(recommended),
    ))
  let assert Ok(_) =
    pog.query(
      "UPDATE decisions_occurrences SET bundle_key = 'report-7', bundle_size = 3
       WHERE id = $1",
    )
    |> pog.parameter(pog.text(id))
    |> pog.execute(env.db)
  assert decisions_postgres.migrate(env.pool) == Ok(Nil)
  let assert Ok(Some(head)) =
    kit.within(env, decisions_postgres.inspection().head(_, id))
  assert head.point == point
  let assert Ok(judged) = judge(env, desk, id, recommended, [])
  let assert occurrence.Released(..) = judged.status
  invariants(env, desk)
}
