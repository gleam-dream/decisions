//// A bundle over PostgreSQL: an occurrence whose output is an ordered list
//// of named commands is recommended, judged with `decide_bundle` and
//// released through the real store, so the bundle codec and the item reasons
//// of the `decided` entry are written and read back there.

import decisions.{type Bundled, type Desk, type Ordinary, Gated}
import decisions/bundle.{type Bundle}
import decisions/ending
import decisions/entry
import decisions/fact
import decisions/item_policy
import decisions/occurrence
import decisions/policy
import decisions/store
import decisions/testing
import decisions/vocabulary.{
  Manifest, Reason, Recommendation, RuleFired, Rules, Trigger,
}
import decisions/wire
import decisions_postgres.{type Tx}
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kit
import pog
import support/policies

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
          |> pog.parameter(
            pog.text(decisions.key_to_string(decisions.occurrence_of(released))),
          )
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

fn proposal(output: Bundle(String)) -> kit.Proposed(Bundle(String)) {
  kit.propose(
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
        occurrence: kit.key_of(id),
        by: kit.finance("bia"),
        latest: fn(ref) { ref.revision },
      ),
    )
    kit.answer(
      desk,
      tx,
      decisions.with_judgment(
        card,
        bundle.whole(
          decisions.judging(card),
          final:,
          reasons: list.map(reasons, fn(pair) {
            #(named(pair.0), Reason(pair.1, None))
          }),
        ),
      ),
    )
  })
}

fn invariants(env: kit.Env, desk: Desk(Bundle(String), Bundled, Tx)) -> Nil {
  let checked =
    kit.own_as_text(env, fn(tx) {
      testing.check(tx, decisions_postgres.inspection(), [
        testing.audit_record(desk),
      ])
      |> result.map_error(string.inspect)
    })
  case checked {
    Ok(_) -> Nil
    Error(failed) -> panic as failed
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
    kit.tx(env, kit.recommend_once(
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
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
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
      |> decisions.superseded_by("closed")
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
    kit.tx(env, kit.recommend_once(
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
          occurrence: kit.key_of(id),
          by: vocabulary.Validator("oscar", ["ops"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      kit.answer(
        desk,
        tx,
        decisions.with_judgment(
          card,
          decisions.judging(card)
            |> bundle.hand_over(named("invoice"), to: review_point),
        ),
      )
    })
  let assert Ok(waiting) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  assert waiting.status == occurrence.WaitingForReturns
  // Finance corrects the invoice; the bundle's next wake-up releases it.
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          review(env, review_point, point),
          tx,
          occurrence: kit.key_of(id <> "/invoice/1"),
          by: kit.finance("bia"),
          latest: fn(ref) { ref.revision },
        ),
      )
      kit.answer(
        review(env, review_point, point),
        tx,
        decisions.with_verdict(
          card,
          vocabulary.Correct("invoice 1150", Reason("contract discount", None)),
        ),
      )
    })
  // The return only recorded; the bundle's next wake-up asks and releases.
  let assert Ok(_) =
    kit.tx(env, decisions.wake(desk, _, occurrence: kit.key_of(id)))
  // Read back from the database in a transaction of its own.
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  let assert occurrence.Released(final:, ..) = known.status
  assert final
    == plan([#("reply", "reply thanks"), #("invoice", "invoice 1150")])
  assert list.map(known.entries, fn(e) { entry.kind(e.event) })
    == [
      "expected", "recommended", "policy_applied", "opened", "handed_over",
      "returned", "policy_applied", "released",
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
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(
        plan([#("refund", "refund 80"), #("invoice", "invoice 1200")]),
      ),
    ))
  let assert Ok(waiting) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  assert occurrence.outstanding(waiting) == [#("refund", review_point)]
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          desk,
          tx,
          occurrence: kit.key_of(id),
          by: vocabulary.Validator("oscar", ["ops"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      kit.answer(
        desk,
        tx,
        decisions.with_rejection(
          card,
          reason: Reason("wrong customer", None),
          reasons: [],
        ),
      )
    })
  let assert Ok(recalled) =
    kit.tx(env, decisions.read(
      review(env, review_point, point),
      _,
      kit.key_of(id <> "/refund/1"),
    ))
  assert recalled.status == occurrence.Expired(ending.Recalled)
  assert decisions.return_of(recalled) == None
  invariants(env, desk)
}

fn outcome(result: Result(a, decisions.Refusal)) -> String {
  case result {
    Ok(_) -> "committed"
    Error(decisions.StoreFailed(store.Contended(_))) -> "contended"
    Error(refusal) -> decisions.describe(refusal)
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
    kit.tx(env, kit.recommend_once(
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
            occurrence: kit.key_of(refund),
            by: vocabulary.Validator("bia", ["finance"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        meet()
        kit.answer(
          finance,
          tx,
          decisions.with_verdict(card, vocabulary.Approve),
        )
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
            occurrence: kit.key_of(id),
            by: vocabulary.Validator("oscar", ["ops"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        meet()
        kit.answer(
          desk,
          tx,
          decisions.with_rejection(
            card,
            reason: Reason("wrong customer", None),
            reasons: [],
          ),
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
  let assert Ok(order) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  let assert Ok(judged) =
    kit.tx(env, decisions.read(finance, _, kit.key_of(refund)))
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
  let assert Error(refusal) = case order.status {
    occurrence.Rejected(..) ->
      kit.tx(env, fn(tx) {
        use card <- result.try(
          decisions.open(
            finance,
            tx,
            occurrence: kit.key_of(refund),
            by: vocabulary.Validator("bia", ["finance"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        kit.answer(
          finance,
          tx,
          decisions.with_verdict(card, vocabulary.Approve),
        )
        |> result.replace(Nil)
      })
    _ ->
      kit.tx(env, fn(tx) {
        use card <- result.try(
          decisions.open(
            desk,
            tx,
            occurrence: kit.key_of(id),
            by: vocabulary.Validator("oscar", ["ops"]),
            latest: fn(ref) { ref.revision },
          ),
        )
        kit.answer(
          desk,
          tx,
          decisions.with_rejection(
            card,
            reason: Reason("wrong customer", None),
            reasons: [],
          ),
        )
        |> result.replace(Nil)
      })
  }
  assert decisions.disposition(refusal) == decisions.Drop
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
  let id =
    tag
    <> string.repeat("k", 255 - bit_array.byte_size(bit_array.from_string(tag)))
  assert bit_array.byte_size(bit_array.from_string(id)) == 255
  // The refund is handed over at admission.
  let assert Ok(waiting) =
    kit.tx(env, kit.recommend_once(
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
  assert bit_array.byte_size(bit_array.from_string(refund)) <= 255
  let assert Ok(_) =
    kit.tx(env, fn(tx) {
      use card <- result.try(
        decisions.open(
          finance,
          tx,
          occurrence: kit.key_of(refund),
          by: vocabulary.Validator("bia", ["finance"]),
          latest: fn(ref) { ref.revision },
        ),
      )
      kit.answer(finance, tx, decisions.with_verdict(card, vocabulary.Approve))
    })
  let assert Ok(_) =
    kit.tx(env, decisions.wake(desk, _, occurrence: kit.key_of(id)))
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  let assert occurrence.Released(final:, ..) = known.status
  assert final == plan([#("reply", "reply thanks"), #("refund", "refund 80")])
  invariants(env, desk)
}

fn several() -> fact.Key(Bool) {
  fact.flag("several")
}

/// A bundle point whose policy denies every list of more than one item,
/// and asks finance about the others.
fn one_item_only(
  env: kit.Env,
  name: String,
) -> Desk(Bundle(String), Bundled, Tx) {
  let policy =
    policies.checked(
      version: 1,
      rules: [
        policy.When(
          policy.is(several(), True),
          policy.Deny(Reason("one_at_a_time", None)),
        ),
      ],
      otherwise: policy.AnyoneHolding("finance"),
    )
  decisions.desk(
    decisions.bundle_point(name, of: wire.text())
      |> decisions.fact(several(), fn(output) {
        list.length(bundle.items(output)) > 1
      }),
    drives: fn(_) {
      Gated(name: "deployer", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policy) },
    over: decisions_postgres.port(env.store),
  )
}

/// The verdict that adds a second item to the list on `card`.
fn add_an_item(card) {
  decisions.with_judgment(
    card,
    bundle.whole(
      decisions.judging(card),
      final: plan([#("api", "deploy api"), #("web", "deploy web")]),
      reasons: [#(named("web"), Reason("ships with it", None))],
    ),
  )
}

fn open_by_finance(desk, tx, id: String) {
  decisions.open(
    desk,
    tx,
    occurrence: kit.key_of(id),
    by: kit.finance("bia"),
    latest: fn(ref) { ref.revision },
  )
}

/// A verdict the policy denies is undone and put on the record in the same
/// transaction, as one the gated tool refused is.
pub fn a_denied_verdict_is_kept_on_the_record_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let desk = one_item_only(env, kit.tag("denied"))
  let id = kit.tag("denied")
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(plan([#("api", "deploy api")])),
    ))
  // The card is opened in one request and decided in another.
  let assert Ok(ticket) =
    kit.tx(env, fn(tx) {
      open_by_finance(desk, tx, id) |> result.map(decisions.ticket)
    })
  let assert Error(decisions.PolicyDenies(..)) =
    decisions.give(
      desk,
      in: decisions_postgres.transaction(env.pool, _),
      lift: fn(refusal) { refusal },
      act: fn(tx) {
        decisions.resume(desk, tx, ticket, by: kit.finance("bia"))
        |> result.map(add_an_item)
      },
    )
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  let assert occurrence.Awaiting(_) = known.status
  let assert Ok(last) = list.last(known.entries)
  let assert entry.VerdictRefused(denied_by: Some(1), ..) = last.event
  invariants(env, desk)
}

/// When the denied verdict cannot be kept, here because its record was made
/// in the act that is undone, the caller is told so, and why it was denied.
pub fn a_denied_verdict_that_cannot_be_kept_is_said_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let desk = one_item_only(env, kit.tag("denied"))
  let id = kit.tag("denied")
  let assert Error(decisions.StoreFailed(store.Conflict(detail:))) =
    decisions.give(
      desk,
      in: decisions_postgres.transaction(env.pool, _),
      lift: fn(refusal) { refusal },
      act: fn(tx) {
        use _ <- result.try(kit.recommend_once(
          desk,
          tx,
          key: id,
          proposal: proposal(plan([#("api", "deploy api")])),
        ))
        open_by_finance(desk, tx, id) |> result.map(add_an_item)
      },
    )
  assert string.contains(detail, "not recorded: the policy denies")
  assert decisions_postgres.head(env.pool, occurrence: kit.key_of(id))
    == Ok(None)
}

/// `happened` ends a bundle with an item out. Its recall fails on a
/// statement and says so as an `ApplicationFailed`: `happened` answers with
/// that refusal, and the bundle and its delegate still wait.
pub fn an_event_whose_recall_fails_on_a_statement_is_no_success_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let point = kit.tag("orders")
  let review_point = kit.tag("refund_review")
  let finance = review(env, review_point, point)
  let desk = orders(env, point, review_point)
  let id = kit.tag("order")
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(plan([#("refund", "refund 80")])),
    ))
  let failing =
    decisions.handing_over(desk, hand: fn(_, _) { Ok(Nil) }, recall: fn(tx, _) {
      let assert Error(error) =
        pog.query("SELECT 1 / 0")
        |> pog.execute(decisions_postgres.connection(tx))
      Error(decisions.ApplicationFailed(string.inspect(error)))
    })
  let happened = fn(desk) {
    decisions_postgres.transaction(env.pool, fn(tx) {
      decisions.happened(desk, tx, "closed", about: kit.ana)
    })
  }
  let status = fn(key) {
    let assert Ok(Some(head)) =
      decisions_postgres.head(env.pool, occurrence: kit.key_of(key))
    head.status
  }
  let out = id <> "/refund/1"
  let before = #(status(id), status(out))
  let assert Error(decisions.RecallFailed(..)) = happened(failing)
  assert #(status(id), status(out)) == before
  let assert Ok(done) = happened(desk)
  assert list.map(done.expired, fn(known) { known.id }) == [kit.key_of(id)]
  let assert Ok(recalled) =
    kit.tx(env, decisions.read(finance, _, occurrence: kit.key_of(out)))
  assert recalled.status == occurrence.Expired(ending.Recalled)
}

// -- Through `give` ------------------------------------------------------------------

/// Every row the store holds about a bundle and its delegates, as text.
fn rows_about(env: kit.Env, id: String) -> String {
  let of = fn(table, column) {
    "SELECT '"
    <> table
    <> " ' || t::text AS line FROM "
    <> table
    <> " t WHERE "
    <> column
    <> " = $1 OR starts_with("
    <> column
    <> ", $1 || '/')"
  }
  kit.scalar(
    env.db,
    "SELECT coalesce(string_agg(line, chr(10) ORDER BY line), '') FROM ("
      <> string.join(
      [
        of("decisions_occurrences", "id"),
        of("decisions_entries", "occurrence_id"),
        of("decisions_awaiting", "occurrence_id"),
        of("decisions_wakes", "occurrence_id"),
        of("decisions_settled", "occurrence_id"),
        of("give_bundle_rows", "note"),
      ],
      " UNION ALL ",
    )
      <> ") lines",
    [pog.text(id)],
    decode.string,
  )
}

fn delegates_of(env: kit.Env, id: String) -> Int {
  kit.scalar(
    env.db,
    "SELECT count(*) FROM decisions_occurrences
     WHERE starts_with(id, $1 || '/')",
    [pog.text(id)],
    decode.int,
  )
}

fn host_rows(env: kit.Env, id: String) -> Int {
  kit.scalar(
    env.db,
    "SELECT count(*) FROM give_bundle_rows WHERE note = $1",
    [pog.text(id)],
    decode.int,
  )
}

fn host_row(tx: Tx, id: String) -> Nil {
  let assert Ok(_) =
    pog.query("INSERT INTO give_bundle_rows (note) VALUES ($1)")
    |> pog.parameter(pog.text(id))
    |> pog.execute(decisions_postgres.connection(tx))
  Nil
}

/// A statement that fails, which aborts the transaction up to the last
/// savepoint, and what a handler then says.
fn broken(tx: Tx) -> decisions.HandlerFailure {
  let assert Error(error) =
    pog.query("SELECT 1/0") |> pog.execute(decisions_postgres.connection(tx))
  decisions.ApplicationFailed(string.inspect(error))
}

/// `run` over a database that holds the host's own table.
fn with_host_table(run: fn(kit.Env) -> Nil) -> Nil {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let assert Ok(_) =
    pog.query("CREATE TABLE IF NOT EXISTS give_bundle_rows (note text)")
    |> pog.execute(env.db)
  run(env)
}

/// A bundle waiting for `by`, and the ticket of the card they saw.
fn ticketed(env: kit.Env, desk, id: String, items, by) {
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(plan(items)),
    ))
  let assert Ok(ticket) =
    kit.tx(env, fn(tx) {
      decisions.open(desk, tx, occurrence: kit.key_of(id), by:, latest: fn(ref) {
        ref.revision
      })
      |> result.map(decisions.ticket)
    })
  ticket
}

/// Give what `answer` makes of the card, beside a row of the host's own, in
/// the transaction `run` brings.
fn give_in(run, desk, id: String, ticket, by, answer) {
  decisions.give(desk, in: run, lift: fn(refusal) { refusal }, act: fn(tx) {
    host_row(tx, id)
    use card <- result.map(decisions.resume(desk, tx, ticket, by:))
    answer(card)
  })
}

/// A transaction of the answer's own.
fn alone(env: kit.Env) {
  decisions_postgres.transaction(env.pool, _)
}

/// The caller's transaction.
fn within(tx: Tx) {
  fn(body) { body(tx) }
}

/// A judgment hands two items over. The first delegate is written, and the
/// second hand-over fails on a statement, after the verdict was appended.
/// The host goes on in the same transaction with another bundle. Nothing of
/// the first bundle's verdict stays: no entry, no delegate, no row of the
/// host's. The other bundle's hand-overs commit. The same ticket then
/// hands both items over once, however often it is given.
pub fn give_undoes_a_bundle_whose_second_hand_over_fails_test() {
  use env <- with_host_table
  let point = kit.tag("orders")
  let review_point = kit.tag("invoice_review")
  let finance = review(env, review_point, point)
  let desk = orders(env, point, review_point)
  let oscar = vocabulary.Validator("oscar", ["ops"])
  let items = [#("one", "invoice 1200"), #("two", "invoice 80")]
  let failed = kit.tag("order")
  let other = kit.tag("order")
  let failed_ticket = ticketed(env, desk, failed, items, oscar)
  let other_ticket = ticketed(env, desk, other, items, oscar)
  let handed = process.new_subject()
  let breaking =
    decisions.handing_over(
      desk,
      hand: fn(tx, h) {
        use _ <- result.try(
          decisions.take(finance, tx, h)
          |> result.map_error(decisions.DeskRefused),
        )
        process.send(handed, Nil)
        case process.receive(handed, 0), process.receive(handed, 0) {
          Ok(Nil), Ok(Nil) -> Error(broken(tx))
          // The first: remember it for the second.
          _, _ -> {
            process.send(handed, Nil)
            Ok(Nil)
          }
        }
      },
      recall: fn(_, _) { Ok(Nil) },
    )
  let hand_both = fn(card) {
    decisions.with_judgment(
      card,
      decisions.judging(card)
        |> bundle.hand_over(named("one"), to: review_point)
        |> bundle.hand_over(named("two"), to: review_point),
    )
  }
  let before = rows_about(env, failed)
  let assert Ok(#(first, second)) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      let run = within(tx)
      let first =
        give_in(run, breaking, failed, failed_ticket, oscar, hand_both)
      let run = within(tx)
      Ok(#(first, give_in(run, desk, other, other_ticket, oscar, hand_both)))
    })
  let assert Error(decisions.HandOverFailed(..)) = first
  let assert Ok(_) = second
  assert rows_about(env, failed) == before
  assert #(delegates_of(env, other), host_rows(env, other)) == #(2, 1)
  // The same ticket, with a hand-over that works, twice.
  let again = fn() {
    give_in(alone(env), desk, failed, failed_ticket, oscar, hand_both)
  }
  let assert Ok(waiting) = again()
  assert waiting.status == occurrence.WaitingForReturns
  let taken = rows_about(env, failed)
  let assert Ok(_) = again()
  assert rows_about(env, failed) == taken
  assert #(delegates_of(env, failed), host_rows(env, failed)) == #(2, 1)
  invariants(env, desk)
}

/// A bundle verdict the policy denies: the refusal is on the record once,
/// also when it is given again, and nothing else stays. A rejection given
/// on the same ticket then settles the bundle.
pub fn give_records_a_denied_bundle_verdict_test() {
  use env <- with_host_table
  let desk = one_item_only(env, kit.tag("denied"))
  let id = kit.tag("denied")
  let bia = kit.finance("bia")
  let ticket = ticketed(env, desk, id, [#("api", "deploy api")], bia)
  // The transaction commits beside a row of its own.
  let deny = fn() {
    use tx <- kit.within(env)
    host_row(tx, id <> "-beside")
    give_in(within(tx), desk, id, ticket, bia, fn(card) {
      decisions.with_judgment(
        card,
        bundle.whole(
          decisions.judging(card),
          final: plan([#("api", "deploy api"), #("web", "deploy web")]),
          reasons: [#(named("web"), Reason("ships with it", None))],
        ),
      )
    })
  }
  let assert Error(decisions.PolicyDenies(..)) = deny()
  let assert Error(decisions.PolicyDenies(..)) = deny()
  assert #(host_rows(env, id), host_rows(env, id <> "-beside")) == #(0, 2)
  let assert Ok(known) = kit.tx(env, decisions.read(desk, _, kit.key_of(id)))
  assert list.count(known.entries, fn(e) {
      entry.kind(e.event) == "verdict_refused"
    })
    == 1
  let assert Ok(rejected) =
    give_in(alone(env), desk, id, ticket, bia, fn(card) {
      decisions.with_rejection(card, reason: Reason("wrong", None), reasons: [])
    })
  let assert occurrence.Rejected(..) = rejected.status
  assert host_rows(env, id) == 1
  invariants(env, desk)
}

/// A rejection recalls an item that is out. The recall ends the delegate and
/// then fails, without a failed statement, so the transaction could commit
/// what was written: the bundle and its delegate are as they were. The same
/// ticket then rejects both.
pub fn give_undoes_a_rejection_whose_recall_fails_test() {
  use env <- with_host_table
  let point = kit.tag("orders")
  let review_point = kit.tag("refund_review")
  let finance = review(env, review_point, point)
  let desk = orders(env, point, review_point)
  let oscar = vocabulary.Validator("oscar", ["ops"])
  let id = kit.tag("order")
  let items = [#("refund", "refund 80"), #("invoice", "invoice 1200")]
  let ticket = ticketed(env, desk, id, items, oscar)
  let breaking =
    decisions.handing_over(desk, hand: fn(_, _) { Ok(Nil) }, recall: fn(tx, r) {
      use _ <- result.try(
        decisions.recall(finance, tx, r)
        |> result.map_error(decisions.DeskRefused),
      )
      Error(decisions.ApplicationFailed("the ledger is closed"))
    })
  let reject = fn(card) {
    decisions.with_rejection(
      card,
      reason: Reason("wrong customer", None),
      reasons: [],
    )
  }
  let before = rows_about(env, id)
  let assert Ok(Error(decisions.RecallFailed(..))) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      Ok(give_in(within(tx), breaking, id, ticket, oscar, reject))
    })
  assert rows_about(env, id) == before
  let assert Ok(_) = give_in(alone(env), desk, id, ticket, oscar, reject)
  let assert Ok(recalled) =
    kit.tx(env, decisions.read(finance, _, kit.key_of(id <> "/refund/1")))
  assert recalled.status == occurrence.Expired(ending.Recalled)
  assert host_rows(env, id) == 1
  invariants(env, desk)
}

/// A delegate's verdict is released, and its return to the bundle then fails
/// on a statement. The host goes on: the delegate, its bundle and the host's
/// row are as before, and the same ticket returns the item later.
pub fn give_undoes_a_verdict_whose_return_fails_test() {
  use env <- with_host_table
  let point = kit.tag("orders")
  let review_point = kit.tag("refund_review")
  let finance = review(env, review_point, point)
  let desk = orders(env, point, review_point)
  let id = kit.tag("order")
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: id,
      proposal: proposal(plan([#("refund", "refund 80")])),
    ))
  let out = id <> "/refund/1"
  let bia = kit.finance("bia")
  let assert Ok(ticket) =
    kit.tx(env, fn(tx) {
      decisions.open(
        finance,
        tx,
        occurrence: kit.key_of(out),
        by: bia,
        latest: fn(ref) { ref.revision },
      )
      |> result.map(decisions.ticket)
    })
  let breaking =
    decisions.returning(finance, with: fn(tx, sent) {
      use _ <- result.try(
        decisions.returned(desk, tx, sent)
        |> result.map_error(decisions.DeskRefused),
      )
      Error(broken(tx))
    })
  let approve = decisions.with_verdict(_, vocabulary.Approve)
  let before = rows_about(env, id)
  let assert Ok(Error(decisions.ReturnFailed(_))) =
    decisions_postgres.transaction(env.pool, fn(tx) {
      host_row(tx, id <> "-beside")
      Ok(give_in(within(tx), breaking, id, ticket, bia, approve))
    })
  assert rows_about(env, id) == before
  assert host_rows(env, id <> "-beside") == 1
  let assert Ok(_) = give_in(alone(env), finance, id, ticket, bia, approve)
  assert rows_about(env, id) != before
  assert host_rows(env, id) == 1
  invariants(env, desk)
}
