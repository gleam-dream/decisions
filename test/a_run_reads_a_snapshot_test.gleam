//// A run reads a snapshot (ADR 0082): within one `model.run`, a read of a
//// name and argument that already answered answers again with the content
//// it gave first, wherever it is made, and a read that failed is not
//// remembered. The source here gives new content on every call, so a read
//// that reached it twice would show it.

import decisions/internal/carried
import decisions/model.{type Sources, Sources}
import decisions/vocabulary.{
  type Recommendation, type Ref, Abstention, Cascaded, Manifest, Recommendation,
  RuleFired, Rules,
}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

type Counter

@external(erlang, "decisions_test_ffi", "new_counter")
fn new_counter() -> Counter

@external(erlang, "decisions_test_ffi", "next")
fn next(counter: Counter) -> Int

@external(erlang, "decisions_test_ffi", "in_another_process")
fn in_another_process(body: fn() -> a) -> a

/// `body` run in `count` processes released together, their answers in
/// the order they arrived.
@external(erlang, "decisions_test_ffi", "all_at_once")
fn all_at_once(count: Int, body: fn() -> a) -> List(a)

@external(erlang, "decisions_test_ffi", "stash")
fn stash(value: a) -> Nil

@external(erlang, "decisions_test_ffi", "unstash")
fn unstash() -> a

/// A source whose content changes every time it is asked: the n-th call
/// answers `v<n>`.
fn moving(counter: Counter) -> Sources {
  Sources(resolve: fn(_) { Ok("") }, read: fn(_, _) {
    Ok("v" <> int.to_string(next(counter)))
  })
}

/// The read of the rate that answered `v<n>`.
fn rate(n: String) -> Ref {
  model.reference(name: "rate", argument: "brl", content: "v" <> n)
}

fn context() -> vocabulary.Manifest {
  Manifest(refs: [], renderer: "probe-1")
}

fn answer(output: String) -> Recommendation(String) {
  Recommendation(
    output,
    Rules("probe", "1"),
    RuleFired("probe"),
    [],
    vocabulary.reads([]),
  )
}

fn body(read: Result(String, model.Failure)) -> String {
  case read {
    Ok(content) -> content
    Error(failure) -> model.describe(failure.cause)
  }
}

/// A stage that reads the rate and declines, giving what it read as its
/// reason.
fn abstaining() -> model.Model(String) {
  model.new(fn(_, sources: Sources) {
    Error(model.failure(model.Declined(body(sources.read("rate", "brl")))))
  })
}

/// A stage that reads the rate and answers with it.
fn answering() -> model.Model(String) {
  model.new(fn(_, sources: Sources) {
    Ok(answer(body(sources.read("rate", "brl"))))
  })
}

pub fn two_cascade_stages_reading_one_read_receive_the_first_content_test() {
  let assert Ok(recommendation) =
    model.run(
      model.cascade([abstaining(), answering()]),
      context(),
      moving(new_counter()),
    )
  assert recommendation.output == "v1"
  assert recommendation.reads == vocabulary.reads([rate("1")])
  assert recommendation.explanation
    == Cascaded(
      first: Abstention(reads: vocabulary.reads([rate("1")]), reason: "v1"),
      rest: [],
      answer: RuleFired("probe"),
    )
}

pub fn a_cascade_stage_receives_what_the_model_around_it_read_first_test() {
  // The model reads the rate itself, then runs a cascade whose stages read
  // it too: every reader receives the model's content.
  let outer =
    model.new(fn(context, sources: Sources) {
      let own = body(sources.read("rate", "brl"))
      use inner <- result.map(model.run(
        model.cascade([abstaining(), answering()]),
        context,
        sources,
      ))
      Recommendation(..inner, output: own <> " " <> inner.output)
    })
  let assert Ok(recommendation) =
    model.run(outer, context(), moving(new_counter()))
  assert recommendation.output == "v1 v1"
  let assert Cascaded(first: Abstention(reason: "v1", ..), ..) =
    recommendation.explanation
}

pub fn a_tool_reading_from_another_process_receives_the_runs_content_test() {
  // An agent's tool runs in a process of its own and reads through the
  // sources the model was handed, before and after the model read.
  let agent =
    model.reporting(fn(_, sources: Sources) {
      let tool = fn() { sources.read("rate", "brl") }
      let assert Ok(first) = in_another_process(tool)
      let assert Ok(own) = sources.read("rate", "brl")
      let assert Ok(again) = in_another_process(tool)
      Ok(
        Recommendation(
          ..answer(first <> " " <> own <> " " <> again),
          reads: vocabulary.reads([
            model.reference(name: "rate", argument: "brl", content: first),
          ]),
        ),
      )
    })
  let assert Ok(recommendation) =
    model.run(agent, context(), moving(new_counter()))
  assert recommendation.output == "v1 v1 v1"
  assert recommendation.reads == vocabulary.reads([rate("1")])
}

pub fn a_failed_read_is_not_remembered_and_its_retry_is_test() {
  // The first call fails, the second answers, and the third would answer
  // differently: the retry receives the second, and so does every read
  // after it.
  let counter = new_counter()
  let flaky =
    Sources(resolve: fn(_) { Ok("") }, read: fn(name, argument) {
      case next(counter) {
        1 -> Error(model.failure(model.ReadFailed(name, argument, "timeout")))
        n -> Ok("v" <> int.to_string(n))
      }
    })
  let retrying =
    model.new(fn(_, sources: Sources) {
      let failed = sources.read("rate", "brl")
      let retried = sources.read("rate", "brl")
      let later = sources.read("rate", "brl")
      Ok(answer(body(failed) <> " | " <> body(retried) <> " | " <> body(later)))
    })
  let assert Ok(recommendation) = model.run(retrying, context(), flaky)
  assert recommendation.output == "read rate(brl) failed: timeout | v2 | v2"
  // The failed read was never received, so only the retry is recorded.
  assert recommendation.reads == vocabulary.reads([rate("2")])
}

pub fn a_model_that_polls_varies_the_argument_test() {
  // The same name under another argument is another read, so a model that
  // waits for a value to change asks for each poll by its own argument.
  let polling =
    model.new(fn(_, sources: Sources) {
      let first = body(sources.read("job", "7#1"))
      let second = body(sources.read("job", "7#2"))
      let first_again = body(sources.read("job", "7#1"))
      Ok(answer(first <> " " <> second <> " " <> first_again))
    })
  let assert Ok(recommendation) =
    model.run(polling, context(), moving(new_counter()))
  assert recommendation.output == "v1 v2 v1"
}

pub fn each_run_takes_its_own_snapshot_test() {
  // Two runs one after the other each receive what the source says then.
  let counter = new_counter()
  let reader = answering()
  let assert Ok(first) = model.run(reader, context(), moving(counter))
  let assert Ok(second) = model.run(reader, context(), moving(counter))
  assert #(first.output, second.output) == #("v1", "v2")
}

pub fn a_run_carried_to_another_process_counts_as_if_it_ran_here_test() {
  // An observed model runs an agent in a process of its own. The agent
  // reports no reads, so the ledger read its tool made is on no record,
  // and the rate it reads is the run's snapshot.
  let agent =
    model.reporting(fn(_, sources: Sources) {
      let _ = sources.read("ledger", "ana")
      Ok(answer(body(sources.read("rate", "brl"))))
    })
  let outer =
    model.new(fn(context, sources: Sources) {
      let own = body(sources.read("rate", "brl"))
      let elsewhere =
        carried.carried(fn() { model.run(agent, context, sources) })
      use inner <- result.map(in_another_process(elsewhere))
      Recommendation(..inner, output: own <> " " <> inner.output)
    })
  let assert Ok(recommendation) =
    model.run(outer, context(), moving(new_counter()))
  assert recommendation.output == "v1 v1"
  assert recommendation.reads == vocabulary.reads([rate("1")])
}

/// A model that reads the rate twice and answers with both.
fn reading_twice() -> model.Model(String) {
  model.new(fn(_, sources: Sources) {
    let first = body(sources.read("rate", "brl"))
    let second = body(sources.read("rate", "brl"))
    Ok(answer(first <> " " <> second))
  })
}

pub fn a_run_inside_a_run_over_other_sources_reads_its_own_snapshot_test() {
  // Every run takes a snapshot of the sources it is handed. A model that
  // runs another model over sources of its own gives that run a snapshot
  // of them, in its own process as in another: the inner run receives one
  // content for its read both times.
  let here =
    model.new(fn(context, _) {
      model.run(reading_twice(), context, moving(new_counter()))
    })
  let elsewhere =
    model.new(fn(context, _) {
      in_another_process(fn() {
        model.run(reading_twice(), context, moving(new_counter()))
      })
    })
  let assert Ok(in_this_process) =
    model.run(here, context(), moving(new_counter()))
  let assert Ok(in_another) =
    model.run(elsewhere, context(), moving(new_counter()))
  assert in_this_process.output == "v1 v1"
  assert in_another.output == "v1 v1"
}

pub fn a_run_inside_a_run_over_its_sources_answers_as_the_outer_one_test() {
  // The outer model reads the rate, then runs a model over the sources it
  // was handed: the inner run's snapshot reads through the outer one, so
  // it answers with what the outer run received.
  let outer =
    model.new(fn(context, sources: Sources) {
      let own = body(sources.read("rate", "brl"))
      use inner <- result.map(model.run(reading_twice(), context, sources))
      Recommendation(..inner, output: own <> " " <> inner.output)
    })
  let assert Ok(recommendation) =
    model.run(outer, context(), moving(new_counter()))
  assert recommendation.output == "v1 v1 v1"
  assert recommendation.reads == vocabulary.reads([rate("1")])
}

pub fn processes_racing_on_a_first_read_all_receive_one_content_test() {
  // Many tools read the rate at once, before anything answered it: each
  // call can reach the source and get its own content, the first
  // remembered answers all of them, and the record holds that one.
  let racing =
    model.new(fn(_, sources: Sources) {
      let bodies =
        all_at_once(32, fn() { body(sources.read("rate", "brl")) })
        |> list.unique
      Ok(answer(string.join(bodies, " ")))
    })
  let assert Ok(recommendation) =
    model.run(racing, context(), moving(new_counter()))
  // One content, and the record names the read that gave it.
  assert recommendation.reads
    == vocabulary.reads([
      model.reference(
        name: "rate",
        argument: "brl",
        content: recommendation.output,
      ),
    ])
}

pub fn a_tool_reading_after_the_run_ended_falls_through_unrecorded_test() {
  // A tool keeps the sources past the end of the run: its read is answered
  // by the source as it is now, and the run's record does not change.
  let counter = new_counter()
  let leaking =
    model.new(fn(_, sources: Sources) {
      stash(sources)
      Ok(answer(body(sources.read("rate", "brl"))))
    })
  let assert Ok(recommendation) = model.run(leaking, context(), moving(counter))
  let kept: Sources = unstash()
  let later = in_another_process(fn() { body(kept.read("rate", "brl")) })
  assert recommendation.output == "v1"
  assert later == "v2"
  assert recommendation.reads == vocabulary.reads([rate("1")])
}

pub fn a_read_is_named_by_the_call_that_made_it_test() {
  // A source answers today's rate and the rate of a date, which are one
  // value today. It returns content only: the library names each read by
  // the call that made it, so a source cannot put a read under another
  // read's name, and a replay that answers a read by its name and argument
  // finds one content each.
  let dated = moving(new_counter())
  let both =
    model.new(fn(_, sources: Sources) {
      let today = body(sources.read("rate", "today"))
      let dated = body(sources.read("rate", "2026-12-03"))
      Ok(answer(today <> " " <> dated))
    })
  let assert Ok(recommendation) = model.run(both, context(), dated)
  assert list.map(vocabulary.received(recommendation.reads), fn(read) {
      #(read.kind, read.id)
    })
    == [#("rate", "today"), #("rate", "2026-12-03")]
}

pub fn a_read_named_at_another_revision_keeps_its_observed_place_test() {
  // An observed model reads the rate, and names the same read at a
  // revision of its own. The library names a read the run answered, so the
  // record keeps the observed read, whose evidence holds the content.
  let named =
    model.new(fn(_, sources: Sources) {
      let content = body(sources.read("rate", "brl"))
      Ok(
        Recommendation(
          ..answer(content),
          reads: vocabulary.reads([vocabulary.Ref("rate", "brl", "v7")]),
        ),
      )
    })
  let assert Ok(recommendation) =
    model.run(named, context(), moving(new_counter()))
  assert vocabulary.received(recommendation.reads) == [rate("1")]
}
