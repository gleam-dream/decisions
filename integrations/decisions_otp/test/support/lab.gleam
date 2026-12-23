//// Test support: points and desks over the process-safe store.

import decisions.{type Desk, type Ordinary, type Point, Gated}
import decisions/fact.{type Key}
import decisions/model
import decisions/occurrence.{type Occurrence}
import decisions/policy.{
  type Policy, AnyoneHolding, Never, PerCent, Proceed, When,
}
import decisions/store as port_types
import decisions/vocabulary.{
  type Recommender, type Subject, ApproveRejectOrCorrect, Manifest,
  Recommendation, Ref, RuleFired, Subject, Trigger, Validator,
}
import decisions/wire
import decisions_otp/isolated
import decisions_otp/runtime as decisions_otp_runtime
import decisions_otp/store.{type Store, type Tx}
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import support/policies

pub const ana = Subject(kind: "person", id: "ana")

pub const clinica = Subject(kind: "company", id: "clinica-x")

pub const bia = Validator(subject: "bia", holds: ["finance", "support"])

pub const felipe = Validator(subject: "felipe", holds: ["finance", "support"])

@external(erlang, "decisions_otp_ffi", "quiet")
pub fn quiet() -> Nil

@external(erlang, "decisions_otp_ffi", "monotonic_us")
pub fn monotonic_us() -> Int

/// How many messages wait in the calling process's mailbox.
@external(erlang, "probe_ffi", "mailbox")
pub fn mailbox() -> Int

/// Hold a process still.
@external(erlang, "probe_ffi", "suspend")
pub fn suspend(pid: Pid) -> Nil

/// Let a suspended process go again.
@external(erlang, "probe_ffi", "resume")
pub fn resume(pid: Pid) -> Nil

pub fn start() -> Store {
  quiet()
  let assert Ok(s) = store.start(config())
  s
}

/// A heap limit far above what the tests' models use.
pub fn heap() -> isolated.HeapLimit {
  let assert Ok(heap) = isolated.heap_limit(megabytes: 256)
  heap
}

/// The defaults, with a retry backoff short enough for tests.
pub fn config() -> store.Config {
  store.Config(..store.defaults(), retry_backoff: duration.milliseconds(10))
}

pub fn score() -> Key(Float) {
  fact.number("score")
}

pub fn point(name: String, hold: Option(Duration)) -> Point(String, Ordinary) {
  let point =
    decisions.point(name, wire.text())
    |> decisions.allowing(ApproveRejectOrCorrect)
    |> decisions.superseded_by("superseded")
    |> decisions.signal(score())
  case hold {
    Some(hold) -> decisions.with_hold(point, hold)
    None -> point
  }
}

pub fn asking(set: String) -> Policy {
  policies.checked(version: 1, rules: [], otherwise: AnyoneHolding(set))
}

pub fn proceeding() -> Policy {
  policies.checked(
    version: 1,
    rules: [policy.When(policy.Always, Proceed(Never, hold: None))],
    otherwise: policy.AnyoneHolding("nobody"),
  )
}

/// Proceed at a score of 0.9 or above and sample `share` per cent; ask
/// `support` otherwise.
pub fn scoring(share: Int) -> Policy {
  policies.checked(
    version: 2,
    rules: [
      When(policy.at_least(score(), 0.9), Proceed(PerCent(share), hold: None)),
    ],
    otherwise: AnyoneHolding("support"),
  )
}

/// A desk whose gated tool adds `key=output` to the table named after the
/// point, and calls `also` first.
pub fn desk_with(
  point: Point(String, Ordinary),
  policy: Policy,
  also: fn(Tx) -> Nil,
) -> Desk(String, Ordinary, Tx) {
  let table = decisions.name(point)
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: table, guard: fn(_, _) { Ok([]) }, execute: fn(tx, released) {
        also(tx)
        store.add(
          tx,
          table,
          decisions.release_key(released) <> "=" <> decisions.output(released),
        )
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policy) },
    over: store.port(),
  )
}

pub fn desk(
  point: Point(String, Ordinary),
  policy: Policy,
) -> Desk(String, Ordinary, Tx) {
  desk_with(point, policy, fn(_) { Nil })
}

/// `point` over a port of the test's own, with a gated tool that does
/// nothing.
pub fn desk_over(
  point: Point(String, Ordinary),
  policy: Policy,
  port: port_types.Port(Tx),
) -> Desk(String, Ordinary, Tx) {
  decisions.desk(
    point,
    drives: fn(_) {
      Gated(name: "none", guard: fn(_, _) { Ok([]) }, execute: fn(_, _) {
        Ok(Nil)
      })
    },
    under: fn(_) { Ok(policy) },
    over: port,
  )
}

pub fn effects(s: Store, desk: Desk(String, Ordinary, Tx)) -> Int {
  within(s, store.count(_, decisions.name(decisions.point_of(desk))))
}

/// Run `body` in a transaction of its own and return what it returned:
/// an application row read or written outside a verb.
pub fn within(s: Store, body: fn(Tx) -> a) -> a {
  let assert Ok(value) = store.transaction(s, fn(tx) { Ok(body(tx)) })
  value
}

/// Count one more call of a step and return how many there have been. The
/// counter is a store of its own, so that a rolled-back transaction does
/// not undo the count.
pub fn calls(counter: Store, name: String) -> Int {
  within(counter, store.add(_, "calls", name))
  within(counter, store.rows(_, "calls"))
  |> list.count(fn(pair) { pair.1 == name })
}

/// One delivery of `key`: `decisions.work` with the isolated try of
/// `chosen`, which has no sources.
pub fn work(
  s: Store,
  desk: Desk(String, Ordinary, Tx),
  key: String,
  chosen: model.Model(String),
) -> Result(decisions.Worked(String), decisions.Refusal) {
  work_reading(s, desk, key, model.recorded(context: [], reads: []), chosen)
}

/// `work` with `sources`.
pub fn work_reading(
  s: Store,
  desk: Desk(String, Ordinary, Tx),
  key: String,
  sources: model.Sources,
  chosen: model.Model(String),
) -> Result(decisions.Worked(String), decisions.Refusal) {
  decisions.work(
    desk,
    in: store.transaction(s, _),
    key: key_of(key),
    try: isolated.try(
      source: "lab",
      context: Manifest(refs: [], renderer: "lab-1"),
      sources:,
      model: chosen,
    ),
  )
}

pub fn recommend(
  desk: Desk(String, Ordinary, Tx),
  tx: Tx,
  key: String,
  about about: Subject,
  output output: String,
  by by: Recommender,
  score value: Float,
) -> Result(Occurrence(String), decisions.Refusal) {
  let proposal =
    decisions.proposal(
      context: Manifest(refs: [Ref("input", key, "1")], renderer: "lab-1"),
      recommending: Recommendation(
        output:,
        by:,
        explanation: RuleFired("lab"),
        signals: [fact.set(score(), value)],
        reads: vocabulary.no_reads,
      ),
    )
  // An expected key is recommended by settling its try; any other key
  // with `recommend_once`, which expects it too.
  let standing = case decisions.attempt(desk, tx, key: key_of(key)) {
    Ok(decisions.Open(try)) ->
      decisions.settle(
        desk,
        tx,
        attempt: try,
        with: decisions.Recommend(proposal),
      )
    other -> other
  }
  let standing = case standing {
    Error(decisions.NotExpected) ->
      decisions.recommend_once(
        desk,
        tx,
        key: key_of(key),
        expectation: decisions.expectation(
          trigger: Trigger(kind: "lab", id: key),
          about:,
          recommend_by: decisions.Within(duration.hours(24)),
          tries: tries(20),
        ),
        proposal:,
      )
      |> result.map(fn(once) {
        case once {
          decisions.OnceRecommended(known) -> decisions.Recommended(known)
          decisions.OnceEnded(cause) -> decisions.Ended(cause)
        }
      })
    other -> other
  }
  case standing {
    Ok(decisions.Recommended(known)) -> Ok(known)
    Ok(other) ->
      panic as { "lab.recommend left no occurrence: " <> string.inspect(other) }
    Error(refusal) -> Error(refusal)
  }
}

pub fn open_and_decide(
  desk: Desk(String, Ordinary, Tx),
  tx: Tx,
  id: decisions.Key,
  validator: vocabulary.Validator,
  verdict: vocabulary.Verdict(String),
) -> Result(Occurrence(String), decisions.Refusal) {
  use card <- result.try(
    decisions.open(desk, tx, occurrence: id, by: validator, latest: fn(ref) {
      ref.revision
    }),
  )
  answer(desk, tx, decisions.with_verdict(card, verdict))
}

/// Give `answer` in `tx`. A caller that ends the transaction in the error
/// keeps nothing, the refusal included.
pub fn answer(
  desk: Desk(o, k, tx),
  tx: tx,
  answer: decisions.Answer(o, k),
) -> Result(Occurrence(o), decisions.Refusal) {
  decisions.give(
    desk,
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(answer) },
  )
}

pub fn wait_until(condition: fn() -> Bool, within ms: Int) -> Bool {
  case condition(), ms <= 0 {
    True, _ -> True
    False, True -> False
    False, False -> {
      process.sleep(5)
      wait_until(condition, ms - 5)
    }
  }
}

/// Up to `count` messages, in the order they came, stopping at the first
/// wait of five seconds that brings none.
pub fn collect(subject: process.Subject(a), count: Int) -> List(a) {
  case count {
    0 -> []
    _ ->
      case process.receive(subject, 5000) {
        Ok(value) -> [value, ..collect(subject, count - 1)]
        Error(Nil) -> []
      }
  }
}

/// Every message already waiting, in the order they came.
pub fn drain(subject: process.Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> [value, ..drain(subject)]
    Error(Nil) -> []
  }
}

/// Kill `pid` and wait until it is gone.
pub fn kill(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  Nil
}

pub fn numbers(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..numbers(from + 1, to)]
  }
}

/// `config` polling every 5 ms.
pub fn quick(
  config: decisions_otp_runtime.Config(tx),
) -> decisions_otp_runtime.Config(tx) {
  decisions_otp_runtime.Config(..config, poll: duration.milliseconds(5))
}

/// Start a runtime from a process of its own, so that killing it does not
/// take the test with it. Returns the supervisor.
pub fn start_runtime(config: decisions_otp_runtime.Config(tx)) -> Pid {
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(started) = decisions_otp_runtime.start(config)
    process.send(reply, started.pid)
    process.sleep_forever()
  })
  let assert Ok(pid) = process.receive(reply, 5000)
  pid
}

/// The pid of the runtime's child in `role`.
pub fn child(supervisor: Pid, role: decisions_otp_runtime.Role) -> Pid {
  let assert Ok(pid) =
    decisions_otp_runtime.children(supervisor)
    |> list.key_find(role)
  pid
}

/// Kill a runtime and wait until its supervisor and every child are gone,
/// so that nothing of it acts after this returns.
pub fn stop_runtime(supervisor: Pid) -> Nil {
  let children =
    decisions_otp_runtime.children(supervisor) |> list.map(fn(pair) { pair.1 })
  list.each([supervisor, ..children], kill)
}

/// `refs` as reads; the test stops when they give one read two contents.
pub fn reads(refs: List(vocabulary.Ref)) -> vocabulary.Reads {
  let assert Ok(reads) = vocabulary.reads(refs)
  reads
}

/// `decisions.expect`, due within a day; nothing is decided by it.
pub fn expect(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  trigger trigger: vocabulary.Trigger,
  about subject: vocabulary.Subject,
) -> Result(Nil, decisions.Refusal) {
  decisions.expect(
    desk,
    tx,
    key: key_of(key),
    expectation: decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.Within(duration.hours(24)),
      tries: tries(20),
    ),
  )
  |> result.replace(Nil)
}

/// `decisions.expect` with one deadline that ends the expectation and
/// bounds the decision.
pub fn expect_by(
  desk: Desk(o, k, tx),
  tx: tx,
  key key: String,
  trigger trigger: vocabulary.Trigger,
  about subject: vocabulary.Subject,
  by deadline: Timestamp,
) -> Result(Nil, decisions.Refusal) {
  decisions.expect(
    desk,
    tx,
    key: key_of(key),
    expectation: decisions.expectation(
      trigger:,
      about: subject,
      recommend_by: decisions.At(deadline),
      tries: tries(20),
    )
      |> decisions.decided_by(at: deadline),
  )
  |> result.replace(Nil)
}

/// A key the lab made: never empty, short and without U+0000.
pub fn key_of(text: String) -> decisions.Key {
  let assert Ok(key) = decisions.key(text) as "a lab key is a key"
  key
}

/// `n` tries, which must be at least one.
pub fn tries(n: Int) -> decisions.Tries {
  let assert Ok(tries) = decisions.tries(n)
  tries
}
