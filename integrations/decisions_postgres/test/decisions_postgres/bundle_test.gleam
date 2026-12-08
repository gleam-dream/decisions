//// A bundle over PostgreSQL: an occurrence whose output is an ordered list
//// of named commands is recommended, judged with `decide_bundle` and
//// released through the real store, so the bundle codec and the item
//// reasons of the `decided` entry are written and read back there. The
//// store writes at schema version 2 as at version 3, and migration 3 keeps
//// a head a 0.3 node wrote with its bundle columns set.

import decisions.{type Bundled, type Desk, type Ordinary, Gated}
import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/entry
import decisions/fact
import decisions/item_policy
import decisions/occurrence
import decisions/policy
import decisions/testing
import decisions/vocabulary.{
  Manifest, Reason, Recommendation, RuleFired, Rules, Trigger,
}
import decisions/wire
import decisions_postgres.{type Tx}
import decisions_postgres/internal/migrations
import gleam/dynamic/decode
import gleam/erlang/process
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
      reads: vocabulary.no_reads,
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
      bundle.whole(
        decisions.judging(card),
        final:,
        reasons: list.map(reasons, fn(pair) {
          #(named(pair.0), Reason(pair.1, None))
        }),
      ),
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

// -- Hand-over over PostgreSQL ---------------------------------------------------------

fn kind() -> fact.Key(String) {
  fact.text("kind")
}

/// The delegate point: finance judges one command; its result returns to
/// the bundle in the same transaction.
fn review(
  env: kit.Env,
  point: String,
  bundle_point: String,
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point(point, wire.text())
      |> decisions.allowing(vocabulary.ApproveRejectOrCorrect),
    drives: fn(_) {
      Gated(name: "return", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(kit.ask()) },
    over: decisions_postgres.port(env.store),
  )
  |> decisions.returning(with: fn(tx, sent) {
    decisions.returned(orders(env, bundle_point, point), tx, sent)
    |> result.map(fn(_) { Nil })
    |> result.map_error(decisions.DeskRefused)
  })
}

/// A bundle point whose replies are pre-approved and whose other commands
/// are the operators'; the operators may hand one to `review_point`.
fn orders(
  env: kit.Env,
  point: String,
  review_point: String,
) -> Desk(Bundle(String), Bundled, Tx) {
  let assert Ok(items) =
    item_policy.new(
      version: 1,
      rules: [
        item_policy.When(policy.is(kind(), "reply"), item_policy.PreApprove),
        item_policy.When(
          policy.is(kind(), "refund"),
          item_policy.HandTo(review_point),
        ),
      ],
      otherwise: item_policy.NeedsOperator,
    )
  decisions.desk(
    decisions.bundle_point(point, of: wire.text())
      |> decisions.hands_to(review_point)
      |> decisions.item_fact(kind(), fn(command) {
        string.split(command, " ") |> list.first |> result.unwrap("")
      }),
    drives: fn(_) {
      Gated(name: "sender", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      policy.new(
        version: 1,
        rules: [
          policy.When(
            policy.below(fact.pending(), 1.0),
            policy.Proceed(policy.Never, None),
          ),
        ],
        otherwise: policy.AnyoneHolding("ops"),
      )
      |> result.replace_error("malformed")
    },
    over: decisions_postgres.port(env.store),
  )
  |> decisions.item_policy(under: fn(_) { Ok(items) })
  |> decisions.handing_over(
    hand: fn(tx, h) {
      decisions.take(review(env, review_point, point), tx, h)
      |> result.map(fn(_) { Nil })
      |> result.map_error(decisions.DeskRefused)
    },
    recall: fn(tx, r) {
      decisions.recall(review(env, review_point, point), tx, r)
      |> result.map_error(decisions.DeskRefused)
    },
  )
}

pub fn a_hand_over_and_its_return_round_trip_through_the_store_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let point = kit.tag("orders")
  let review_point = kit.tag("invoice_review")
  let desk = orders(env, point, review_point)
  let id = kit.tag("order")
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(
        plan([#("reply", "reply thanks"), #("invoice", "invoice 1200")]),
      ),
    ))
  // The operator hands the invoice to finance.
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          desk,
          tx,
          occurrence: id,
          by: vocabulary.Validator("oscar", ["ops"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.decide_bundle(
        desk,
        tx,
        card,
        decisions.judging(card)
          |> bundle.hand_over(named("invoice"), to: review_point),
      )
    })
  let assert Ok(waiting) = kit.tx(env, decisions.read(desk, _, id))
  assert waiting.status == occurrence.WaitingForReturns
  // Finance corrects the invoice; the bundle's next wake-up releases it.
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          review(env, review_point, point),
          tx,
          occurrence: id <> "/invoice/1",
          by: kit.finance("bia"),
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.decide(
        review(env, review_point, point),
        tx,
        card,
        vocabulary.Correct("invoice 1150", Reason("contract discount", None)),
      )
    })
  // The return only recorded; the bundle's next wake-up asks and releases.
  let assert Ok(_) = kit.tx(env, decisions.wake(desk, _, occurrence: id))
  // Read back from the database in a transaction of its own.
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, id))
  let assert occurrence.Released(final:, ..) = known.status
  assert final
    == plan([#("reply", "reply thanks"), #("invoice", "invoice 1150")])
  assert list.map(known.entries, fn(e) { entry.kind(e.event) })
    == [
      "recommended", "policy_applied", "opened", "handed_over", "returned",
      "policy_applied", "released",
    ]
  assert occurrence.item_states(known)
    == [
      #("reply", occurrence.PreJudged(item_policy.PreApprove)),
      #(
        "invoice",
        occurrence.ByDelegate(point: review_point, by: Some("bia"), kept: True),
      ),
    ]
  invariants(env, desk)
}

pub fn a_bundle_rejected_while_an_item_is_out_recalls_it_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let point = kit.tag("orders")
  let review_point = kit.tag("refund_review")
  let desk = orders(env, point, review_point)
  let id = kit.tag("order")
  // The refund goes to its delegate point at admission; the invoice needs
  // the operators.
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(
        plan([#("refund", "refund 80"), #("invoice", "invoice 1200")]),
      ),
    ))
  let assert Ok(waiting) = kit.tx(env, decisions.read(desk, _, id))
  assert occurrence.outstanding(waiting) == [#("refund", review_point)]
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          desk,
          tx,
          occurrence: id,
          by: vocabulary.Validator("oscar", ["ops"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.reject_bundle(
        desk,
        tx,
        card,
        reason: Reason("wrong customer", None),
        reasons: [],
      )
    })
  let assert Ok(recalled) =
    kit.tx(env, decisions.read(
      review(env, review_point, point),
      _,
      id <> "/refund/1",
    ))
  assert recalled.status == occurrence.Expired(ending.Recalled)
  assert decisions.return_of(recalled) == None
  invariants(env, desk)
}

fn outcome(result: Result(a, decisions_postgres.Failure)) -> String {
  case result {
    Ok(_) -> "committed"
    Error(decisions_postgres.Contended(_)) -> "contended"
    Error(failure) -> decisions_postgres.describe(failure)
  }
}

/// A return locks the delegate occurrence and then its bundle; a recall
/// locks the bundle and then the delegate. The two orders are opposite, so
/// a return and a recall can each hold what the other waits for. Neither
/// waits for ever: PostgreSQL ends one of them as contention, which is safe
/// to run again, and the other commits.
///
/// Here the worst case is forced. Each transaction takes its first lock,
/// waits until the other holds its own, and only then runs the verb that
/// needs the second.
pub fn a_return_and_a_recall_that_meet_end_one_as_contention_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let point = kit.tag("orders")
  let review_point = kit.tag("review")
  let desk = orders(env, point, review_point)
  let finance = review(env, review_point, point)
  let id = kit.tag("order")
  // The refund is handed over at admission; the invoice needs the operators.
  let assert Ok(_) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(
        plan([#("refund", "refund 80"), #("invoice", "invoice 1200")]),
      ),
    ))
  let refund = id <> "/refund/1"
  let locked = process.new_subject()
  let results = process.new_subject()
  let run = fn(work: fn(fn() -> Nil) -> String) {
    process.spawn(fn() {
      let go = process.new_subject()
      let meet = fn() {
        process.send(locked, go)
        let _ = process.receive(go, 30_000)
        Nil
      }
      process.send(results, work(meet))
    })
  }
  // The return: finance holds the delegate, then approves it.
  run(fn(meet) {
    outcome(
      kit.tx(env, fn(tx) {
        use card <- result.try(
          decisions.open(
            finance,
            tx,
            occurrence: refund,
            by: vocabulary.Validator("bia", ["finance"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        meet()
        decisions.decide(finance, tx, card, vocabulary.Approve)
      }),
    )
  })
  // The recall: an operator holds the bundle, then rejects it.
  run(fn(meet) {
    outcome(
      kit.tx(env, fn(tx) {
        use card <- result.try(
          decisions.open(
            desk,
            tx,
            occurrence: id,
            by: vocabulary.Validator("oscar", ["ops"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        meet()
        decisions.reject_bundle(
          desk,
          tx,
          card,
          reason: Reason("wrong customer", None),
          reasons: [],
        )
      }),
    )
  })
  // Both hold their first lock; let both go for the second.
  let assert Ok(first) = process.receive(locked, 10_000)
  let assert Ok(second) = process.receive(locked, 10_000)
  process.send(first, Nil)
  process.send(second, Nil)
  let assert Ok(one) = process.receive(results, 30_000)
  let assert Ok(other) = process.receive(results, 30_000)
  // Neither hung: one committed, and the other ended as contention.
  assert list.sort([one, other], string.compare) == ["committed", "contended"]
  // Whichever committed, the two records agree.
  let assert Ok(order) = kit.tx(env, decisions.read(desk, _, id))
  let assert Ok(judged) = kit.tx(env, decisions.read(finance, _, refund))
  case order.status {
    // The recall won: the delegate was expired with the bundle.
    occurrence.Rejected(..) -> {
      assert judged.status == occurrence.Expired(ending.Recalled)
    }
    // The return won: the bundle holds it and waits for its wake-up.
    _ -> {
      let assert occurrence.Released(..) = judged.status
      assert order.status == occurrence.WaitingForReturns
      assert occurrence.outstanding(order) == []
    }
  }
  // The one that lost is safe to run again: it finds the other's result.
  let assert Error(decisions_postgres.Refused(_)) = case order.status {
    occurrence.Rejected(..) ->
      kit.tx(env, fn(tx) {
        use card <- result.try(
          decisions.open(
            finance,
            tx,
            occurrence: refund,
            by: vocabulary.Validator("bia", ["finance"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        decisions.decide(finance, tx, card, vocabulary.Approve)
        |> result.replace(Nil)
      })
    _ ->
      kit.tx(env, fn(tx) {
        use card <- result.try(
          decisions.open(
            desk,
            tx,
            occurrence: id,
            by: vocabulary.Validator("oscar", ["ops"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        decisions.reject_bundle(
          desk,
          tx,
          card,
          reason: Reason("wrong customer", None),
          reasons: [],
        )
        |> result.replace(Nil)
      })
  }
  invariants(env, desk)
}

/// The schema keeps an id of at most 255 bytes. A bundle whose key is
/// that long still hands an item over: the delegate's key is bounded, and
/// the hand-over, the return and the release all commit.
pub fn a_bundle_with_the_longest_key_hands_an_item_over_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let point = kit.tag("orders")
  let review_point = kit.tag("review")
  let desk = orders(env, point, review_point)
  let finance = review(env, review_point, point)
  let tag = kit.tag("order")
  let id = tag <> string.repeat("k", 255 - string.byte_size(tag))
  assert string.byte_size(id) == 255
  // The refund is handed over at admission.
  let assert Ok(waiting) =
    kit.tx(env, decisions.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(
        plan([#("reply", "reply thanks"), #("refund", "refund 80")]),
      ),
    ))
  assert occurrence.outstanding(waiting) == [#("refund", review_point)]
  let refund =
    kit.scalar(
      env.db,
      "SELECT id FROM decisions_occurrences WHERE point = $1",
      [pog.text(review_point)],
      decode.string,
    )
  assert string.byte_size(refund) <= 255
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          finance,
          tx,
          occurrence: refund,
          by: vocabulary.Validator("bia", ["finance"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      decisions.decide(finance, tx, card, vocabulary.Approve)
    })
  let assert Ok(_) = kit.tx(env, decisions.wake(desk, _, occurrence: id))
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, id))
  let assert occurrence.Released(final:, ..) = known.status
  assert final == plan([#("reply", "reply thanks"), #("refund", "refund 80")])
  invariants(env, desk)
}
