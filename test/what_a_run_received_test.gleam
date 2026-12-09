//// A model run's record keeps what the run received (ADR 0079): the reads
//// a failed attempt had, a read made twice, and the stages of a cascade
//// that abstained. `learning.read_tally` reads them back per read name.

import decisions.{type Desk, type Ordinary, Gated}
import decisions/entry
import decisions/learning.{Archive, ReadTally, Replay, Tally}
import decisions/memory.{type Tx}
import decisions/model
import decisions/occurrence
import decisions/policy.{AnyoneHolding}
import decisions/store
import decisions/view
import decisions/vocabulary.{
  type Manifest, type Recommendation, type Ref, Abstention, Approve,
  ApproveRejectOrCorrect, Cascaded, Correct, Manifest, Reason, Recommendation,
  Ref, Reject, RuleFired, Rules, Trigger,
}
import decisions/wire
import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec as blueprint
import support/expecting
import support/held
import support/policies
import support/proposing
import support/world

fn sources() -> model.Sources {
  model.Sources(
    resolve: fn(ref: Ref) { Ok("content of " <> ref.id) },
    read: fn(name, argument) { Ok(name <> " " <> argument) },
  )
}

/// The read of `name` with `argument`, as `sources` answers it.
fn read(name: String, argument: String) -> Ref {
  model.reference(name:, argument:, content: name <> " " <> argument)
}

fn context() -> Manifest {
  Manifest(refs: [], renderer: "probe-1")
}

fn answer(output: String, reads: List(Ref)) -> Recommendation(String) {
  Recommendation(
    output,
    Rules("probe", "1"),
    RuleFired("probe"),
    [],
    held.reads(reads),
  )
}

fn desk() -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    decisions.point("probe.reads", wire.text())
      |> decisions.allowing(ApproveRejectOrCorrect),
    drives: fn(_) {
      Gated(name: "probe_tool", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) {
      Ok(policies.checked(
        version: 1,
        rules: [],
        otherwise: AnyoneHolding("finance"),
      ))
    },
    over: memory.port(),
  )
}

/// `recommend`, for a key that is expected: one try, settled.
fn recommend_expected(
  w: world.World,
  key: String,
  recommendation: Recommendation(String),
) -> occurrence.Occurrence(String) {
  let assert Ok(decisions.Recommended(recommended)) =
    world.in_tx(w, expecting.recommend(
      desk(),
      _,
      key:,
      proposal: proposing.proposal(
        trigger: Trigger("probe", key),
        about: world.clinica,
        context: context(),
        recommending: recommendation,
      ),
    ))
  recommended
}

fn recommend(
  w: world.World,
  key: String,
  recommendation: Recommendation(String),
) -> occurrence.Occurrence(String) {
  let assert Ok(recommended) =
    world.in_tx(w, proposing.recommend_once(
      desk(),
      _,
      key:,
      proposal: proposing.proposal(
        trigger: Trigger("probe", key),
        about: world.clinica,
        context: context(),
        recommending: recommendation,
      ),
    ))
  recommended
}

fn fail(w: world.World, key: String, failure: model.Failure) -> Nil {
  let assert Ok(_) =
    world.in_tx(w, fn(tx) {
      let assert Ok(_) =
        expecting.expect_for_a_day(
          desk(),
          tx,
          key:,
          trigger: Trigger("probe", key),
          about: world.clinica,
        )
      expecting.fail(desk(), tx, key:, failure:)
    })
  Nil
}

// -- A failed run keeps its reads ------------------------------------------------

pub fn a_failed_run_keeps_the_reads_it_received_test() {
  let fails =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("balance", "a")
      let _ = sources.read("ledger", "b")
      Error(model.failure(model.Undecodable("not json")))
    })
  let assert Error(failure) = model.run(fails, context(), sources())
  assert failure.cause == model.Undecodable("not json")
  assert failure.reads
    == held.reads([read("balance", "a"), read("ledger", "b")])
  assert model.repeat_may_differ(failure.cause)
  assert model.describe(failure.cause) == "the answer does not decode: not json"

  // The attempt keeps the reads apart from the evidence, through the store.
  let w = world.new()
  let exchange = Ref("exchange", "x1", "1")
  fail(w, "k1", model.Failure(..failure, evidence: [exchange]))
  let assert Error(decisions.NotRecommended([attempt])) =
    world.in_tx(w, decisions.read(desk(), _, occurrence: proposing.key_of("k1")))
  assert attempt.failure
    == model.Failure(
      cause: model.Undecodable("not json"),
      evidence: [exchange],
      reads: held.reads([
        read("balance", "a"),
        read("ledger", "b"),
      ]),
    )

  // A failure that read nothing is the failure it always was.
  let declines =
    model.new(fn(_, _) { Error(model.failure(model.Declined("no input"))) })
  assert model.run(declines, context(), sources())
    == Error(model.failure(model.Declined("no input")))
}

pub fn a_reporting_model_reports_what_it_received_before_failing_test() {
  // The tool read `lost`, then failed; the agent received only `kept`.
  let agent =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("balance", "lost")
      Error(model.Failure(
        cause: model.ProviderFailed("llm", "503"),
        evidence: [],
        reads: held.reads([
          read("balance", "kept"),
        ]),
      ))
    })
  let assert Error(failure) = model.run(agent, context(), sources())
  assert failure.reads == held.reads([read("balance", "kept")])

  // A typed reader's reads are observed, before what `decide` reports.
  let typed =
    model.over_reporting(
      fn(_, sources: model.Sources) { sources.read("profile", "ana") },
      fn(_) {
        Error(model.Failure(
          cause: model.Deadline(duration.seconds(1)),
          evidence: [],
          reads: held.reads([
            read("balance", "kept"),
          ]),
        ))
      },
    )
  let assert Error(failure) = model.run(typed, context(), sources())
  assert failure.reads
    == held.reads([read("profile", "ana"), read("balance", "kept")])

  // A reporting model that raises reported nothing.
  let raising =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("balance", "lost")
      panic as "crashed"
    })
  let assert Error(failure) = model.run(raising, context(), sources())
  assert failure.reads == vocabulary.no_reads
}

pub fn a_failed_attempt_round_trips_and_needs_its_reads_test() {
  let failure =
    model.Failure(
      cause: model.Raised("x"),
      evidence: [Ref("exchange", "x1", "1")],
      reads: held.reads([read("balance", "a"), read("ledger", "b")]),
    )
  let attempt =
    entry.Entry(
      seq: 1,
      at: world.t0(),
      event: entry.AttemptFailed(
        point: "probe.reads",
        trigger: Trigger("probe", "new"),
        subject: world.clinica,
        failure:,
      ),
    )
  let assert Ok(stored) = entry.to_stored(attempt, wire.text())
  assert entry.from_stored(stored, wire.text()) == Ok(attempt)

  // A failure built with a read twice holds it once, and is stored so.
  let twice =
    entry.Entry(
      ..attempt,
      event: entry.AttemptFailed(
        point: "probe.reads",
        trigger: Trigger("probe", "new"),
        subject: world.clinica,
        failure: model.Failure(
          ..failure,
          reads: held.reads([
            read("balance", "a"),
            read("ledger", "b"),
            read("balance", "a"),
          ]),
        ),
      ),
    )
  let assert Ok(stored_once) = entry.to_stored(twice, wire.text())
  assert stored_once == stored

  // An attempt stored with a read twice, as received, reads it back
  // once: the repeat collapses into the first.
  let event =
    json.object([
      #("point", json.string("probe.reads")),
      #("trigger", wire.trigger(Trigger("probe", "new"))),
      #("subject", wire.subject(world.clinica)),
      #("failure", model.cause_to_json(model.Raised("x"))),
      #("evidence", json.array([Ref("exchange", "x1", "1")], wire.ref)),
      #(
        "reads",
        json.array(
          [read("balance", "a"), read("ledger", "b"), read("balance", "a")],
          wire.ref,
        ),
      ),
    ])
    |> json.to_string
  assert entry.from_stored(
      store.Stored(seq: 1, at: world.t0(), kind: "attempt_failed", event:),
      wire.text(),
    )
    == Ok(attempt)

  // An attempt stored without its reads does not decode: an empty list
  // is written as one, and nothing stands in for a missing member.
  let without_reads = fn(reads: List(#(String, json.Json))) {
    json.object([
      #("point", json.string("probe.reads")),
      #("trigger", wire.trigger(Trigger("probe", "new"))),
      #("subject", wire.subject(world.clinica)),
      #("failure", model.cause_to_json(model.Declined("x"))),
      #("evidence", json.preprocessed_array([])),
      ..reads
    ])
    |> json.to_string
  }
  let stored = fn(event) {
    entry.from_stored(
      store.Stored(seq: 1, at: world.t0(), kind: "attempt_failed", event:),
      wire.text(),
    )
  }
  let assert Error(_) = stored(without_reads([]))
  let assert Ok(entry.Entry(
    event: entry.AttemptFailed(failure: model.Failure(reads:, ..), ..),
    ..,
  )) = stored(without_reads([#("reads", json.preprocessed_array([]))]))
  assert reads == vocabulary.no_reads
}

// -- Each read is kept once ---------------------------------------------------------

pub fn each_read_is_kept_once_in_the_order_first_received_test() {
  let twice =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("balance", "a")
      let _ = sources.read("ledger", "b")
      let _ = sources.read("balance", "a")
      Ok(answer("x", []))
    })
  let assert Ok(recommended) = model.run(twice, context(), sources())
  assert recommended.reads
    == held.reads([read("balance", "a"), read("ledger", "b")])

  // A model that runs another inside it keeps each read once.
  let nested = model.new(fn(c, s) { model.run(twice, c, s) })
  let assert Ok(outer) = model.run(nested, context(), sources())
  assert outer.reads == recommended.reads

  // A recommendation built with a read twice is recorded with it once,
  // and a read that changed drifts once.
  let w = world.new()
  let _ =
    recommend(
      w,
      "k2",
      answer("x", [
        read("balance", "a"),
        read("ledger", "b"),
        read("balance", "a"),
      ]),
    )
  assert world.read(w, desk(), proposing.key_of("k2")).recommendation.reads
    == recommended.reads
  let assert Ok(card) =
    world.in_tx(
      w,
      decisions.open(
        desk(),
        _,
        occurrence: proposing.key_of("k2"),
        by: world.felipe,
        latest: fn(ref) {
          case ref.kind {
            "balance" -> "2"
            _ -> ref.revision
          }
        },
      ),
    )
  let assert Ok(last) = list.last(decisions.shown(card).entries)
  let assert entry.Opened(
    drifted: [Ref(kind: "balance", revision: "2", ..)],
    ..,
  ) = last.event
  let card_view = view.of(card, content: fn(_) { Ok("body") })
  assert list.map(card_view.pulled, fn(item) { item.ref })
    == [read("balance", "a"), read("ledger", "b")]
}

// -- A cascade shows the stages that abstained -------------------------------------

fn abstains() -> model.Model(String) {
  model.new(fn(_, sources: model.Sources) {
    use _ <- result.try(sources.read("rule", "s1"))
    Error(model.failure(model.Declined("no rule")))
  })
}

fn declines() -> model.Model(String) {
  model.new(fn(_, sources: model.Sources) {
    use _ <- result.try(sources.read("classifier", "s2"))
    Error(model.failure(model.Declined("unsure")))
  })
}

fn answers() -> model.Model(String) {
  model.new(fn(_, sources: model.Sources) {
    use _ <- result.try(sources.read("llm", "s3"))
    Ok(answer("x", []))
  })
}

fn cascade() -> model.Model(String) {
  model.cascade([abstains(), declines(), answers()])
}

pub fn a_cascade_shows_the_stages_that_abstained_test() {
  let assert Ok(recommended) = model.run(cascade(), context(), sources())
  assert recommended.reads == held.reads([read("llm", "s3")])
  let explanation =
    Cascaded(
      first: Abstention(
        reads: held.reads([read("rule", "s1")]),
        reason: "no rule",
      ),
      rest: [
        Abstention(
          reads: held.reads([read("classifier", "s2")]),
          reason: "unsure",
        ),
      ],
      answer: RuleFired("probe"),
    )
  assert recommended.explanation == explanation
  assert json.parse(
      json.to_string(wire.explanation(explanation)),
      wire.explanation_decoder(),
    )
    == Ok(explanation)

  // A stored cascade that names no abstention is no explanation: a
  // cascade whose first stage answers keeps that stage's own.
  let assert Error(_) =
    json.parse(
      "{\"t\":\"cascaded\",\"abstained\":[],\"answer\":{\"t\":\"own_act\"}}",
      wire.explanation_decoder(),
    )

  // A first stage that answers keeps its own explanation.
  let assert Ok(direct) =
    model.run(model.cascade([answers()]), context(), sources())
  assert direct.explanation == RuleFired("probe")

  // No stage answers: declined, with every read the stages received.
  let assert Error(failure) =
    model.run(model.cascade([abstains(), declines()]), context(), sources())
  assert failure
    == model.Failure(
      cause: model.Declined("no stage of the cascade answered"),
      evidence: [],
      reads: held.reads([read("rule", "s1"), read("classifier", "s2")]),
    )

  // A stage that fails stops the cascade with the reads so far.
  let breaks =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("llm", "s4")
      Error(model.failure(model.ProviderFailed("llm", "503")))
    })
  let assert Error(failure) =
    model.run(
      model.cascade([abstains(), breaks, answers()]),
      context(),
      sources(),
    )
  assert failure.cause == model.ProviderFailed("llm", "503")
  assert failure.reads == held.reads([read("rule", "s1"), read("llm", "s4")])

  // So does a stage that raises.
  let raises =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("llm", "s5")
      panic as "boom"
    })
  let assert Error(failure) =
    model.run(
      model.cascade([abstains(), raises, answers()]),
      context(),
      sources(),
    )
  let assert model.Raised(_) = failure.cause
  assert failure.reads == held.reads([read("rule", "s1"), read("llm", "s5")])

  // The record keeps the abstentions.
  let w = world.new()
  assert recommend(w, "k3", recommended).recommendation.explanation
    == explanation
}

pub fn a_nested_cascade_keeps_abstaining_reads_off_the_recommendation_test() {
  let inner = model.cascade([abstains(), answers()])
  let expected =
    Cascaded(
      first: Abstention(
        reads: held.reads([read("rule", "s1")]),
        reason: "no rule",
      ),
      rest: [],
      answer: RuleFired("probe"),
    )
  // As a stage of another cascade, and run inside another model.
  let assert Ok(staged) =
    model.run(model.cascade([inner]), context(), sources())
  assert staged.reads == held.reads([read("llm", "s3")])
  assert staged.explanation == expected
  let assert Ok(wrapped) =
    model.run(
      model.new(fn(c, s) { model.run(inner, c, s) }),
      context(),
      sources(),
    )
  assert wrapped.reads == held.reads([read("llm", "s3")])
  assert wrapped.explanation == expected

  // One reading of the explanation serves the model, the export and an
  // application: the abstentions in the order the stages ran, through the
  // cascade inside, and the explanation of the stage that answered.
  let assert Ok(outer) =
    model.run(model.cascade([declines(), inner]), context(), sources())
  assert vocabulary.abstained(outer.explanation)
    == [
      Abstention(
        reads: held.reads([read("classifier", "s2")]),
        reason: "unsure",
      ),
      Abstention(reads: held.reads([read("rule", "s1")]), reason: "no rule"),
    ]
  assert vocabulary.answering(outer.explanation) == RuleFired("probe")
  assert vocabulary.abstained(RuleFired("probe")) == []
  assert vocabulary.answering(RuleFired("probe")) == RuleFired("probe")
}

pub fn a_reporting_stage_is_believed_test() {
  // The tool read `lost` and failed; the agent received only `kept`.
  let agent = fn(answering: Bool) {
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("tool", "lost")
      case answering {
        True -> Ok(answer("x", [read("tool", "kept")]))
        False ->
          Error(model.Failure(
            cause: model.Declined("no"),
            evidence: [],
            reads: held.reads([
              read("tool", "kept"),
            ]),
          ))
      }
    })
  }
  let assert Ok(abstained) =
    model.run(model.cascade([agent(False), answers()]), context(), sources())
  let assert Cascaded(first: Abstention(reads:, reason: "no"), rest: [], ..) =
    abstained.explanation
  assert reads == held.reads([read("tool", "kept")])
  let assert Ok(answered) =
    model.run(model.cascade([agent(True)]), context(), sources())
  assert answered.reads == held.reads([read("tool", "kept")])
}

pub fn a_reporting_stage_that_reports_no_reads_has_none_test() {
  // The tool read `lost` and failed, and the agent received nothing: the
  // read is on no record, in a cascade as when the model runs alone
  // (ADR 0009).
  let answering =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("tool", "lost")
      Ok(answer("x", []))
    })
  let assert Ok(alone) = model.run(answering, context(), sources())
  assert alone.reads == vocabulary.no_reads
  let assert Ok(staged) =
    model.run(model.cascade([answering]), context(), sources())
  assert staged.reads == vocabulary.no_reads

  // Abstaining: the abstention holds no read, and neither does the
  // failure when no stage answers.
  let declining =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("tool", "lost")
      Error(model.failure(model.Declined("no")))
    })
  let assert Ok(after) =
    model.run(model.cascade([declining, answering]), context(), sources())
  assert after.reads == vocabulary.no_reads
  assert after.explanation
    == Cascaded(
      first: Abstention(reads: vocabulary.no_reads, reason: "no"),
      rest: [],
      answer: RuleFired("probe"),
    )
  assert model.run(model.cascade([declining]), context(), sources())
    == Error(model.failure(model.Declined("no stage of the cascade answered")))

  // Failing otherwise: the failure that stops the cascade holds no read.
  let failing =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("tool", "lost")
      Error(model.failure(model.ProviderFailed("llm", "503")))
    })
  assert model.run(model.cascade([failing]), context(), sources())
    == Error(model.failure(model.ProviderFailed("llm", "503")))
}

pub fn a_reporting_model_keeps_its_count_inside_an_observed_one_test() {
  // The tool read `lost` and failed; the agent received only `kept`, or
  // nothing. An observed model that runs the agent, alone or as a stage
  // of a cascade, must not put `lost` on its own record: the read is the
  // agent's to count, and the agent did not count it (ADR 0009).
  let agent = fn(reports: List(Ref), answering: Bool) {
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("tool", "lost")
      case answering {
        True -> Ok(answer("x", reports))
        False ->
          Error(model.Failure(
            cause: model.Declined("no"),
            evidence: [],
            reads: held.reads(reports),
          ))
      }
    })
  }
  let around = fn(inner: model.Model(String)) {
    model.new(fn(c, sources: model.Sources) {
      let _ = sources.read("a", "0")
      let ran = model.run(inner, c, sources)
      let _ = sources.read("z", "9")
      ran
    })
  }
  let kept = read("tool", "kept")
  // Alone: what the agent reported, in the place it ran.
  let assert Ok(alone) =
    model.run(around(agent([kept], True)), context(), sources())
  assert alone.reads == held.reads([read("a", "0"), kept, read("z", "9")])
  let assert Ok(silent) =
    model.run(around(agent([], True)), context(), sources())
  assert silent.reads == held.reads([read("a", "0"), read("z", "9")])
  // Failing: the same on the failure.
  let assert Error(failed) =
    model.run(around(agent([kept], False)), context(), sources())
  assert failed.reads == held.reads([read("a", "0"), kept, read("z", "9")])
  // As a stage that abstains: its reads are in its abstention, and the
  // read it did not report is nowhere.
  let assert Ok(staged) =
    model.run(
      around(model.cascade([agent([], False), answers()])),
      context(),
      sources(),
    )
  assert staged.reads
    == held.reads([read("a", "0"), read("llm", "s3"), read("z", "9")])
  assert vocabulary.abstained(staged.explanation)
    == [Abstention(reads: vocabulary.no_reads, reason: "no")]
  // A read the enclosing model made itself stays its own, also when a
  // stage that abstained made the same read.
  let same =
    model.new(fn(c, sources: model.Sources) {
      let _ = sources.read("rule", "s1")
      model.run(model.cascade([abstains(), answers()]), c, sources)
    })
  let assert Ok(shared) = model.run(same, context(), sources())
  assert shared.reads == held.reads([read("rule", "s1"), read("llm", "s3")])
}

pub fn an_abstention_keeps_a_bounded_reason_test() {
  // The reason is the model's text and is stored with every answer of the
  // cascade, so it is cut as a raise's reason is.
  let wordy =
    model.new(fn(_, _) {
      Error(model.failure(model.Declined(string.repeat("é", 2000))))
    })
  let assert Ok(recommended) =
    model.run(model.cascade([wordy, answers()]), context(), sources())
  let assert [Abstention(reason:, ..)] =
    vocabulary.abstained(recommended.explanation)
  assert bit_array.byte_size(bit_array.from_string(reason))
    <= model.max_reason_bytes
  assert string.ends_with(reason, "…")
  assert string.starts_with(reason, "ééé")

  // A short reason is kept as given.
  let assert Ok(short) =
    model.run(model.cascade([declines(), answers()]), context(), sources())
  let assert [Abstention(reason: "unsure", ..)] =
    vocabulary.abstained(short.explanation)
}

pub fn a_decline_backed_by_evidence_stops_the_cascade_test() {
  let exchange = Ref("exchange", "x1", "1")
  let backed =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("classifier", "s2")
      Error(model.Failure(
        cause: model.Declined("unsure"),
        evidence: [exchange],
        reads: vocabulary.no_reads,
      ))
    })
  let assert Error(failure) =
    model.run(
      model.cascade([abstains(), backed, answers()]),
      context(),
      sources(),
    )
  assert failure
    == model.Failure(
      cause: model.Declined("unsure"),
      evidence: [exchange],
      reads: held.reads([read("rule", "s1"), read("classifier", "s2")]),
    )
}

pub fn reads_keep_the_order_received_around_an_inner_run_test() {
  let inner =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("x", "1")
      Ok(answer("x", []))
    })
  let outer =
    model.new(fn(c, sources: model.Sources) {
      let _ = sources.read("a", "0")
      model.run(inner, c, sources)
    })
  let assert Ok(recommended) = model.run(outer, context(), sources())
  assert recommended.reads == held.reads([read("a", "0"), read("x", "1")])

  let failing_inner =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("x", "1")
      Error(model.failure(model.Undecodable("no")))
    })
  let failing_outer =
    model.new(fn(c, sources: model.Sources) {
      let _ = sources.read("a", "0")
      model.run(failing_inner, c, sources)
    })
  let assert Error(failure) = model.run(failing_outer, context(), sources())
  assert failure.reads == held.reads([read("a", "0"), read("x", "1")])
}

pub fn a_typed_reader_keeps_its_reads_when_decide_raises_test() {
  let typed =
    model.over_reporting(
      fn(_, sources: model.Sources) { sources.read("profile", "ana") },
      fn(_) { panic as "boom" },
    )
  let assert Error(failure) = model.run(typed, context(), sources())
  let assert model.Raised(_) = failure.cause
  assert failure.reads == held.reads([read("profile", "ana")])
}

fn archive() -> learning.Archive {
  Archive(
    render: fn(_) { Ok("prompt") },
    reads: fn(_) { [] },
    content: fn(ref: Ref) { Ok(ref.kind <> " " <> ref.id) },
  )
}

pub fn the_export_holds_what_abstaining_stages_read_test() {
  let w = world.new()
  let assert Ok(recommended) = model.run(cascade(), context(), sources())
  let _ = recommend(w, "k4", recommended)
  let assert Ok(_) =
    world.in_tx(w, world.open_and_decide(
      desk(),
      _,
      proposing.key_of("k4"),
      world.felipe,
      Approve,
    ))
  let assert Ok(example) =
    learning.example(
      world.read(w, desk(), proposing.key_of("k4")),
      as_of: memory.now(w.db),
      from: archive(),
    )
  assert list.map(learning.reads(example), fn(pair) { { pair.0 }.id })
    == ["s1", "s2", "s3"]
  // So the same cascade replays from the record alone.
  assert learning.replay([example], cascade(), same: fn(a, b) { a == b })
    == Replay(
      tally: Tally(agreed: 1, judged: 1, rejected: 0, right: 0, assessed: 0),
      unanswered: [],
    )
  // The stages fail on a read the example does not hold, so `unanswered`
  // being empty above says the replay supplied every one of them: without
  // the reads of the stages that abstained, the first stage is unanswered.
  let without_abstained =
    model.recorded(
      context: learning.context(example),
      reads: list.drop(learning.reads(example), 2),
    )
  let assert Error(failure) =
    model.run(cascade(), learning.known(example).context, without_abstained)
  assert failure.cause == model.NotRecorded("rule", "s1")
}

pub fn an_archive_read_is_kept_once_test() {
  // The record holds the balance read once. The archive returns it twice,
  // and a read the record does not hold twice: the first is not added at
  // all, and the second is added once.
  let w = world.new()
  let balance = read("balance", "a")
  let elsewhere = read("ledger", "b")
  let on_record = balance
  let _ = recommend(w, "k6", answer("x", [balance]))
  let assert Ok(example) =
    learning.example(
      world.read(w, desk(), proposing.key_of("k6")),
      as_of: memory.now(w.db),
      from: Archive(..archive(), reads: fn(_) {
        [on_record, elsewhere, on_record, elsewhere]
      }),
    )
  assert list.map(learning.reads(example), fn(pair) { pair.0 })
    == [on_record, elsewhere]
  let assert [#("balance", balances), #("ledger", ledgers)] =
    learning.read_tally([example])
  assert #(learning.times(balances), learning.times(ledgers)) == #(1, 1)
}

type Counter

@external(erlang, "decisions_test_ffi", "new_counter")
fn new_counter() -> Counter

@external(erlang, "decisions_test_ffi", "next")
fn next(counter: Counter) -> Int

pub fn a_read_two_stages_made_replays_as_both_received_it_test() {
  // The rate moves between the two stages' reads, but a run reads a
  // snapshot: the stage that abstained and the stage that answered both
  // received revision 1. So the export holds one content for the read, and
  // a replay of the same cascade gives each stage what it received.
  let rate = fn(revision) {
    model.reference(
      name: "rate",
      argument: "brl",
      content: "rate at revision " <> revision,
    )
  }
  let moving = fn() {
    let counter = new_counter()
    model.Sources(..sources(), read: fn(_, _) {
      Ok("rate at revision " <> int.to_string(next(counter)))
    })
  }
  let abstaining =
    model.new(fn(_, sources: model.Sources) {
      use content <- result.try(sources.read("rate", "brl"))
      Error(model.failure(model.Declined(content)))
    })
  let answering =
    model.new(fn(_, sources: model.Sources) {
      use content <- result.map(sources.read("rate", "brl"))
      answer(content, [])
    })
  let cascade = model.cascade([abstaining, answering])
  let assert Ok(recommended) = model.run(cascade, context(), moving())
  assert recommended.reads == held.reads([rate("1")])
  let assert Cascaded(
    first: Abstention(reads: abstained, reason: "rate at revision 1"),
    ..,
  ) = recommended.explanation
  assert vocabulary.received(abstained) == [rate("1")]

  let w = world.new()
  let _ = recommend(w, "k5", recommended)
  // The evidence of the first content, as `capture` would have kept it.
  let content = fn(ref: Ref) {
    case ref == rate("1") {
      True -> Ok("rate at revision 1")
      False -> Error(model.failure(model.NotRecorded(ref.kind, ref.id)))
    }
  }
  let assert Ok(example) =
    learning.example(
      world.read(w, desk(), proposing.key_of("k5")),
      as_of: memory.now(w.db),
      from: Archive(
        render: fn(_) { Ok("prompt") },
        reads: fn(_) { [] },
        content:,
      ),
    )
  assert list.map(learning.reads(example), fn(pair) { pair.1 })
    == ["rate at revision 1"]
  let assert Ok(replayed) = learning.answer(example, cascade)
  assert replayed == recommended

  // A model that reads the rate itself and then runs the cascade: the
  // stages receive the model's content, so the record holds one content.
  let outer =
    model.new(fn(context, sources: model.Sources) {
      use _ <- result.try(sources.read("rate", "brl"))
      model.run(cascade, context, sources)
    })
  let assert Ok(recommended) = model.run(outer, context(), moving())
  let assert Cascaded(first: Abstention(reads: abstained, ..), ..) =
    recommended.explanation
  // The model's own read and the answering stage's are one read.
  assert vocabulary.received(abstained) == [rate("1")]
  assert vocabulary.received(recommended.reads) == [rate("1")]
}

// -- Which reads a point makes -----------------------------------------------------

pub fn read_tally_counts_reads_per_name_by_judgment_test() {
  let w = world.new()
  let finance = world.felipe
  let decide = fn(key, verdict) {
    let assert Ok(_) =
      world.in_tx(w, world.open_and_decide(desk(), _, key, finance, verdict))
    Nil
  }
  // Agreed, after a failed attempt that read the balance. The
  // recommendation names the balance twice; it counts once.
  fail(
    w,
    "o1",
    model.Failure(
      cause: model.Raised("x"),
      evidence: [],
      reads: held.reads([
        read("balance", "a"),
      ]),
    ),
  )
  let _ =
    recommend_expected(
      w,
      "o1",
      answer("x", [
        read("balance", "a"),
        read("ledger", "b"),
        read("balance", "a"),
      ]),
    )
  decide(proposing.key_of("o1"), Approve)
  // Corrected.
  let _ = recommend(w, "o2", answer("y", [read("balance", "c")]))
  decide(proposing.key_of("o2"), Correct("z", Reason("wrong", None)))
  // Rejected.
  let _ = recommend(w, "o3", answer("w", [read("ledger", "d")]))
  decide(proposing.key_of("o3"), Reject(Reason("wrong", None)))
  // Not judged yet.
  let _ = recommend(w, "o4", answer("v", [read("fx", "e")]))

  let examples =
    list.map(["o1", "o2", "o3", "o4"], fn(key) {
      let assert Ok(example) =
        learning.example(
          world.read(w, desk(), proposing.key_of(key)),
          as_of: memory.now(w.db),
          from: archive(),
        )
      example
    })
  assert learning.read_tally(examples)
    == [
      #(
        "balance",
        ReadTally(
          examples: 2,
          agreed: 1,
          corrected: 1,
          rejected: 0,
          unjudged: 0,
          failed: 1,
        ),
      ),
      #(
        "ledger",
        ReadTally(
          examples: 2,
          agreed: 1,
          corrected: 0,
          rejected: 1,
          unjudged: 0,
          failed: 0,
        ),
      ),
      #(
        "fx",
        ReadTally(
          examples: 1,
          agreed: 0,
          corrected: 0,
          rejected: 0,
          unjudged: 1,
          failed: 0,
        ),
      ),
    ]
  // The times a read was made are the sum of its five counts.
  assert list.map(learning.read_tally(examples), fn(pair) {
      learning.times(pair.1)
    })
    == [3, 2, 1]
  assert learning.read_tally([]) == []
}

pub fn a_hand_built_recommendation_is_what_the_store_gives_back_test() {
  // A proposal built by hand names a read twice, on the recommendation and
  // on a stage that abstained. What `recommend_once` returns is what the
  // store gives back, and the card shows each read once.
  let w = world.new()
  let balance = read("balance", "a")
  let recommended =
    recommend(
      w,
      "k-hand",
      Recommendation(
        ..answer("x", [balance, balance]),
        explanation: Cascaded(
          first: Abstention(
            reads: held.reads([balance, balance]),
            reason: "no rule",
          ),
          rest: [],
          answer: RuleFired("probe"),
        ),
      ),
    )
  let reread = world.read(w, desk(), proposing.key_of("k-hand"))
  assert recommended.recommendation == reread.recommendation
  assert reread.recommendation.reads == held.reads([balance])
}

pub fn reads_built_by_hand_refuse_two_contents_for_one_read_test() {
  // A reference given again is one read; two contents for one read are
  // refused, not repaired.
  let balance = read("balance", "a")
  let other = Ref("balance", "a", "other")
  let assert Ok(once) = vocabulary.reads([balance, balance])
  assert vocabulary.received(once) == [balance]
  assert vocabulary.reads([balance, read("ledger", "b"), other])
    == Error(vocabulary.TwoContents(
      name: "balance",
      argument: "a",
      first: balance,
      second: other,
    ))
  assert vocabulary.received(vocabulary.no_reads) == []
}

pub fn a_run_that_received_one_read_from_two_worlds_fails_test() {
  // The model reads the balance, then runs an agent over sources of its
  // own that answer the same read with other content; the agent reports
  // it, so the model receives both. No replay could give both readers what
  // they received, so the run fails and keeps no reads. (A read the model
  // only names, rather than receives from an agent, gives way to the read
  // it made: ADR 0089.)
  let elsewhere =
    model.Sources(..sources(), read: fn(_, _) { Ok("another world") })
  let outer =
    model.new(fn(context, sources: model.Sources) {
      let _ = sources.read("balance", "a")
      model.run(
        model.reporting(fn(_, inner: model.Sources) {
          use content <- result.map(inner.read("balance", "a"))
          answer(content, [
            model.reference(name: "balance", argument: "a", content:),
          ])
        }),
        context,
        elsewhere,
      )
    })
  assert model.run(outer, context(), sources())
    == Error(model.failure(model.Contradicted(read: "balance", argument: "a")))
}

pub fn two_contents_for_one_read_are_refused_at_write_test() {
  // The public decoders read reads strictly, so a caller cannot decode two
  // contents for one read; and whatever path builds such reads, the store
  // refuses to write them, on a recommendation, across its abstentions, or
  // on a failed attempt.
  let one = Ref("rate", "brl", "1")
  let two = Ref("rate", "brl", "2")
  let both = json.to_string(json.array([one, two], wire.ref))
  let assert Error(_) = json.parse(both, wire.reads_decoder())
  let conflict =
    vocabulary.TwoContents(
      name: "rate",
      argument: "brl",
      first: one,
      second: two,
    )
  let w = world.new()
  let proposal = fn(recommendation) {
    proposing.proposal(
      trigger: Trigger("probe", "k-two"),
      about: world.clinica,
      context: context(),
      recommending: recommendation,
    )
  }
  let across =
    Recommendation(
      ..answer("x", [two]),
      explanation: Cascaded(
        first: Abstention(reads: held.reads([one]), reason: "no rule"),
        rest: [],
        answer: RuleFired("probe"),
      ),
    )
  assert world.in_tx(w, proposing.recommend(desk(), _, proposal(across)))
    == Error(decisions.ContradictoryReads(
      vocabulary.TwoContents(..conflict, first: one, second: two),
    ))
  // Nothing was written.
  let assert Error(decisions.UnknownOccurrence) =
    world.in_tx(w, decisions.read(
      desk(),
      _,
      occurrence: proposing.key_of("k-two"),
    ))
}

pub fn an_archive_read_named_by_the_library_is_one_read_test() {
  // A source named the rate by a revision of its own. An archive that
  // names the read the library's way gives one content under two
  // references: one read, not two contents.
  let w = world.new()
  let old = Ref("rate", "brl", "v7")
  let named = model.reference(name: "rate", argument: "brl", content: "5.1")
  let _ = recommend(w, "k-v7", answer("x", [old]))
  let content = fn(ref: Ref) {
    case ref == old || ref == named {
      True -> Ok("5.1")
      False -> Error(model.failure(model.NotRecorded(ref.kind, ref.id)))
    }
  }
  let assert Ok(example) =
    learning.example(
      world.read(w, desk(), proposing.key_of("k-v7")),
      as_of: memory.now(w.db),
      from: Archive(
        render: fn(_) { Ok("prompt") },
        reads: fn(_) { [named] },
        content:,
      ),
    )
  assert learning.reads(example) == [#(old, "5.1")]
}

pub fn a_record_whose_own_reads_disagree_is_corrupt_test() {
  // The store refuses to write one read under two references, so a record
  // that holds it was not written by the library: its abstaining stage
  // received the rate at one revision and its answer at another. The
  // export refuses the record, whatever the archive says.
  let one = Ref("rate", "brl", "1")
  let two = Ref("rate", "brl", "2")
  let w = world.new()
  let _ = recommend(w, "k-corrupt", answer("x", [two]))
  let stored = world.read(w, desk(), proposing.key_of("k-corrupt"))
  let corrupt =
    occurrence.Occurrence(
      ..stored,
      entries: list.map(stored.entries, fn(item) {
        case item.event {
          entry.Recommended(
            point:,
            parent:,
            requester:,
            context:,
            recommendation:,
            valid_until:,
          ) ->
            entry.Entry(
              ..item,
              event: entry.Recommended(
                point:,
                parent:,
                requester:,
                context:,
                valid_until:,
                recommendation: Recommendation(
                  ..recommendation,
                  explanation: Cascaded(
                    first: Abstention(reads: held.reads([one]), reason: "no"),
                    rest: [],
                    answer: RuleFired("probe"),
                  ),
                ),
              ),
            )
          _ -> item
        }
      }),
    )
  let content = fn(ref: Ref) { Ok(ref.revision) }
  assert learning.example(
      corrupt,
      as_of: memory.now(w.db),
      from: Archive(
        render: fn(_) { Ok("prompt") },
        reads: fn(_) { [] },
        content:,
      ),
    )
    == Error(learning.CorruptRecord(
      name: "rate",
      argument: "brl",
      first: one,
      second: two,
    ))
}

pub fn an_archive_that_disagrees_with_the_record_is_refused_test() {
  // The record holds the rate at revision 1. An archive that names the
  // read at revision 2 contradicts it, and one that names a reference it
  // cannot resolve cannot say it agrees: both are the archive's fault, not
  // the record's.
  let one = Ref("rate", "brl", "1")
  let two = Ref("rate", "brl", "2")
  let lost = Ref("rate", "brl", "lost")
  let w = world.new()
  let _ = recommend(w, "k-archive", answer("x", [one]))
  let content = fn(ref: Ref) {
    case ref == lost {
      True -> Error(model.failure(model.NotRecorded(ref.kind, ref.id)))
      False -> Ok(ref.revision)
    }
  }
  let export = fn(named) {
    learning.example(
      world.read(w, desk(), proposing.key_of("k-archive")),
      as_of: memory.now(w.db),
      from: Archive(
        render: fn(_) { Ok("prompt") },
        reads: fn(_) { named },
        content:,
      ),
    )
  }
  assert export([two])
    == Error(learning.ArchiveDisagrees(
      name: "rate",
      argument: "brl",
      kept: one,
      archive: two,
    ))
  assert export([lost])
    == Error(learning.ArchiveDisagrees(
      name: "rate",
      argument: "brl",
      kept: one,
      archive: lost,
    ))
  // The archive contradicting itself, on a read the record does not hold,
  // is the archive's fault too.
  let ledger = fn(revision) { Ref("ledger", "b", revision) }
  assert export([ledger("1"), ledger("2")])
    == Error(learning.ArchiveDisagrees(
      name: "ledger",
      argument: "b",
      kept: ledger("1"),
      archive: ledger("2"),
    ))
}

pub fn a_card_with_one_read_of_two_contents_does_not_decode_test() {
  // A card's reads, the answer's and each abstaining stage's, decode as
  // `vocabulary.reads` builds them: one read at two revisions in either
  // list is refused, and the card as rendered decodes.
  let w = world.new()
  let rate = fn(revision) { Ref("rate", "brl", revision) }
  let ledger = fn(revision) { Ref("ledger", "b", revision) }
  let _ =
    recommend(
      w,
      "k-card",
      Recommendation(
        ..answer("x", [rate("1")]),
        explanation: Cascaded(
          first: Abstention(reads: held.reads([ledger("1")]), reason: "no rule"),
          rest: [],
          answer: RuleFired("probe"),
        ),
      ),
    )
  let assert Ok(card) =
    world.in_tx(
      w,
      decisions.open(
        desk(),
        _,
        occurrence: proposing.key_of("k-card"),
        by: world.felipe,
        latest: fn(ref) { ref.revision },
      ),
    )
  let shown = view.of(card, content: fn(ref: Ref) { Ok(ref.revision) })
  let assert Ok(document) = view.to_json(shown, wire.text())
  let document = json.to_string(document)
  let decoded = fn(text) {
    blueprint.decode_json(view.codec(wire.text()), text)
  }
  assert decoded(document) == Ok(shown)
  // The card renders the answer's reads itself, and the explanation, with
  // each stage's reads, in the stored form, whose members are sorted.
  let card_ref = fn(ref: Ref) {
    [
      #("kind", json.string(ref.kind)),
      #("id", json.string(ref.id)),
      #("revision", json.string(ref.revision)),
    ]
  }
  let stored_ref = fn(ref: Ref) {
    [
      #("id", json.string(ref.id)),
      #("kind", json.string(ref.kind)),
      #("revision", json.string(ref.revision)),
    ]
  }
  let twice = fn(of: fn(String) -> Ref, members) {
    let listed = fn(refs) {
      json.to_string(json.array(refs, fn(ref) { json.object(members(ref)) }))
    }
    let text =
      string.replace(document, listed([of("1")]), listed([of("1"), of("2")]))
    assert text != document
    text
  }
  // The answer's reads.
  let assert Error(_) = decoded(twice(rate, card_ref))
  // The abstaining stage's reads.
  let assert Error(_) = decoded(twice(ledger, stored_ref))
}

pub fn a_report_that_disagrees_with_what_the_run_answered_contradicts_test() {
  // One rule, alone or nested: a reporting agent that reads the balance
  // and reports it at another revision than the library gives the content
  // the run answered contradicts the run; reporting the library's own
  // reference is believed.
  let reporting = fn(revision: fn(String) -> Ref) {
    model.reporting(fn(_, sources: model.Sources) {
      use content <- result.map(sources.read("balance", "a"))
      answer(content, [revision(content)])
    })
  }
  let own = fn(_) { Ref("balance", "a", "agent-7") }
  let library = fn(content) {
    model.reference(name: "balance", argument: "a", content:)
  }
  let contradicted =
    Error(model.failure(model.Contradicted(read: "balance", argument: "a")))
  assert model.run(reporting(own), context(), sources()) == contradicted
  let nested = fn(agent) {
    model.new(fn(context, sources: model.Sources) {
      let _ = sources.read("balance", "a")
      model.run(agent, context, sources)
    })
  }
  // Nested, the observed model around it passes the failure on, with the
  // read it made itself.
  let assert Error(failure) =
    model.run(nested(reporting(own)), context(), sources())
  assert failure.cause == model.Contradicted(read: "balance", argument: "a")
  let assert Ok(believed) = model.run(reporting(library), context(), sources())
  assert vocabulary.received(believed.reads) == [read("balance", "a")]
  let assert Ok(believed) =
    model.run(nested(reporting(library)), context(), sources())
  assert vocabulary.received(believed.reads) == [read("balance", "a")]
}
