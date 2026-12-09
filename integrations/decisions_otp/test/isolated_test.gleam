//// Model calls in processes of their own, and replay over processes.

import decisions
import decisions/ending
import decisions/learning.{Archive}
import decisions/model
import decisions/vocabulary.{
  type Manifest, Approve, Classifier, Manifest, Recommendation, Ref, RuleFired,
  Rules, Trigger, Validator,
}
import decisions_otp/isolated
import decisions_otp/replay
import decisions_otp/store
import decisions_otp/telemetry
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import sinal
import sinal/correlation
import support/lab

fn context() -> Manifest {
  Manifest(refs: [], renderer: "lab-1")
}

pub fn a_model_that_raises_is_raised_and_the_caller_lives_test() {
  let raises = model.new(fn(_, _) { panic as "the model raised" })
  let assert Error(model.Failure(cause: model.Raised(_), ..)) =
    model.run(
      isolated.model(raises, within: duration.seconds(1), heap: lab.heap()),
      context(),
      model.recorded(context: [], reads: []),
    )
}

pub fn a_model_that_hangs_is_killed_at_its_deadline_test() {
  let started = process.new_subject()
  let hangs =
    model.new(fn(_, _) {
      process.send(started, process.self())
      process.sleep_forever()
      Error(model.failure(model.Declined("unreachable")))
    })
  let before = now_ms()
  let outcome =
    model.run(
      isolated.model(hangs, within: duration.milliseconds(50), heap: lab.heap()),
      context(),
      model.recorded(context: [], reads: []),
    )
  let took = now_ms() - before
  assert outcome
    == Error(model.failure(model.Deadline(duration.milliseconds(50))))
  // Not before the deadline. How long after it depends on the machine's
  // load; what holds whatever the load is that the model is gone.
  assert took >= 50
  // The model's process is gone, not left running: `run` returned only
  // after it was seen to exit.
  let assert Ok(pid) = process.receive(started, 0)
  assert !process.is_alive(pid)
}

pub fn the_reads_a_model_received_are_on_its_recommendation_test() {
  let reading =
    model.new(fn(_, sources: model.Sources) {
      use content <- result.try(sources.read("customer", "ana"))
      Ok(Recommendation(
        output: content,
        by: Rules("r", "1"),
        explanation: RuleFired("r"),
        signals: [],
        reads: vocabulary.no_reads,
      ))
    })
  let ref = model.reference(name: "customer", argument: "ana", content: "Ana")
  let assert Ok(recommendation) =
    model.run(
      isolated.model(reading, within: duration.seconds(1), heap: lab.heap()),
      context(),
      model.recorded(context: [], reads: [#(ref, "Ana")]),
    )
  assert recommendation.output == "Ana"
  assert recommendation.reads == lab.reads([ref])
}

pub fn the_reads_a_model_received_cross_back_as_received_test() {
  let ref = model.reference(name: "customer", argument: "ana", content: "Ana")
  let sources = model.recorded(context: [], reads: [#(ref, "Ana")])
  let isolate = fn(inner) {
    isolated.model(inner, within: duration.seconds(1), heap: lab.heap())
  }
  let answer = fn(reads) {
    Recommendation(
      output: "x",
      by: Rules("r", "1"),
      explanation: RuleFired("r"),
      signals: [],
      reads:,
    )
  }
  // A read made twice crosses back once.
  let twice =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      let _ = sources.read("customer", "ana")
      Ok(answer(vocabulary.no_reads))
    })
  let assert Ok(recommendation) = model.run(isolate(twice), context(), sources)
  assert recommendation.reads == lab.reads([ref])

  // A model that fails after a read keeps the read on its failure, and so
  // does one that raises in its process.
  let fails =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      Error(model.failure(model.Undecodable("not json")))
    })
  assert model.run(isolate(fails), context(), sources)
    == Error(model.Failure(
      cause: model.Undecodable("not json"),
      evidence: [],
      reads: lab.reads([
        ref,
      ]),
    ))
  let raises =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      panic as "the model raised"
    })
  let assert Error(model.Failure(cause: model.Raised(_), evidence: [], reads:)) =
    model.run(isolate(raises), context(), sources)
  assert reads == lab.reads([ref])

  // A reporting model is believed across the process boundary: a read its
  // tool made and lost is on neither its answer nor its failure.
  let reports = fn(answering: Bool) {
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      case answering {
        True -> Ok(answer(vocabulary.no_reads))
        False -> Error(model.failure(model.ProviderFailed("llm", "503")))
      }
    })
  }
  let assert Ok(reported) =
    model.run(isolate(reports(True)), context(), sources)
  assert reported.reads == vocabulary.no_reads
  assert model.run(isolate(reports(False)), context(), sources)
    == Error(model.failure(model.ProviderFailed("llm", "503")))

  // A cascade's abstaining stage keeps its reads in the explanation.
  let declines =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      Error(model.failure(model.Declined("no rule")))
    })
  let assert Ok(cascaded) =
    model.run(
      isolate(model.cascade([declines, reports(True)])),
      context(),
      sources,
    )
  assert cascaded.reads == vocabulary.no_reads
  assert vocabulary.abstained(cascaded.explanation)
    == [
      vocabulary.Abstention(reads: lab.reads([ref]), reason: "no rule"),
    ]

  // An observed model killed at its deadline never answered, but the
  // caller counted what it received as it arrived, so the failure has it.
  let hangs = fn(counting) {
    counting(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      process.sleep_forever()
      Ok(answer(vocabulary.no_reads))
    })
  }
  let killed = fn(inner) {
    model.run(
      isolated.model(inner, within: duration.milliseconds(30), heap: lab.heap()),
      context(),
      sources,
    )
  }
  assert killed(hangs(model.new))
    == Error(model.Failure(
      cause: model.Deadline(duration.milliseconds(30)),
      evidence: [],
      reads: lab.reads([ref]),
    ))
  // A reporting model that was killed reported nothing.
  assert killed(hangs(model.reporting))
    == Error(model.failure(model.Deadline(duration.milliseconds(30))))

  // An observed model whose agent reports its own reads keeps that count
  // across the boundary: a read the agent asked for and did not report is
  // on no record, whether the model answers or is killed.
  let ledger = model.reference(name: "ledger", argument: "ana", content: "800")
  let both =
    model.recorded(context: [], reads: [#(ref, "Ana"), #(ledger, "800")])
  let agent =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("ledger", "ana")
      Ok(answer(vocabulary.no_reads))
    })
  let around = fn(hang: Bool) {
    model.new(fn(context, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      use recommendation <- result.try(model.run(agent, context, sources))
      case hang {
        True -> process.sleep_forever()
        False -> Nil
      }
      Ok(recommendation)
    })
  }
  let isolate_short = fn(inner) {
    isolated.model(inner, within: duration.milliseconds(30), heap: lab.heap())
  }
  let assert Ok(answered) =
    model.run(isolate_short(around(False)), context(), both)
  assert answered.reads == lab.reads([ref])
  let assert Error(failure) =
    model.run(isolate_short(around(True)), context(), both)
  assert failure.reads == lab.reads([ref])
}

pub fn an_isolated_child_reads_the_snapshot_of_the_run_around_it_test() {
  // A source whose content changes on every call. The model reads the rate
  // in its own process, runs an isolated child that reads it too, and reads
  // it again: all three receive the first content (ADR 0082).
  let calls = process.new_subject()
  let moving =
    model.Sources(resolve: fn(_) { Ok("") }, read: fn(_, _) {
      process.send(calls, Nil)
      Ok("rate " <> int.to_string(unique()))
    })
  let rate = fn(sources: model.Sources) { sources.read("rate", "brl") }
  let child =
    isolated.model(
      model.new(fn(_, sources) {
        use body <- result.map(rate(sources))
        Recommendation(
          output: body,
          by: Rules("r", "1"),
          explanation: RuleFired("r"),
          signals: [],
          reads: vocabulary.no_reads,
        )
      }),
      within: duration.seconds(1),
      heap: lab.heap(),
    )
  let outer =
    model.new(fn(context, sources) {
      use before <- result.try(rate(sources))
      use inner <- result.try(model.run(child, context, sources))
      use after <- result.map(rate(sources))
      Recommendation(
        ..inner,
        output: before <> " | " <> inner.output <> " | " <> after,
      )
    })
  let assert Ok(recommendation) = model.run(outer, context(), moving)
  let assert [one, two, three] = string.split(recommendation.output, " | ")
  assert one == two && two == three
  // The source was asked once.
  assert process.receive(calls, 0) == Ok(Nil)
  assert process.receive(calls, 0) == Error(Nil)

  // The child reads first, and the model after it.
  let child_first =
    model.new(fn(context, sources) {
      use inner <- result.try(model.run(child, context, sources))
      use after <- result.map(rate(sources))
      Recommendation(..inner, output: inner.output <> " | " <> after)
    })
  let assert Ok(recommendation) = model.run(child_first, context(), moving)
  let assert [one, two] = string.split(recommendation.output, " | ")
  assert one == two
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

pub fn a_failed_isolated_model_records_what_it_received_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.received", None), lab.proceeding())
  let ref = model.reference(name: "customer", argument: "ana", content: "Ana")
  let fails =
    model.new(fn(_, sources: model.Sources) {
      let _ = sources.read("customer", "ana")
      Error(model.failure(model.Undecodable("not json")))
    })
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key: "m-reads",
      trigger: Trigger("lab", "m-reads"),
      about: lab.ana,
    ))
  let assert Ok(isolated.Failed(failure:, attempts: [attempt])) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request: isolated.Request(
        source: "isolated_test",
        key: lab.key_of("m-reads"),
        context: context(),
        sources: model.recorded(context: [], reads: [#(ref, "Ana")]),
      ),
      model: isolated.model(
        fails,
        within: duration.seconds(1),
        heap: lab.heap(),
      ),
    )
  assert failure.reads == lab.reads([ref])
  // The attempt on the record says what the model had.
  assert attempt.failure == failure
  let assert Error(decisions.NotRecommended(attempts: [recorded])) =
    store.transaction(s, decisions.read(
      desk,
      _,
      occurrence: lab.key_of("m-reads"),
    ))
  assert recorded.failure.reads == lab.reads([ref])
}

pub fn a_failed_model_is_recorded_and_reported_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.modelled", None), lab.proceeding())
  let reports = process.new_subject()
  let attachment =
    sinal.observe(telemetry.model_failed(), fn(_, metadata) {
      process.send(reports, metadata)
    })
  let request =
    isolated.Request(
      source: "isolated_test",
      key: lab.key_of("m-1"),
      context: context(),
      sources: model.recorded(context: [], reads: []),
    )
  let hangs =
    model.new(fn(_, _) {
      process.sleep_forever()
      Error(model.failure(model.Declined("unreachable")))
    })
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key: "m-1",
      trigger: Trigger("lab", "m-1"),
      about: lab.ana,
    ))
  let assert Ok(isolated.Failed(
    failure: model.Failure(cause: model.Deadline(_), ..),
    attempts: [_],
  )) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request:,
      model: isolated.model(
        hangs,
        within: duration.milliseconds(20),
        heap: lab.heap(),
      ),
    )
  let _ = sinal.detach(attachment)
  let assert Ok(report) = process.receive(reports, 100)
  assert report.failure == telemetry.ModelDeadline
  assert report.occurrence == "m-1"
  assert report.correlation == correlation.from_key("m-1")
  let assert Error(decisions.NotRecommended(attempts: [_])) =
    store.transaction(s, decisions.read(desk, _, occurrence: lab.key_of("m-1")))
}

pub fn a_parallel_replay_tallies_as_the_sequential_one_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.replayed", None), lab.asking("support"))
  let dora = Validator("dora", ["support"])
  let known =
    list.map(lab.numbers(1, 400), fn(n) {
      let key = "e-" <> int.to_string(n)
      let assert Ok(_) =
        store.transaction(s, lab.recommend(
          desk,
          _,
          key,
          about: lab.clinica,
          output: case n % 3 {
            0 -> "spam"
            _ -> "ok"
          },
          by: Classifier("moderation", "v1"),
          score: 0.5,
        ))
      let assert Ok(decided) =
        store.transaction(s, lab.open_and_decide(
          desk,
          _,
          lab.key_of(key),
          dora,
          Approve,
        ))
      decided
    })
  let archive =
    Archive(
      render: fn(_) { Ok("prompt") },
      reads: fn(_) { [] },
      content: fn(ref) { Ok(ref.id) },
    )
  let assert Ok(examples) =
    list.try_map(known, learning.example(_, as_of: store.now(s), from: archive))
  // A candidate that says "ok" for every post, and raises on a few.
  let candidate =
    model.new(fn(context: Manifest, _) {
      case context.refs {
        [Ref(id: "e-7", ..)] | [Ref(id: "e-250", ..)] ->
          panic as "the candidate raised"
        _ ->
          Ok(Recommendation(
            "ok",
            Rules("candidate", "1"),
            RuleFired("r"),
            [],
            vocabulary.no_reads,
          ))
      }
    })
  let same = fn(a, b) { a == b }
  let sequential = learning.replay(examples, candidate, same:)
  let parallel = replay.replay(examples, candidate, same:, across: 8)
  assert parallel == sequential
  assert sequential.tally.judged == 398
  assert list.map(sequential.unanswered, fn(pair) { pair.0 })
    == [lab.key_of("e-7"), lab.key_of("e-250")]
}

pub fn a_bounded_map_keeps_order_and_reports_a_death_test() {
  let results =
    replay.map(lab.numbers(1, 20), 3, fn(n) {
      case n {
        13 -> {
          process.kill(process.self())
          0
        }
        _ -> n * 2
      }
    })
  assert list.length(results) == 20
  let assert Ok(Ok(2)) = list.first(results)
  let assert [Error(_)] = list.filter(results, result.is_error)
}

@external(erlang, "decisions_otp_ffi", "monotonic_us")
fn monotonic_us() -> Int

fn now_ms() -> Int {
  monotonic_us() / 1000
}

/// A model that allocates far more than its bound, well within its
/// deadline, is killed and reported as raised; the caller lives.
pub fn a_model_that_outgrows_its_heap_is_raised_test() {
  let hoards =
    model.new(fn(_, _) {
      // About 80 MB of list cells.
      let hoard = list.repeat(Nil, 5_000_000)
      Ok(Recommendation(
        output: int.to_string(list.length(hoard)),
        by: Rules("r", "1"),
        explanation: RuleFired("r"),
        signals: [],
        reads: vocabulary.no_reads,
      ))
    })
  let assert Ok(heap) = isolated.heap_limit(megabytes: 10)
  let assert Error(model.Failure(cause: model.Raised(reason), ..)) =
    model.run(
      isolated.model(hoards, within: duration.seconds(10), heap:),
      context(),
      model.recorded(context: [], reads: []),
    )
  assert string.contains(reason, "10 MB")
}

/// A heap limit is a whole number of megabytes, at least one: zero, which
/// the runtime reads as "no limit", cannot be asked for.
pub fn a_heap_limit_is_at_least_a_megabyte_test() {
  assert isolated.heap_limit(megabytes: 0) == Error(Nil)
  assert isolated.heap_limit(megabytes: -1) == Error(Nil)
  let assert Ok(heap) = isolated.heap_limit(megabytes: 1)
  assert isolated.heap_limit_megabytes(heap) == 1
}

pub fn a_model_after_a_killed_reporting_child_counts_its_own_reads_test() {
  // An observed model runs an isolated agent that reports its reads. The
  // agent reads, then hangs, and is killed at its deadline while it is
  // stopping the caller's run counting. The model then reads the ledger
  // itself: that read is its own and is on its record.
  let rate = model.reference(name: "rate", argument: "brl", content: "5.1")
  let ledger = model.reference(name: "ledger", argument: "ana", content: "800")
  let sources =
    model.recorded(context: [], reads: [#(rate, "5.1"), #(ledger, "800")])
  let agent =
    model.reporting(fn(_, sources: model.Sources) {
      let _ = sources.read("rate", "brl")
      process.sleep_forever()
      Error(model.failure(model.Declined("unreachable")))
    })
  let outer =
    model.new(fn(context, sources: model.Sources) {
      let assert Error(model.Failure(cause: model.Deadline(_), ..)) =
        model.run(
          isolated.model(
            agent,
            within: duration.milliseconds(30),
            heap: lab.heap(),
          ),
          context,
          sources,
        )
      use _ <- result.map(sources.read("ledger", "ana"))
      Recommendation(
        output: "after the kill",
        by: Rules("r", "1"),
        explanation: RuleFired("r"),
        signals: [],
        reads: vocabulary.no_reads,
      )
    })
  let assert Ok(recommendation) = model.run(outer, context(), sources)
  assert recommendation.reads == lab.reads([ledger])
}

pub fn a_tool_that_reads_after_its_child_was_killed_counts_in_the_run_test() {
  // A reporting agent in an isolated child starts a tool in a process of
  // its own and hangs; the child is killed at its deadline. The tool reads
  // the ledger after the kill, while the observed model around it still
  // runs: the read is counted as any read made in that run then (ADR 0088).
  let ledger = model.reference(name: "ledger", argument: "ana", content: "800")
  let sources = model.recorded(context: [], reads: [#(ledger, "800")])
  let tool_read = process.new_subject()
  let agent =
    model.reporting(fn(_, sources: model.Sources) {
      process.spawn_unlinked(fn() {
        process.sleep(80)
        process.send(tool_read, sources.read("ledger", "ana"))
      })
      process.sleep_forever()
      Error(model.failure(model.Declined("unreachable")))
    })
  let outer =
    model.new(fn(context, sources: model.Sources) {
      let assert Error(model.Failure(cause: model.Deadline(_), ..)) =
        model.run(
          isolated.model(
            agent,
            within: duration.milliseconds(30),
            heap: lab.heap(),
          ),
          context,
          sources,
        )
      // The child is gone; the tool reads after it.
      let assert Ok(Ok("800")) = process.receive(tool_read, 2000)
      Ok(Recommendation(
        output: "after the tool",
        by: Rules("r", "1"),
        explanation: RuleFired("r"),
        signals: [],
        reads: vocabulary.no_reads,
      ))
    })
  let assert Ok(recommendation) = model.run(outer, context(), sources)
  assert vocabulary.received(recommendation.reads) == [ledger]
}

/// One job delivered to two workers at once, both models failing: the
/// record keeps one failed attempt for the one try, because each worker
/// takes its try before its model runs and the second settles a stale
/// number. Each model sends a subject of its own when it starts and fails
/// only once the test, holding both, releases it.
pub fn one_try_failed_by_two_workers_is_recorded_once_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.twice", None), lab.proceeding())
  let key = "m-twice"
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key:,
      trigger: Trigger("lab", key),
      about: lab.ana,
    ))
  let ready = process.new_subject()
  let finished = process.new_subject()
  let fails =
    model.new(fn(_, _) {
      let release = process.new_subject()
      process.send(ready, release)
      let assert Ok(Nil) = process.receive(release, 5000)
      Error(model.failure(model.ProviderFailed("llm", "timed out")))
    })
  let request =
    isolated.Request(
      source: "isolated_test",
      key: lab.key_of(key),
      context: context(),
      sources: model.recorded(context: [], reads: []),
    )
  list.each([1, 2], fn(_) {
    process.spawn(fn() {
      let outcome =
        isolated.recommend(
          desk,
          in: store.transaction(s, _),
          request:,
          model: fails,
        )
      process.send(finished, outcome)
    })
  })
  // Both models run before either settles.
  let assert Ok(first) = process.receive(ready, 5000)
  let assert Ok(second) = process.receive(ready, 5000)
  process.send(first, Nil)
  process.send(second, Nil)
  let assert Ok(Ok(_)) = process.receive(finished, 5000)
  let assert Ok(Ok(_)) = process.receive(finished, 5000)
  assert list.count(store.entries(s, lab.key_of(key)), fn(stored) {
      stored.kind == "attempt_failed"
    })
    == 1
  // The failure kept is the models' own, not a broken barrier's.
  let assert Ok(decisions.NotBegun(pending)) =
    store.transaction(s, decisions.read_record(desk, _, key: lab.key_of(key)))
  let assert [failed] = pending.attempts
  assert failed.failure.cause == model.ProviderFailed("llm", "timed out")
}

/// One job delivered again after its first delivery's failure committed:
/// the second delivery takes the next try, so its failure is recorded as
/// the second attempt. Only holders of one number share a failure.
pub fn a_job_delivered_again_after_its_failure_records_the_next_attempt_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.again", None), lab.proceeding())
  let key = "m-again"
  let assert Ok(Nil) =
    store.transaction(s, lab.expect(
      desk,
      _,
      key:,
      trigger: Trigger("lab", key),
      about: lab.ana,
    ))
  let fails =
    model.new(fn(_, _) {
      Error(model.failure(model.ProviderFailed("llm", "timed out")))
    })
  let request =
    isolated.Request(
      source: "isolated_test",
      key: lab.key_of(key),
      context: context(),
      sources: model.recorded(context: [], reads: []),
    )
  let deliver = fn() {
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request:,
      model: fails,
    )
  }
  let assert Ok(isolated.Failed(attempts: [_], ..)) = deliver()
  let assert Ok(isolated.Failed(attempts: [_, _], ..)) = deliver()
  assert list.count(store.entries(s, lab.key_of(key)), fn(stored) {
      stored.kind == "attempt_failed"
    })
    == 2
}

/// The failure of the key's last try ends it given up, and `recommend`
/// answers so: `Ended(GaveUp(failure))`, not `Failed`. The record ends with
/// the failed attempt and the expiry, and one notice is written.
pub fn the_failure_of_the_last_try_ends_the_key_given_up_test() {
  let s = lab.start()
  let desk = lab.desk(lab.point("lab.last", None), lab.proceeding())
  let key = "m-last"
  let assert Ok(_) =
    store.transaction(s, decisions.expect(
      desk,
      _,
      key: lab.key_of(key),
      expectation: decisions.expectation(
        trigger: Trigger("lab", key),
        about: lab.ana,
        recommend_by: decisions.Within(duration.hours(1)),
        tries: lab.tries(1),
      ),
    ))
  let failure = model.failure(model.ProviderFailed("llm", "timed out"))
  let fails = model.new(fn(_, _) { Error(failure) })
  let request =
    isolated.Request(
      source: "isolated_test",
      key: lab.key_of(key),
      context: context(),
      sources: model.recorded(context: [], reads: []),
    )
  let assert Ok(isolated.Ended(cause: ending.GaveUp(gave_up))) =
    isolated.recommend(
      desk,
      in: store.transaction(s, _),
      request:,
      model: fails,
    )
  assert gave_up.cause == failure.cause
  assert list.map(store.entries(s, lab.key_of(key)), fn(stored) { stored.kind })
    == ["expected", "attempt_failed", "expired"]
  assert list.count(store.notices(s), fn(notice) { notice.occurrence == key })
    == 1
}
