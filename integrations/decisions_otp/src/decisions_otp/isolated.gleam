//// Model calls that cannot hurt their caller. `model` runs a model in a
//// process of its own, held to a deadline and a heap limit it cannot
//// ignore: a model that raises, or that outgrows its heap and is killed,
//// becomes `model.Raised`, and one that has not answered in time is killed
//// and becomes `model.Deadline`. The caller is never taken down and never
//// waits longer than the deadline and the time to kill.
////
//// `recommend` is the whole step a worker takes for a trigger: run the
//// model isolated, outside any transaction, then either recommend under
//// the trigger's key, or settle the key's next try as failed
//// (`decisions.attempt` and `decisions.settle`) in a transaction of its
//// own, so the record shows that the trigger was tried and why it failed.
////
//// ```gleam
//// import decisions_otp/isolated
////
//// let assert Ok(heap) = isolated.heap_limit(megabytes: 256)
//// let guarded = isolated.model(classifier, within: duration.seconds(5), heap:)
//// let assert Ok(isolated.Recommended(occurrence)) =
////   isolated.recommend(desk, in: store.transaction(s, _), request:, model: guarded)
//// ```

import decisions.{type Desk, type Refusal}
import decisions/ending.{type ExpiryCause}
import decisions/internal/carried
import decisions/model.{type Failure, type Model, type Sources}
import decisions/occurrence.{type Attempt, type Occurrence}
import decisions/store.{type StoreError}
import decisions/vocabulary.{
  type Manifest, type Recommendation, type Subject, type Trigger,
}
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

/// Everything `recommend` needs to know about one trigger.
pub type Request {
  Request(
    /// Who sends the request, as the `[decisions, model, failed]` event
    /// says (`source`), such as the runtime's `Config.name`.
    source: String,
    /// The occurrence's id, at most one per key.
    key: String,
    trigger: Trigger,
    about: Subject,
    context: Manifest,
    sources: Sources,
  )
}

/// What `recommend` did. It may gain variants in a minor release; keep a
/// `_` branch where a new one needs no decision of yours.
pub type Attempted(output) {
  /// The model answered and the occurrence is on the record, now or from
  /// an earlier delivery of the same key.
  Recommended(occurrence: Occurrence(output))
  /// The model failed; the attempt is on the record with every earlier
  /// one. Decide on another try with `decisions/model.repeat_may_differ` of its
  /// cause.
  Failed(failure: Failure, attempts: List(Attempt))
  /// `recommend_when`'s precondition said to skip, inside the
  /// recommending transaction: nothing was recommended or recorded. Skip
  /// it for good.
  Skipped(reason: String)
  /// The key's expectation ended before anything was recommended, with
  /// this cause: a newer event superseded it, and the recommendation or
  /// the failed attempt was refused; or its own deadline passed, or it
  /// was withdrawn or given up, and the model failed, so the failed
  /// attempt was refused (`decisions.EndedBefore`). Nothing was written.
  /// The trigger is done. A model that answers after the deadline is not
  /// this: its recommendation is recorded and returned as `Recommended`,
  /// with the occurrence already expired.
  Ended(cause: ExpiryCause)
}

/// Why `recommend_when`'s precondition does not let the recommendation
/// go ahead.
pub type Unmet {
  /// The precondition was checked and says to skip this trigger for good,
  /// such as "a later trigger arrived". `recommend_when` returns
  /// `Ok(Skipped(reason))`.
  Skip(reason: String)
  /// The precondition could not be checked, because the store failed.
  /// `recommend_when` returns `Error(StoreFailed(error))`, so the attempt
  /// is retried as the error's disposition says (a contended store is
  /// delivered again soon, without counting), and never taken for a skip.
  CouldNotCheck(error: StoreError)
}

/// Run `model` outside any transaction, then in a transaction of
/// `transaction`: recommend under `request.key` with
/// `decisions.recommend_once`, or settle the key's next try as failed
/// (`decisions.attempt`, then `decisions.settle` with `Failed`). A failure
/// needs an expectation: on a key nothing expects it is refused
/// `NotExpected`. A `Deadline` or a `Raised` failure is reported as
/// `[decisions, model, failed]`. The caller isolates the model with
/// `model` first; `recommend` runs whatever it is given.
///
/// After the key's expectation ended (its `recommend_by` passed, it was
/// withdrawn or given up), a failed model is `Ended(cause)` and nothing is
/// written, and a model that answered is `Recommended` with an occurrence
/// that is already expired.
///
/// `transaction` runs its body in one transaction and commits on `Ok`,
/// such as `store.transaction(s, _)`. Safe to repeat: a key already
/// recommended is found, not recommended again.
pub fn recommend(
  desk: Desk(o, k, tx),
  in transaction: fn(fn(tx) -> Result(Attempted(o), Refusal)) ->
    Result(Attempted(o), Refusal),
  request request: Request,
  model chosen: Model(o),
) -> Result(Attempted(o), Refusal) {
  recommend_when(desk, in: transaction, request:, model: chosen, holds: fn(_) {
    Ok(Nil)
  })
}

/// `recommend`, with a precondition checked **inside the recommending
/// transaction**, after the model answered and before anything is
/// written. `holds` returns `Ok(Nil)` to go ahead, `Error(Skip(reason))`
/// to skip the trigger for good (the result is `Ok(Skipped(reason))`), or
/// `Error(CouldNotCheck(error))` when the store failed while it checked
/// (the result is `Error(StoreFailed(error))`, retried as that error's
/// disposition says). A failed model is recorded as by `recommend`,
/// without the check.
///
/// **To close the superseding window, use `decisions.expect`, not this.**
/// Call `happened` and then `expect` for the key in the transaction that
/// receives the trigger: a newer event then supersedes the key before it is
/// recommended, and the late recommendation comes back as
/// `Ok(Ended(Superseded(event)))`. `recommend_when` remains the right tool for a
/// precondition that is not "a newer trigger arrived", such as "the
/// customer still has an open account" or "the feature is still switched
/// on". Such a check closes a race only when it **locks what it reads**
/// and whoever changes it takes the same lock, for example with
/// `decisions_otp/store.lock`:
///
/// ```gleam
/// holds: fn(tx) {
///   use Nil <- result.try(
///     store.lock(tx, "account:" <> id) |> result.map_error(isolated.CouldNotCheck),
///   )
///   case store.get(tx, "accounts", id) {
///     Ok("open") -> Ok(Nil)
///     _ -> Error(isolated.Skip("the account is closed"))
///   }
/// }
/// ```
pub fn recommend_when(
  desk: Desk(o, k, tx),
  in transaction: fn(fn(tx) -> Result(Attempted(o), Refusal)) ->
    Result(Attempted(o), Refusal),
  request request: Request,
  model chosen: Model(o),
  holds holds: fn(tx) -> Result(Nil, Unmet),
) -> Result(Attempted(o), Refusal) {
  let started = monotonic_us()
  case model.run(chosen, request.context, request.sources) {
    Ok(recommendation) ->
      transaction(fn(tx) {
        use <- check(holds(tx))
        decisions.recommend_once(
          desk,
          tx,
          key: request.key,
          proposal: decisions.proposal(
            trigger: request.trigger,
            about: request.about,
            context: request.context,
            recommending: recommendation,
          ),
        )
        |> result.map(Recommended)
        |> superseded
      })
    Error(failure) -> {
      report(desk, request, failure, started)
      transaction(fn(tx) {
        use standing <- result.try(decisions.attempt(desk, tx, key: request.key))
        use standing <- result.try(case standing {
          decisions.Open(try) ->
            decisions.settle(
              desk,
              tx,
              attempt: try,
              with: decisions.Failed(failure),
            )
          other -> Ok(other)
        })
        case standing {
          decisions.Open(_) ->
            case decisions.read_record(desk, tx, key: request.key) {
              Ok(decisions.NotBegun(pending)) ->
                Ok(Failed(failure, pending.attempts))
              Ok(decisions.Begun(occurrence)) -> Ok(Recommended(occurrence))
              Error(refusal) -> Error(refusal)
            }
          decisions.Recommended(occurrence) -> Ok(Recommended(occurrence))
          decisions.Ended(cause) -> Ok(Ended(cause))
        }
      })
    }
  }
}

fn check(
  held: Result(Nil, Unmet),
  then: fn() -> Result(Attempted(o), Refusal),
) -> Result(Attempted(o), Refusal) {
  case held {
    Ok(Nil) -> then()
    Error(Skip(reason:)) -> Ok(Skipped(reason))
    Error(CouldNotCheck(error:)) -> Error(decisions.StoreFailed(error))
  }
}

/// A key superseded, or lapsed by its own deadline, before it was
/// recommended wrote nothing and is done:
/// say so in the result rather than as a refusal.
fn superseded(
  attempted: Result(Attempted(o), Refusal),
) -> Result(Attempted(o), Refusal) {
  case attempted {
    Error(decisions.EndedBefore(cause:)) -> Ok(Ended(cause))
    other -> other
  }
}

fn report(
  desk: Desk(o, k, tx),
  request: Request,
  failure: Failure,
  started: Int,
) -> Nil {
  let key = request.key
  let kind: Option(telemetry.ModelFailure) = case failure.cause {
    model.Deadline(_) -> Some(telemetry.ModelDeadline)
    model.Raised(_) -> Some(telemetry.ModelRaised)
    _ -> None
  }
  case kind {
    None -> Nil
    Some(kind) -> {
      let point = decisions.name(decisions.point_of(desk))
      let about = telemetry.about(request.source, point, key)
      sinal.emit(
        telemetry.model_failed(),
        telemetry.Took(monotonic_us() - started),
        telemetry.ModelMetadata(
          source: request.source,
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
