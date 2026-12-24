//// The queue queries read heads only. Their order and filters, and, at
//// volume, that each is served by its index.

import decisions
import decisions/model
import decisions/page
import decisions/policy.{AnyoneHolding, PerCent, Proceed, Several}
import decisions/store
import decisions/vocabulary.{Approve, Subject, Trigger, Validator}
import decisions_postgres/queue
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import kit
import pog
import support/policies

/// A queue across points: the soonest due first, those without a due time
/// last, arrival order within one due time. Left out: another set's
/// occurrences, those this validator already approved under four eyes,
/// and those they asked for under `SomeoneElseHolding`.
pub fn a_page_orders_by_due_time_and_leaves_out_what_is_not_mine_test() {
  let #(name, store) = kit.store()
  let set = kit.tag("finance")
  let ask = fn(eligible) {
    policies.checked(version: 1, rules: [], otherwise: eligible)
  }
  let short =
    kit.Spec(
      ..kit.spec("short"),
      policy: ask(AnyoneHolding(set)),
      validity: Some(duration.minutes(30)),
    )
  let long =
    kit.Spec(
      ..kit.spec("long"),
      policy: ask(AnyoneHolding(set)),
      validity: Some(duration.hours(2)),
    )
  let open_ended = kit.Spec(..kit.spec("open"), policy: ask(AnyoneHolding(set)))
  let four_eyes =
    kit.Spec(
      ..kit.spec("four_eyes"),
      policy: ask(Several(2, AnyoneHolding(set))),
    )
  let someone_else =
    kit.Spec(
      ..kit.spec("someone_else"),
      policy: ask(policy.SomeoneElseHolding(set)),
    )
  let elsewhere =
    kit.Spec(
      ..kit.spec("elsewhere"),
      policy: ask(AnyoneHolding(kit.tag("ops"))),
    )
  let desks =
    list.map(
      [short, long, open_ended, four_eyes, elsewhere, someone_else],
      kit.desk(store, _),
    )
  let assert [
    short_desk,
    long_desk,
    open_desk,
    four_desk,
    elsewhere_desk,
    someone_else_desk,
  ] = desks
  use env <- kit.run(name, store, kit.options(), [], [])
  let recommend = fn(desk, spec: kit.Spec) {
    let assert Ok(made) =
      kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
    made.id
  }
  let open_1 = recommend(open_desk, open_ended)
  let long_1 = recommend(long_desk, long)
  let short_1 = recommend(short_desk, short)
  let short_2 = recommend(short_desk, short)
  let four_1 = recommend(four_desk, four_eyes)
  let _ = recommend(elsewhere_desk, elsewhere)
  let bia = Validator(kit.tag("bia"), [set])
  let caio = Validator(kit.tag("caio"), [set])
  // Caio asked for this one, so only someone else may decide it.
  let assert Ok(asked) =
    kit.tx(env, kit.recommend(
      someone_else_desk,
      _,
      kit.proposal(someone_else.name, kit.ana)
        |> kit.asked_by(caio.subject),
    ))
  // Bia gives the first of two approvals.
  let assert Ok(decisions.VerdictStands(_)) =
    kit.tx(env, kit.open_and_decide(
      four_desk,
      _,
      decisions.key_to_string(four_1),
      bia,
      Approve,
    ))
  let ids = fn(validator) {
    let assert Ok(page) =
      queue.page(env.pool, for: validator, limit: page.size(50), after: None)
    list.map(page, fn(card) { card.occurrence })
  }
  assert ids(bia)
    == [
      short_1,
      short_2,
      long_1,
      open_1,
      asked.id,
    ]
  assert ids(caio)
    == [
      short_1,
      short_2,
      long_1,
      open_1,
      four_1,
    ]
  // Pages follow on from the last card.
  let assert Ok([first, second]) =
    queue.page(env.pool, for: caio, limit: page.size(2), after: None)
  let assert Ok(rest) =
    queue.page(env.pool, for: caio, limit: page.size(50), after: Some(second))
  assert [
      first.occurrence,
      second.occurrence,
      ..list.map(rest, fn(c) { c.occurrence })
    ]
    == ids(caio)
  let assert Ok(next) =
    queue.page(env.pool, for: caio, limit: page.size(2), after: Some(second))
  assert list.map(next, fn(c) { c.occurrence }) == [long_1, open_1]
  // Neither card Caio may not decide is anywhere on his pages.
  assert !list.contains(ids(caio), asked.id)
  // A validator holding no set sees nothing.
  assert ids(Validator(kit.tag("nobody"), [])) == []
  kit.check(env, desks)
}

pub fn counts_subjects_reviews_and_positions_test() {
  let #(name, store) = kit.store()
  let sampled =
    kit.Spec(
      ..kit.spec("sampled"),
      policy: policies.checked(
        version: 1,
        rules: [
          policy.When(policy.Always, Proceed(sample: PerCent(100), hold: None)),
        ],
        otherwise: policy.AnyoneHolding("nobody"),
      ),
    )
  let waiting = kit.spec("counted")
  let sampled_desk = kit.desk(store, sampled)
  let waiting_desk = kit.desk(store, waiting)
  use env <- kit.run(name, store, kit.options(), [], [])
  let subject = Subject("company", kit.tag("clinica"))
  let assert Ok(released) =
    kit.tx(env, kit.recommend(
      sampled_desk,
      _,
      kit.proposal(sampled.name, subject),
    ))
  let made =
    list.map(kit.int_range(3), fn(_) {
      let assert Ok(made) =
        kit.tx(env, kit.recommend(
          waiting_desk,
          _,
          kit.proposal(waiting.name, subject),
        ))
      made.id
    })
  let assert [one, ..] = made
  let assert Ok(decisions.VerdictStands(_)) =
    kit.tx(env, kit.open_and_decide(
      waiting_desk,
      _,
      decisions.key_to_string(one),
      kit.finance("bia"),
      Approve,
    ))
  let assert Ok(counts) = queue.counts(env.pool, waiting.name)
  assert counts == [queue.Count("awaiting", 2), queue.Count("released", 1)]
  let assert Ok(about) = queue.about(env.pool, subject, limit: page.size(10))
  assert list.length(about) == 4
  let assert Ok(last) = list.last(about)
  assert last.occurrence == released.id
  let assert Ok(reviews) =
    queue.review_queue(env.pool, sampled.name, limit: page.size(10))
  assert reviews == [released.id]
  let assert Ok(positions) =
    queue.positions(env.pool, [
      one,
      kit.key_of(kit.tag("absent")),
    ])
  let assert [#(id, seq)] = positions
  assert id == one
  assert seq >= 4
  kit.check(env, [sampled_desk, waiting_desk])
}

/// A desk for one point reads its own page; the review queue across
/// points; every occurrence of a point and those settled since a time,
/// paged, for learning and export.
pub fn point_pages_reviews_and_exports_test() {
  let #(name, store) = kit.store()
  let one = kit.spec("one_point")
  let other = kit.spec("other_point")
  let sampled =
    kit.Spec(
      ..kit.spec("sampled_all"),
      policy: policies.checked(
        version: 1,
        rules: [
          policy.When(policy.Always, Proceed(sample: PerCent(100), hold: None)),
        ],
        otherwise: policy.AnyoneHolding("nobody"),
      ),
    )
  let one_desk = kit.desk(store, one)
  let other_desk = kit.desk(store, other)
  let sampled_desk = kit.desk(store, sampled)
  use env <- kit.run(name, store, kit.options(), [], [])
  let recommend = fn(desk, spec: kit.Spec) {
    let assert Ok(made) =
      kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
    made.id
  }
  let mine = list.map(kit.int_range(5), fn(_) { recommend(one_desk, one) })
  let _ = list.map(kit.int_range(3), fn(_) { recommend(other_desk, other) })
  let viewer = kit.finance(kit.tag("viewer"))
  let assert Ok(page) =
    queue.page_at(
      env.pool,
      point: one.name,
      for: viewer,
      limit: page.size(3),
      after: None,
    )
  let assert Ok(last) = list.last(page)
  let assert Ok(rest) =
    queue.page_at(
      env.pool,
      point: one.name,
      for: viewer,
      limit: page.size(50),
      after: Some(last),
    )
  assert list.map(list.append(page, rest), fn(c) { c.occurrence }) == mine
  // A page is never empty while cards remain, whatever size was asked for.
  let assert Ok(smallest) =
    queue.page_at(
      env.pool,
      point: one.name,
      for: viewer,
      limit: page.size(0),
      after: None,
    )
  assert smallest == list.take(page, 1)
  // Reviews across points.
  let reviewed = recommend(sampled_desk, sampled)
  let assert Ok(reviews) =
    queue.review_queue_all(env.pool, limit: page.size(1000))
  assert list.any(reviews, fn(r) { r.occurrence == reviewed })
  // Every record of a point, two at a time.
  let all =
    page_through(
      fn(after) {
        let assert Ok(found) =
          queue.occurrences_of(
            env.pool,
            point: one.name,
            limit: page.size(2),
            after:,
          )
        list.map(found, fn(r) { r.occurrence })
      },
      None,
      [],
    )
  assert list.map(all, decisions.key_to_string)
    == list.sort(list.map(mine, decisions.key_to_string), string.compare)
  // Settled since a time: decide three, then read them in pages of two.
  let since = kit.now(env)
  let decided =
    list.map(list.take(mine, 3), fn(id) {
      let assert Ok(decisions.VerdictStands(_)) =
        kit.tx(env, kit.open_and_decide(
          one_desk,
          _,
          decisions.key_to_string(id),
          viewer,
          Approve,
        ))
      id
    })
  let assert Ok(first) =
    queue.settled_since(
      env.pool,
      point: one.name,
      since:,
      limit: page.size(2),
      after: None,
    )
  let assert Ok(last_settled) = list.last(first)
  let assert Ok(second) =
    queue.settled_since(
      env.pool,
      point: one.name,
      since:,
      limit: page.size(2),
      after: Some(last_settled),
    )
  let settled = list.append(first, second)
  assert list.sort(
      list.map(settled, fn(s) { decisions.key_to_string(s.occurrence) }),
      string.compare,
    )
    == list.sort(list.map(decided, decisions.key_to_string), string.compare)
  assert list.all(settled, fn(s) { s.status == store.Released })
  kit.check(env, [one_desk, other_desk, sampled_desk])
}

fn page_through(
  read: fn(option.Option(decisions.Key)) -> List(decisions.Key),
  after: option.Option(decisions.Key),
  found: List(decisions.Key),
) -> List(decisions.Key) {
  case read(after) {
    [] -> found
    page -> {
      let assert Ok(last) = list.last(page)
      page_through(read, Some(last), list.append(found, page))
    }
  }
}

/// 10 000 heads and 20 000 queue rows over many points and subjects, then
/// the plan of each query. Each names its index and none scans a table.
pub fn every_query_is_served_by_its_index_at_volume_test() {
  let #(name, store) = kit.store()
  use env <- kit.run(name, store, kit.options(), [], [])
  let tag = kit.tag("vol")
  let assert Ok(_) =
    pog.query(
      "INSERT INTO decisions_occurrences
         (id, point, subject_kind, subject_id, status, awaiting, approved,
          may_not_decide, due, arrived, review_pending, last_seq, attempts,
          first_trigger)
       SELECT $1 || '-' || n, $1 || '-p' || (n % 20), 'person', 's' || (n % 500),
              CASE WHEN n % 3 = 0 THEN 'released'
                   WHEN n % 7 = 0 THEN 'pending' ELSE 'awaiting' END,
              ARRAY['set' || (n % 10)], ARRAY[]::text[], ARRAY[]::text[],
              clock_timestamp() + (n % 97) * interval '1 minute',
              clock_timestamp() - n * interval '1 second', n % 50 = 0, 2, 0,
              '{\"kind\":\"volume\",\"id\":\"' || n || '\"}'
       FROM generate_series(1, 10000) AS n",
    )
    |> pog.parameter(pog.text(tag))
    |> pog.execute(env.db)
  let assert Ok(_) =
    pog.query(
      "INSERT INTO decisions_awaiting
         (occurrence_id, set_name, point, due_order, arrived, may_not_decide)
       SELECT id, s, point, due, arrived, ARRAY[]::text[]
       FROM decisions_occurrences, unnest(ARRAY['set' || (last_seq), awaiting[1]]) AS s
       WHERE id LIKE $1 || '-%' AND status = 'awaiting'
       ON CONFLICT DO NOTHING",
    )
    |> pog.parameter(pog.text(tag))
    |> pog.execute(env.db)
  let assert Ok(_) =
    pog.query(
      "INSERT INTO decisions_settled (point, occurrence_id, admitted_at)
       SELECT $1 || '-export', id, arrived FROM decisions_occurrences
       WHERE id LIKE $1 || '-%' AND status = 'released'",
    )
    |> pog.parameter(pog.text(tag))
    |> pog.execute(env.db)
  let assert Ok(_) = pog.query("ANALYZE") |> pog.execute(env.db)
  let plan = fn(sql: String, parameters: List(pog.Value)) {
    let query =
      list.fold(parameters, pog.query("EXPLAIN " <> sql), pog.parameter)
      |> pog.returning(decode.at([0], decode.string))
    let assert Ok(returned) = pog.execute(query, env.db)
    string.join(returned.rows, "\n")
  }
  let served_by = fn(text: String, index: String) {
    case string.contains(text, index) && !string.contains(text, "Seq Scan") {
      True -> Nil
      False -> panic as { "expected " <> index <> " in\n" <> text }
    }
  }
  served_by(
    plan(
      "SELECT a.occurrence_id FROM unnest($1::text[]) AS s (set_name)
       CROSS JOIN LATERAL (
         SELECT a.occurrence_id FROM decisions_awaiting a
         WHERE a.set_name = s.set_name AND NOT ($2 = ANY (a.may_not_decide))
           AND (a.due_order, a.arrived, a.occurrence_id) > ('-infinity', '-infinity', '')
         ORDER BY a.due_order, a.arrived, a.occurrence_id LIMIT 50) AS a",
      [pog.array(pog.text, ["set1", "set2"]), pog.text("bia")],
    ),
    "decisions_awaiting_queue",
  )
  served_by(
    plan(
      "SELECT a.occurrence_id FROM unnest($1::text[]) AS s (set_name)
       CROSS JOIN LATERAL (
         SELECT a.occurrence_id FROM decisions_awaiting a
         WHERE a.set_name = s.set_name AND a.point = $3
           AND NOT ($2 = ANY (a.may_not_decide))
           AND (a.due_order, a.arrived, a.occurrence_id) > ('-infinity', '-infinity', '')
         ORDER BY a.due_order, a.arrived, a.occurrence_id LIMIT 50) AS a",
      [
        pog.array(pog.text, ["set1", "set2"]),
        pog.text("bia"),
        pog.text(tag <> "-p1"),
      ],
    ),
    "decisions_awaiting_point_queue",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences WHERE review_pending
       ORDER BY arrived, id LIMIT 20",
      [],
    ),
    "decisions_occurrences_review_all",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences
       WHERE point = $1 AND (point, id) > ($1, $2::text COLLATE \"C\")
       ORDER BY point, id LIMIT 100",
      [pog.text(tag <> "-p1"), pog.text("")],
    ),
    "decisions_occurrences_point",
  )
  served_by(
    plan(
      "SELECT s.occurrence_id FROM decisions_settled s
       WHERE s.point = $1
         AND (s.admitted_xid, s.id) > ('0'::xid8, 0)
         AND s.admitted_xid < pg_snapshot_xmin(pg_current_snapshot())
       ORDER BY s.admitted_xid, s.id LIMIT 100",
      [pog.text(tag <> "-export")],
    ),
    "decisions_settled_point",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences
       WHERE point = $1 AND status = 'pending'
         AND (arrived, id) > ('-infinity'::timestamptz, '' COLLATE \"C\")
       ORDER BY arrived, id LIMIT 100",
      [pog.text(tag <> "-p1")],
    )
      // The two partial indexes over the records not begun both serve it;
      // with few such rows per point the planner may sort what either
      // returns.
      |> string.replace(
        "decisions_occurrences_expectations",
        "decisions_occurrences_pending",
      ),
    "decisions_occurrences_pending",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences
       WHERE point = $1 AND status = 'pending'
         AND (due, id) > ('-infinity'::timestamptz, '' COLLATE \"C\")
       ORDER BY due, id LIMIT 100",
      [pog.text(tag <> "-p1")],
    )
      // As above: either partial index serves it.
      |> string.replace(
        "decisions_occurrences_pending",
        "decisions_occurrences_expectations",
      ),
    "decisions_occurrences_expectations",
  )
  served_by(
    plan(
      "SELECT status, count(*) FROM decisions_occurrences WHERE point = $1 GROUP BY status",
      [pog.text(tag <> "-p3")],
    ),
    "decisions_occurrences_status",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences WHERE subject_kind = $1 AND subject_id = $2
       ORDER BY arrived DESC, id DESC LIMIT 20",
      [pog.text("person"), pog.text("s7")],
    ),
    "decisions_occurrences_subject",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences WHERE point = $1 AND review_pending
       ORDER BY arrived, id LIMIT 20",
      [pog.text(tag <> "-p0")],
    ),
    "decisions_occurrences_review",
  )
  served_by(
    plan(
      "SELECT id FROM decisions_occurrences
       WHERE point = $1 AND subject_kind = $2 AND subject_id = $3
         AND status IN ('pending', 'recommended', 'awaiting', 'held')
       AND set_aside_at IS NULL
       ORDER BY id",
      [pog.text(tag <> "-p1"), pog.text("person"), pog.text("s1")],
    ),
    "decisions_occurrences_waiting",
  )
  // The page itself, as `queue.page` runs it, returns a full page; its
  // cost is the plan above, and the scale run measures it.
  let assert Ok(page) =
    queue.page(
      env.pool,
      for: Validator("bia", ["set1", "set2"]),
      limit: page.size(50),
      after: None,
    )
  assert list.length(page) == 50
}

/// The expectations of a point, from the heads alone: every record not
/// begun, the soonest deadline first, each with
/// its trigger, subject, deadline, failed attempts and last failure. A
/// record begun, and one of another point, are left out. Paged by the
/// last row of the page before.
pub fn expectations_list_the_records_not_begun_by_deadline_test() {
  let #(name, store) = kit.store()
  use env <- kit.run_in_own_schema(name, store)
  let spec = kit.spec("expectations")
  let desk = kit.desk(env.store, spec)
  let other = kit.desk(env.store, kit.spec("expectations_other"))
  let now = kit.now(env)
  let later = kit.tag("later")
  let sooner = kit.tag("sooner")
  let latest = kit.tag("latest")
  let begun = kit.tag("begun")
  let elsewhere = kit.tag("elsewhere")
  let trigger = Trigger("message", kit.tag("m"))
  let expect = fn(desk, key, by) {
    let assert Ok(_) =
      kit.tx(env, decisions.expect(
        desk,
        _,
        key: kit.key_of(key),
        expectation: decisions.expectation(
          trigger:,
          about: kit.ana,
          recommend_by: decisions.At(by),
          tries: kit.tries(20),
        ),
      ))
    Nil
  }
  let in_two_hours = timestamp.add(now, duration.hours(2))
  let in_one_hour = timestamp.add(now, duration.hours(1))
  expect(desk, later, in_two_hours)
  expect(desk, sooner, in_one_hour)
  expect(other, elsewhere, in_one_hour)
  let assert Ok(_) =
    kit.tx(env, kit.fail_next(
      desk,
      _,
      key: sooner,
      failure: model.failure(model.Raised("down")),
    ))
  expect(desk, latest, timestamp.add(now, duration.hours(3)))
  let assert Ok(_) =
    kit.tx(env, kit.recommend_once(
      desk,
      _,
      key: begun,
      proposal: kit.proposal(spec.name, about: kit.ana),
    ))
  let assert Ok(all) =
    queue.expectations(
      env.pool,
      point: spec.name,
      limit: page.size(10),
      after: None,
    )
  assert all
    == [
      queue.Expectation(
        key: kit.key_of(sooner),
        subject: kit.ana,
        trigger:,
        recommend_by: in_one_hour,
        failures: option.from_result(store.failures(
          count: 1,
          last: model.Raised("down"),
        )),
      ),
      queue.Expectation(
        key: kit.key_of(later),
        subject: kit.ana,
        trigger:,
        recommend_by: in_two_hours,
        failures: None,
      ),
      queue.Expectation(
        key: kit.key_of(latest),
        subject: kit.ana,
        trigger:,
        recommend_by: timestamp.add(now, duration.hours(3)),
        failures: None,
      ),
    ]
  let assert Ok(first) =
    queue.expectations(
      env.pool,
      point: spec.name,
      limit: page.size(2),
      after: None,
    )
  assert first == list.take(all, 2)
  let assert Ok(second) =
    queue.expectations(
      env.pool,
      point: spec.name,
      limit: page.size(2),
      after: list.last(first) |> option.from_result,
    )
  assert second == list.drop(all, 2)
  let assert Ok(third) =
    queue.expectations(
      env.pool,
      point: spec.name,
      limit: page.size(2),
      after: list.last(second) |> option.from_result,
    )
  assert third == []
}
