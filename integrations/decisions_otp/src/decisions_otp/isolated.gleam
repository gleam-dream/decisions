//// Model calls that cannot hurt their caller. `model` runs a model in a
//// process of its own, held to a deadline and a heap limit it cannot
//// ignore: a model that raises, or that outgrows its heap and is killed,
//// becomes `model.Raised`, and one that has not answered in time is killed
//// and becomes `model.Deadline`. The caller is never taken down and never
//// waits longer than the deadline and the time to kill.
////
//// `try` is the try of an expected key that `decisions.work` runs outside
//// any transaction: the model, isolated, and its answer as an outcome.
//// `work` takes the key's try before and settles it after, so however
//// many workers hold one try of a job, the record keeps at most one failed
//// attempt for it, and one recommendation, the first whatever its try.
////
//// ```gleam
//// import decisions_otp/isolated
////
//// let assert Ok(heap) = isolated.heap_limit(megabytes: 256)
//// let guarded = isolated.model(classifier, within: duration.seconds(5), heap:)
//// let assert Ok(decisions.Recommended(occurrence)) =
////   decisions.work(desk, in: store.transaction(s, _), key:, try: isolated.try(
////     desk,
////     source: "inbox",
////     key:,
////     context:,
////     sources:,
////     model: guarded,
////   ))
//// ```

import decisions.{type Desk}
import decisions/internal/carried
import decisions/model.{type Failure, type Model, type Sources}
import decisions/vocabulary.{type Manifest, type Recommendation}
import decisions_otp/telemetry
import gleam/erlang/process
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import sinal

/// The most heap a model's process may use, in whole megabytes, at least
/// one. It counts the process's own heap, not binaries larger than 64
/// bytes, which live outside it. Build it with `heap_limit`.
pub opaque type HeapLimit {
  HeapLimit(megabytes: Int)
}

/// A heap limit of `megabytes`; `Error(Nil)` when it is below one, so no
/// limit can mean "none" or stop a model before it starts.
pub fn heap_limit(megabytes megabytes: Int) -> Result(HeapLimit, Nil) {
  case megabytes < 1 {
    True -> Error(Nil)
    False -> Ok(HeapLimit(megabytes:))
  }
}

/// The heap limit in megabytes.
pub fn heap_limit_megabytes(limit: HeapLimit) -> Int {
  limit.megabytes
}

type Answer(output) {
  Ready(go: process.Subject(Bool))
  Answered(Result(Recommendation(output), Failure))
  Exited(process.ExitReason)
  TimedOut
}

/// The same model, run in a process of its own for each call, with
/// `within` to answer. The reads it received are on its recommendation,
/// exactly as `decisions/model.run` puts them there. A model's process
/// that raises is `Raised(reason)`; one that has not answered within
/// `within` is killed and is `Deadline(within)`. A model's process whose
/// heap grows past `heap` is killed by the runtime at once and is
/// `Raised`, so a model that allocates without bound cannot exhaust the
/// node within its deadline.
///
/// The model's process counts its reads in the caller's run as they
/// arrive, so a killed model's failure has the reads an
/// observed model received before it was killed. A reporting model that
/// was killed reported nothing, so its failure has none.
///
/// The model's process dies with its caller: a watcher process kills it
/// when the caller exits, so a worker killed while its model hangs leaves
/// no model running. The model's process is not linked to the caller, so
/// its death never takes the caller down.
///
/// Each call copies `inner`, and every heap term its function captures,
/// into the new process; a copy does not keep sharing. A binary larger
/// than 64 bytes is the exception: it is reference-counted, so only a
/// reference to it is copied, and capturing it costs nothing per call.
/// Keep the model small: build heavy heap terms, such as the codec of a
/// structured answer, inside the model's function rather than capturing
/// them.
pub fn model(
  inner: Model(output),
  within within: Duration,
  heap heap: HeapLimit,
) -> Model(output) {
  // Observed in the caller: the child's run counts what `inner` received
  // in the caller's cells, as its constructor says, so whatever the child
  // received before a kill is already there.
  model.new(fn(context, sources) { call(inner, context, sources, within, heap) })
}

/// Spawn `body`, unlinked, in a process the runtime kills once its heap
/// passes `megabytes`.
@external(erlang, "decisions_otp_ffi", "spawn_bounded")
fn spawn_bounded(body: fn() -> Nil, megabytes: Int) -> process.Pid

fn call(
  inner: Model(output),
  context: Manifest,
  sources: Sources,
  within: Duration,
  heap: HeapLimit,
) -> Result(Recommendation(output), Failure) {
  let reply = process.new_subject()
  let caller = process.self()
  let run = carried.carried(fn() { model.run(inner, context, sources) })
  // The model's process waits for `go` before it runs, and gives up if its
  // caller dies first; the watcher is in place before `go`, so the model
  // can never outlive its caller.
  let pid =
    spawn_bounded(
      fn() {
        let go = process.new_subject()
        process.send(reply, Starting(go))
        let on_caller = process.monitor(caller)
        let started =
          process.new_selector()
          |> process.select(go)
          |> process.select_specific_monitor(on_caller, fn(_) { False })
          |> process.selector_receive_forever
        case started {
          True -> {
            process.demonitor_process(on_caller)
            process.send(reply, Ran(run()))
          }
          False -> Nil
        }
      },
      heap.megabytes,
    )
  let monitor = process.monitor(pid)
  let exited = fn(down) {
    case down {
      process.ProcessDown(reason:, ..) -> Exited(reason)
      process.PortDown(reason:, ..) -> Exited(reason)
    }
  }
  let selector =
    process.new_selector()
    |> process.select_map(reply, fn(message) {
      case message {
        Starting(go) -> Ready(go)
        Ran(outcome) -> Answered(outcome)
      }
    })
    |> process.select_specific_monitor(monitor, exited)
  let answer = case process.selector_receive(selector, 5000) {
    Ok(Ready(go)) -> {
      watch(caller:, model: pid)
      process.send(go, True)
      process.selector_receive(selector, duration.to_milliseconds(within))
      |> result.unwrap(TimedOut)
    }
    Ok(other) -> other
    Error(Nil) -> TimedOut
  }
  case answer {
    Answered(outcome) -> {
      process.demonitor_process(monitor)
      outcome
    }
    Ready(_) -> {
      process.demonitor_process(monitor)
      Error(model.failure(model.Raised("the model's process started twice")))
    }
    // The answer may have arrived just before the exit was seen.
    Exited(reason) ->
      case process.receive(reply, 0), reason {
        Ok(Ran(outcome)), _ -> outcome
        _, process.Killed ->
          Error(
            model.failure(model.Raised(
              "the model's process was killed: its heap passed "
              <> int.to_string(heap.megabytes)
              <> " MB, or another process killed it",
            )),
          )
        _, _ ->
          Error(
            model.failure(model.Raised(
              "the model's process exited: " <> string.inspect(reason),
            )),
          )
      }
    TimedOut -> {
      process.kill(pid)
      // Wait for it to be gone, then drop an answer that landed as the
      // deadline fired, so none stays in the caller's mailbox.
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(5000)
      let _ = process.receive(reply, 0)
      Error(model.failure(model.Deadline(within)))
    }
  }
}

/// Kill `model` when `caller` exits; end when `model` does.
fn watch(caller caller: process.Pid, model model: process.Pid) -> Nil {
  process.spawn_unlinked(fn() {
    let on_caller = process.monitor(caller)
    let on_model = process.monitor(model)
    let caller_died =
      process.new_selector()
      |> process.select_specific_monitor(on_caller, fn(_) { True })
      |> process.select_specific_monitor(on_model, fn(_) { False })
      |> process.selector_receive_forever
    case caller_died {
      True -> process.kill(model)
      False -> process.demonitor_process(on_caller)
    }
  })
  Nil
}

type Message(output) {
  Starting(go: process.Subject(Bool))
  Ran(Result(Recommendation(output), Failure))
}

/// The try of an expected key, for `decisions.work`: run `chosen` on
/// `context` and `sources`, and answer `Recommend` with the proposal built
/// from the context and the model's recommendation, or `Failed` with its
/// failure. A `Deadline` or a `Raised` failure is reported as
/// `[decisions, model, failed]`, with `source` (such as the runtime's
/// `Config.name`), the desk's point and `key`. The caller isolates the
/// model with `model` first; the try runs whatever it is given.
///
/// ```gleam
/// decisions.work(desk, in: store.transaction(s, _), key:, try: isolated.try(
///   desk,
///   source: "inbox",
///   key:,
///   context:,
///   sources:,
///   model: guarded,
/// ))
/// ```
pub fn try(
  desk: Desk(o, k, tx),
  source source: String,
  key key: decisions.Key,
  context context: Manifest,
  sources sources: Sources,
  model chosen: Model(o),
) -> fn(decisions.Attempt) -> decisions.Outcome(o) {
  fn(_attempt) {
    let started = monotonic_us()
    case model.run(chosen, context, sources) {
      Ok(recommendation) ->
        decisions.Recommend(decisions.proposal(
          context:,
          recommending: recommendation,
        ))
      Error(failure) -> {
        report(desk, source, key, failure, started)
        decisions.Failed(failure)
      }
    }
  }
}

fn report(
  desk: Desk(o, k, tx),
  source: String,
  key: decisions.Key,
  failure: Failure,
  started: Int,
) -> Nil {
  let key = decisions.key_to_string(key)
  let kind: Option(telemetry.ModelFailure) = case failure.cause {
    model.Deadline(_) -> Some(telemetry.ModelDeadline)
    model.Raised(_) -> Some(telemetry.ModelRaised)
    _ -> None
  }
  case kind {
    None -> Nil
    Some(kind) -> {
      let point = decisions.name(decisions.point_of(desk))
      let about = telemetry.about(source, point, key)
      sinal.emit(
        telemetry.model_failed(),
        telemetry.Took(monotonic_us() - started),
        telemetry.ModelMetadata(
          source:,
          point:,
          occurrence: key,
          correlation: about.correlation,
          failure: kind,
          reason: model.describe(failure.cause),
        ),
      )
    }
  }
}

@external(erlang, "decisions_otp_ffi", "monotonic_us")
fn monotonic_us() -> Int
