# decisions_otp

[![CI](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

> **Breaking:** decisions_otp 0.8.0 requires decisions 0.8, which requires
> json_blueprint 4. Its own API is unchanged from 0.7.0. From 0.6.0 or
> earlier, `runtime.handled` takes `decisions.work`'s answer,
> `Result(Worked(o), Refusal)`, in place of `Result(Standing(o), Refusal)`.
> See the
> [migration guide](https://github.com/gleam-dream/decisions/blob/main/docs/MIGRATION.md#migrating-to-decisions-07).

The BEAM around [`decisions`](https://github.com/gleam-dream/decisions/blob/main/README.md): everything that needs
processes, and nothing that keeps the truth. The record stays in the store.
Every process this package starts acts on rows and keeps none, so each can be
killed at any instant and its replacement carries on.

## Install

`decisions_otp` is released by Git tag of this repository, not on Hex.

```toml
[dependencies]
decisions = ">= 0.8.0 and < 0.9.0"
decisions_otp = { git = "https://github.com/gleam-dream/decisions.git", ref = "decisions_otp-v0.8.0", path = "integrations/decisions_otp" }
```

Each module's own documentation states what it gives. How its timing, live
hints and paging differ from `decisions_postgres` is in the runtime context of
the [design layer](https://github.com/gleam-dream/decisions/blob/main/docs/design/design-layer.pdf), "The two adapters compared".

## What a kill loses

| Process     | Killed: what is lost                                                                                                      |
| ----------- | ------------------------------------------------------------------------------------------------------------------------- |
| Sweeper     | Nothing: a wake-up leaves the backlog only in the transaction that acts on it.                                            |
| Dispatcher  | Nothing: a notice is marked delivered in the transaction that runs the follower.                                          |
| Worker      | Nothing: its claim dies with it, another worker takes the trigger, and `decisions.work` makes a second delivery harmless. |
| Store owner | Everything: the tables live in its memory. The runtime goes down with it to the application's supervisor.                 |

Put the store first under a `RestForOne` supervisor and the runtime after it:
a restarted store is empty and every earlier handle fails, so the runtime must
restart with it and take a fresh handle. `test/wiring_example.gleam` holds this
tree as compiled code (region `otp-runtime`).

A follower or `work` returns `decisions.HandlerFailure`, and the runtime acts
on `decisions.handling` of it alone: `Redeliver` for contention or an
unavailable store, not counted; `Backoff` for an application failure, a raising
handler, a conflict, an unreadable policy, a failed consult or a tool that
answered `Unsure`, counted; `SetAside` for what needs an operator; `Drop` for a
job whose occurrence moved on. A runtime transaction that crashes, or a commit
whose outcome is unknown, is delivered again uncounted. After 20 counted
failures by default the job is set aside. Every commit is seen whole by every
reader, and `restart` keeps every acknowledged commit; `named` and `subscribe`
return an `OwnerError` instead of failing silently.

## Admitting a trigger

Admit a trigger in one transaction: `decisions.happened` with the point's
superseding event, then `decisions.expect` with the trigger's key, in that
order. `happened` takes the core's subject lock (an id this store locks
like any other and keeps nothing for), so two admissions about one subject
run one after the other and the later one supersedes the earlier key. The
other order can deadlock; this store refuses one of the two transactions
with `Contended`, and the runtime delivers it again.

## Run the checks

From this directory, in the repository's development shell:

```sh
nix develop ../.. --command bash -c 'gleam build --warnings-as-errors && gleam test'
```

The race and crash scenarios that both stores are tested with are in the `bench`
package beside this one, which is not published:

```sh
cd bench && nix develop ../../.. --command gleam test
```

The scale run (condition H and use case 12 against the in-memory store)
prints its load and the machine with every number; the retained capture is in
[`docs/BENCHMARKS.md`](https://github.com/gleam-dream/decisions/blob/main/docs/BENCHMARKS.md):

```sh
cd bench && nix develop ../../.. --command gleam run
```

The design of this package is in the runtime and storage contexts of the
[design layer](https://github.com/gleam-dream/decisions/blob/main/docs/design/design-layer.pdf).
