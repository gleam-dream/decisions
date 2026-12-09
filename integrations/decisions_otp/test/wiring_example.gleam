//// The wiring of an application on `decisions_otp`, compiled and run by
//// `wiring_example_test`. The repository README quotes the region
//// `otp-runtime`.

import decisions
import decisions/policy.{AnyoneHolding}
import decisions/wire
import decisions_otp/runtime
import decisions_otp/store
import gleam/option.{Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/result

// snips-start: otp-runtime
/// The refund point, its gated tool, and what follows a settlement.
pub fn refund_desk() -> decisions.Desk(String, decisions.Ordinary, store.Tx) {
  decisions.desk(
    decisions.point("billing.fee_refund", wire.text()),
    drives: fn(_) {
      decisions.Gated(
        name: "refund",
        guard: fn(_, _) { Ok([]) },
        execute: fn(tx, released) {
          // The gated tool's write commits with the verdict that released it.
          store.add(tx, "refunds", decisions.output(released))
          Ok(Nil)
        },
      )
    },
    under: fn(_) {
      policy.new(version: 1, rules: [], otherwise: AnyoneHolding("finance"))
      |> result.replace_error("the policy is malformed")
    },
    over: store.port(),
  )
}

/// What follows a settled refund: here, a row in the same transaction. A
/// record that ended before it began (superseded, or lapsed at its own
/// deadline) is handed over too, and asks nothing of this follower.
pub fn tell_the_customer(
  tx: store.Tx,
  record: decisions.Record(String),
) -> Result(Nil, decisions.HandlerFailure) {
  case record {
    decisions.Begun(refund) -> {
      store.add(
        tx,
        "outbox",
        "your refund " <> decisions.key_to_string(refund.id) <> " is settled",
      )
      Ok(Nil)
    }
    decisions.NotBegun(_) -> Ok(Nil)
  }
}

/// The application's tree: the store first, then the runtime that
/// delivers its wake-ups, settlements and triggers. `RestForOne`: if the
/// store's owner exits (losing everything), the runtime restarts with it
/// and takes a fresh handle.
pub fn start(
  name: store.Name,
  control: runtime.Control,
) -> Result(actor.Started(supervisor.Supervisor), actor.StartError) {
  supervisor.new(supervisor.RestForOne)
  |> supervisor.add(store.supervised(store.defaults(), named: name))
  |> supervisor.add(
    // Configured at each start, from the store's current handle.
    runtime.supervised_from(fn() {
      use s <- result.map(
        store.named(name) |> result.replace_error("the store is not running"),
      )
      runtime.Config(
        ..runtime.config(
          store.backlog(s),
          points: [runtime.point(refund_desk(), settled: tell_the_customer)],
          work: fn(_trigger) { Ok(runtime.Done) },
        ),
        name: "refunds",
        control: Some(control),
      )
    }),
  )
  |> supervisor.start
}
// snips-end: otp-runtime
