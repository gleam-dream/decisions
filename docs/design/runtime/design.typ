#import "../.render/designlib.typ": *

#let title = [Runtime]
#let accent = "amber"
#let body = [
#section(title: "Foundation", lead: "The runtime context owns the processes around the record and how they deliver what the record says is owed.", body: [
  #goal(title: "Everything around an occurrence can be killed at any instant")[Each process reads its work from rows and acts in the transaction that removes it, so a replacement carries on from the store and recovery needs no code of its own.]
  #no-goal(title: "A process per occurrence")[An occurrence can wait for days and its truth is its record. A process holding it would be a second copy that must forget what the store undid; #adr(2) records the measurement.]
  #invariant(title: "A job leaves its queue only in the transaction that acts on it", enforcement: "mechanism")[A wake-up is taken, a notice marked delivered and a trigger finished inside the transaction that runs the verb or the follower, so a kill before the commit leaves the job for the next delivery.]
  #invariant(title: "A delivered job that finds nothing to do does nothing", enforcement: "mechanism")[`wake` writes nothing when nothing is due, `recommend_once` finds the occurrence it made, and a notice already delivered is skipped. At-least-once delivery is therefore enough everywhere.]
  #invariant(title: "A model call cannot take its caller down or outstay its deadline", enforcement: "mechanism")[An isolated call runs the model in a process of its own; a raise becomes `Raised`, a model whose heap passes its limit is killed and becomes `Raised`, and a model still running at the deadline is killed and becomes `Deadline`.]
  #principle(title: "Observations never control delivery")[A hint and a telemetry event are emitted after the transaction they describe. Missing one loses nothing, because the record is read again.]
])

#pending-ledger(
  pending-entry(title: "A true stop and start of the OTP runtime", kind: "ruling", since: "2026-11-15")[
    `runtime.pause` stops delivery while the runtime's processes stay up; stopping and starting the runtime is left to the application's own supervisor through `supervisor_of`. A stop and start owned by the runtime was declined in this build. Whether one is needed is open.
  ],
  pending-entry(title: "A model built inside its isolated process", kind: "build", since: "2026-11-20", adr: [#adr(57)])[
    `isolated.model` copies the application's model, and every heap term its function captures (a binary larger than 64 bytes is shared by reference), into a new process for each call, and `replay.replay` into one for each share. Until a model can be built inside that process, consumers keep a model small. Tracker issue 31 of `issues/first-applications-findings`.
  ],
)

#section(title: "Processes around the record", lead: "None of these processes keeps state; each can be killed and its replacement carries on from rows.", visual: diagram(
  altitude: "L2", viewpoint: "runtime", title: "The processes and what each owns",
  nodes: (
    (id: "store", label: "Store", sub: "record, wake-ups, notices, triggers", kind: "database", tint: "teal"),
    (id: "sweeper", label: "Sweeper", sub: "due wake-ups", kind: "service", tint: "amber"),
    (id: "dispatcher", label: "Dispatcher", sub: "settlement notices", kind: "service", tint: "amber"),
    (id: "workers", label: "Workers", sub: "one trigger each", kind: "service", tint: "amber"),
    (id: "model", label: "Isolated call", sub: "one model, one deadline", kind: "component", tint: "amber"),
    (id: "subs", label: "Subscribers", sub: "open cards, queues", kind: "frontend", tint: "amber"),
    (id: "follower", label: "Follower", sub: "application", kind: "external-system", tint: "slate"),
  ), edges: (
    (from: "sweeper", to: "store", relation: "call", label: "take due; wake in one transaction"),
    (from: "dispatcher", to: "store", relation: "call", label: "deliver notice in one transaction"),
    (from: "dispatcher", to: "follower", relation: "call", label: "run in that transaction"),
    (from: "workers", to: "model", relation: "call", label: "run outside a transaction"),
    (from: "workers", to: "store", relation: "call", label: "recommend_once, or attempt and settle"),
    (from: "store", to: "subs", relation: "pubsub", label: "hint after commit"),
  ), caption: [In the OTP runtime these are children of one supervisor over the backlog. In PostgreSQL the sweeper and the dispatcher are Grind workers and the hints come from `NOTIFY`.],
), body: [
  #points(
    [Three rules make every kill harmless, and none is about processes: admission is idempotent by key; a job leaves the queue in the transaction that acts on it; a wake-up that finds nothing due does nothing.],
    [What only the BEAM gives, and the runtime uses: a model call that cannot take its caller down; replay spread over every core; hints without polling; supervision with no recovery code; and a rollback when a process dies inside a transaction.],
  )
])

#section(title: "The supervised runtime", lead: "One supervisor, one sweeper, one dispatcher and a bounded number of workers over a backlog.", body: [
  #md-table(5, (
    [*Process*], [*Owns*], [*Keeps in memory*], [*Killed: what is lost*], [*Restarted by*],
    [Sweeper], [Delivering due wake-ups, and again at `until` one that arrived early], [The batch in hand], [Nothing: a wake-up leaves the backlog in the transaction that acts on it], [The runtime's supervisor],
    [Dispatcher], [Delivering each settlement to its point's follower], [The batch in hand], [Nothing: a notice is marked delivered in the transaction that runs the follower], [The runtime's supervisor],
    [Worker, `workers` of them], [Turning one trigger at a time into a recommendation], [The trigger in hand], [Nothing: the claim dies with the worker and another takes the trigger], [The runtime's supervisor],
  ))
  #points(
    [`runtime.config(backlog, points:, work:)` requires every handler: a `runtime.point(desk, settled:)` per point, whose follower runs in the transaction that marks the notice delivered, is handed the settled record as `decisions.read_record` returns it when the notice is delivered (`Begun(occurrence)`, or `NotBegun(pending)` for a record superseded or lapsed before it began, whose outcome is final; a notice whose id is not a `decisions.Key` is set aside), and returns `Result(Nil, decisions.HandlerFailure)` (`runtime.nothing_follows` when nothing does), and `work`, which turns a submitted trigger into a recommendation with `decisions.work` on the trigger's expected key (`isolated.try` for an isolated model) and returns what it answered through `runtime.handled`, which takes `work`'s `Worked` answer whole, so a worker is `decisions.work(..) |> runtime.handled` (#adr(102)), and gives a `runtime.Delivered`: a standing recommended or ended, tried or not, is `Done`; `Open` is `Again`, delivered again after a backoff without counting against the job's attempts, since the expectation's tries say when failures end the key; a refusal is `DeskRefused`. `runtime.submit(backlog, tx, desk, key:, expectation:, payload:)` admits a trigger in the transaction that learnt of it with `decisions.admit`: it expects the key and queues the job only when the key is newly expected, so every trigger worked has an expectation. A trigger job set aside after its attempts abandons its key with `decisions.abandon` (`"set aside: " <> reason`) in the transaction that sets it aside, so its expectation ends then, with its notice (#adr(101)). A trigger is worked once even when several workers look at it. Every notice reaches the follower in both runtimes (#adr(55)). Defaults: four workers, a poll of 100 ms, a batch of 100, 20 attempts, the name `"decisions_otp"`, a restart tolerance of 100 in 5 seconds, and no control.],
    [In an application's tree, `supervised(config)` is a child specification and `supervised_from(configure)` configures the runtime at every start, from the current handle of a store started by the same tree (`store.supervised`), under a `RestForOne` supervisor with the store first. A `Control` made once with `new_control` lets the application `pause` and `resume` delivery, ask `is_paused`, and find the supervisor and children by name (`supervisor_of`, `children_of`). A paused runtime's children finish the job in hand and then wait; its processes stay up. `Config.name` names the runtime in its telemetry (`source`).],
    [The strategy is one-for-one. No child holds state another needs. The supervisor allows 100 restarts in 5 seconds, so a child killed now and then is restarted at once and a child that crashes on every start, such as one over a stopped store, takes the runtime down to the application's supervisor.],
    [Each child's mailbox holds at most one message, its next look, and each look reads at most `batch` jobs. The backlog is the queue; nothing else is queued in memory.],
    [A delivery that does not commit is rolled back, and what happens to its job is the handling rule below, the same in both runtimes. In the OTP runtime a refusal of a verb the runtime calls itself is handled as `DeskRefused`, a handler that raises as `ApplicationFailed`, and a backlog call or a commit that fails, or a commit whose outcome is unknown, as `Redeliver`: nothing says the handler failed, so it is not counted. A `Redeliver` job is left out of the child's next look, so the jobs behind it go on, and delivered again two looks later; `[decisions, job, failed]` reports it with zero attempts. `Drop` is reported by `[decisions, job, dropped]`. A `Backoff` job waits the store's `retry_backoff`, doubled after each failure, and after `attempts` failures it is set aside.],
    [A job set aside leaves its queue, stays readable through the backlog's `aside`, and is reported by `[decisions, job, set_aside]`; the jobs behind it go on. A job for a point the runtime was not given is set aside at once. A wake-up whose record cannot be acted on (the handling rule says `SetAside`) is set aside with its occurrence, in one transaction: the occurrence leaves every queue and `waiting`, and its other wake-ups go aside too, as in PostgreSQL (#adr(70)). A look that met only transient failures waits `poll` before the next.],
    [Delivery is at least once. A kill between the commit and the next look can deliver a job again; a follower is safe to run twice when it writes only in the transaction it is handed.],
  )
  #answers(title: "Backlog", responsibility: [Hold the runtime's work as rows any store can implement.], interface: [`transaction`, `now`, `due`, `add_wake`, `undelivered`, `submit`, `claim_trigger`, `release`, `move`, `set_aside_occurrence`, `aside`.], interactions: [`decisions_otp/store.backlog` implements it over the OTP store; the runtime and the stress suite run unchanged over any other implementation.], invariants: [A worker receives a job as `Received`: the job, its failures so far and its version, from one read of one row. `move` runs in the acting transaction, says where the job goes (`Remove`, `Failed`, `NotYet`, `SetAside` or `FailedForGood`), and acts only on the version received, compared under the job's lock. Every write gives a job a version the store never gave before, so a job moves at most once for each time it is received; a wake-up scheduled again keeps its version, and one scheduled again after it was delivered or cancelled is another job. The occurrence is locked before its wake-ups. A trigger claim dies with the process that holds it, and `release` gives it up only after the transaction that decided the trigger's fate has ended. Reads outside a transaction see only committed rows.], failure: [`Failed` counts an attempt, and the job waits a backoff that doubles after each failure, at most 64 times the first; `NotYet` waits the same backoff without counting. `move` answers `False` for a job written since it was received, and changes nothing; the runtime then does nothing more in that transaction, and neither counts, abandons nor reports the job. A transient failure is reported without knowing whether the job is gone, since the store failed to answer. `FailedForGood` counts the last attempt and sets the job aside; `SetAside` counts none. A job set aside leaves its queue and stays readable through `aside`.])
])

#section(title: "Handler failures", lead: "One classification decides what becomes of a job whose delivery did not commit, in both runtimes.", body: [
  #points([A follower and a job handler return `decisions.HandlerFailure`: `DeskRefused(refusal)` when a verb of a desk refused, `ApplicationFailed(reason)` when the application's own work failed. A handler that raises is an application failure in both runtimes. `decisions.handling(failure)` turns it into a `Handling`, and the OTP runtime and the PostgreSQL workers act on that value alone (#adr(35), #adr(39), #adr(104)). Both allow 20 counted attempts by default. A `work` try that fails is not one: it is delivered again uncounted, and the expectation's tries end the key (#adr(101)).])
  #md-table(3, (
    [*Handling*], [*Given for*], [*What the runtime does*],
    [`Redeliver`], [A desk refusal: a contended or unavailable store], [Delivers the job again soon, not counted],
    [`Backoff`], [`ApplicationFailed` or a raise; a desk refusal: `StoreFailed(Conflict)`, `NoPolicy`, `ConsultFailed`, `ToolUnsure`], [Delivers the job again after a backoff, counted; when the attempts are used, sets it aside],
    [`SetAside`], [A desk refusal: `Unreadable`, `Unpublishable`, `InvalidFacts`, `ContradictoryReads`, `Unencodable`, `KeyTaken`], [Sets the job aside at once for an operator],
    [`Drop`], [A desk refusal: the occurrence moved on or the job can never apply], [Treats the job as done],
  ))
  #points([A job for a point the runtime was not given, and a notice no follower serves, are set aside at once. The timing of each runtime is in "The two adapters compared".])
])

#section(title: "The two adapters compared", lead: "The two packages share the classification; their timing, live notifications, setting aside and paging differ.", body: [
  #md-table(3, (
    [*Concern*], [*`decisions_otp`*], [*`decisions_postgres`*],
    [Classification], [`decisions.handling`, 20 attempts by default], [`decisions.handling`, 20 attempts by default],
    [`Redeliver`], [Delivered again two looks later (about two `poll`s), not counted; the jobs behind it go on], [Snoozed for 2 seconds (a trigger's `with_redeliver_after` unless set, #adr(102)), which uses no attempt; set aside after `with_snooze_limit` snoozes (1 000 unless set)],
    [`Backoff`], [Waits `store.Config.retry_backoff`, doubled after each failure, at most 64 times], [Retried after Grind's backoff (15 seconds doubling, unless the registered worker sets a retry policy)],
    [Live notifications], [Topics for one occurrence, one point, one decision set's queue and one point's review queue; a subscriber that falls behind is sent `Missed(count)`], [Everything, one point, or one occurrence; no `Missed`; `subscribe` is acknowledged and returns the listener's process to monitor],
    [Setting aside], [Acts on a job of the backlog (a wake-up, a notice or a trigger), and on the occurrence of a wake-up whose record cannot be acted on (#adr(70))], [`set_aside` acts on an occurrence; the workers set aside a wake-up row or a notice row, and the wake-up worker the occurrence of a record that cannot be acted on],
    [`occurrences_of`], [Commit order], [Id order],
    [`settled_since`], [Commit order], [Order of the admitting transactions, never passing one still running],
    [Restart], [In the VM only: `restart` keeps every acknowledged commit; a stopped owner loses everything], [Durable in the database],
  ))
])

#section(title: "Delivery over PostgreSQL", lead: "Grind jobs admitted in the caller's transaction deliver wake-ups and notices; a row says whether a job still has work.", visual: sequence(
  title: "A wake-up job finds its row, wakes, and removes the row", participants: (
    (id: "verb", label: "Verb", shape: "control"),
    (id: "db", label: "PostgreSQL", shape: "database"),
    (id: "grind", label: "Grind", shape: "queue"),
    (id: "worker", label: "Wake worker", shape: "control"),
  ), steps: (
    seq-msg("verb", "db", "schedule: insert wake row, submit job at its time"),
    seq-note("db", "the row and the job commit with the verb, or neither does"),
    seq-msg("grind", "worker", "deliver the job"),
    seq-msg("worker", "db", "is the row still pending?"),
    seq-alt("pending", (
      seq-msg("worker", "db", "waker(occurrence); remove the row"),
    ), otherwise: (
      seq-note("worker", "row gone: do nothing", side: "left"),
    )),
    seq-opt("came early", (
      seq-msg("worker", "grind", "snooze until"),
    )),
  ), caption: [Grind cannot cancel a job, so a decided occurrence leaves jobs whose rows are gone; they do nothing when they arrive.],
), body: [
  #points(
    [Start-up order: run `migrate`; build the store and the desks over its port; put the workers on Grind's configuration, since workers must be registered before Grind starts; start Grind in the application's tree; then run `sweep`. The compiled wiring example and its test follow this order.],
    [`wake_worker(store, wakers)` takes the waker of every point that has holds, validity or steps. One delivery is one transaction. It takes the occurrence's lock before it reads the wake-up's row, in the order every verb takes them, so of two deliveries at once the second finds the row gone. When the wake-up's row is no longer pending nothing happens; otherwise the point's waker runs, and the row is removed when it is done or kept and the job snoozed to `until` when it came early. A job whose lease expires is replayed up to 10 times; after that it is an abandoned delivery, below.],
    [A waker's refusal and a waker that raises follow the handling rule like a follower's failure: `Redeliver` snoozes the job without an attempt, and after `with_snooze_limit` snoozes without an outcome, an early wake-up counting too, the wake-up is set aside and reported; `Backoff` is counted toward `with_wake_attempts` (20 unless set). The row is set aside in the transaction that ends the job (Grind's `worker.with_ending`), so a job that fails does not leave its row pending. Four ends leave the row to `sweep`: a cancellation, an input that does not decode, an operator's act through `grind/admin`, and an end on a node of an earlier release whose own write of the row was refused. Grind keeps the job's answer when the store refuses the write, and tries only the write again (#adr(105)). A wake-up for a point with no waker is set aside.],
    [`settlement_worker` delivers notices of the points named with `following`. A follower is `#(point name, fn(connection, occurrence id) -> Result(Nil, decisions.HandlerFailure))`. Every notice reaches it, including one for a record that ended before it began; `decisions.read_record` reads it as the OTP runtime hands it over (#adr(55)). One delivery locks the notice's row, runs the follower and marks the notice delivered in one transaction, so the follower's database writes happen once per notice. A delivery that finds the row held by another does not wait for it: it snoozes, so a follower that hangs holds one connection of the pool (#adr(69)). An effect outside the database may happen more than once and must be keyed by the occurrence id.],
    [A follower's failure follows the handling rule, counted toward `with_settlement_attempts` (20 unless set). An early wake-up is snoozed by the time left on the store's clock. Each set-aside of a worker emits the `set_aside` event from a job of its own, admitted in the transaction that set the row aside, so the event never announces one that rolled back (#adr(105)); every event carries `source`, the store's name (`with_name`).],
    [Without `following(point)`, a settlement is recorded in `decisions_settled` and nothing is delivered.],
    [An abandoned delivery is a wake-up or notice job whose node died or which outlived its lease once its replays are used up; Grind holds it uncertain. Each worker declares through Grind what becomes of it (Grind calls this a settlement, which is not a decision's settlement or its notice). The rule reads only the job's row, writes nothing, and treats the row, not the job, as the authority on whether work remains: a row no longer pending ends the job succeeded; a pending row is delivered again, since delivery is idempotent, at most three times per job; past that bound the job ends failed with the reason, and the row is set aside in the transaction that ends it, as for any job that fails; a requested cancellation, under which Grind refuses a replay, ends the job failed and leaves the row pending for the sweep (#adr(56)).],
    [`sweep(store, db)` admits a job for every pending wake-up and every undelivered notice of a followed point whose job will not deliver it: none was admitted or kept, it ended, or it is held uncertain with no settlement to come. A job held uncertain whose settlement is still due is left to that settlement, and a job left uncertain for a person is replaced and reported, so a pending row is never left without delivery (#adr(45), #adr(56)). A failure to read a job is an error of the sweep, never a row taken for one without a job. `deliver_notices` delivers the notices due now through the settlement worker's code path. `deliver_due(store, db, wakers, limit:)` delivers now, through the worker's own code path, every pending wake-up that is due on the store's clock, the earliest first, and returns how many it delivered. It is for tests that use `with_clock_offset`, whose Grind jobs are scheduled on the database's clock, and for an operator. It is safe beside the worker: the job that arrives later finds the row gone.],
  )
])

#section(title: "Isolated model calls", lead: "A worker runs its model in a process of its own, then recommends or records the failure.", body: [
  #points(
    [`isolated.model(inner, within:, heap:)` returns a model that runs `inner` in a new process. A raise becomes `Raised`; a model whose heap passes `heap`, an `isolated.HeapLimit` of whole megabytes and at least one, is killed by the runtime at once and becomes `Raised`, so a model that allocates without bound cannot exhaust the node within its deadline (#adr(71)); a model that has not answered by the deadline is killed and becomes `Deadline(within)`. The caller never waits longer than the deadline and the time to kill. The model's process is not linked to the caller, so its death never takes the caller down, and a watcher kills it when the caller exits, so a worker killed while its model hangs leaves no model running. The child reads through the `Sources` the caller's run handed it, so it receives what that run's snapshot holds (#adr(82)). The reads it received cross back to the caller, each once, in the order first received: on the recommendation, with a cascade's abstaining stages in its explanation, or on the failure when the model failed or raised in its process, so `work` records them on the failed attempt `isolated.try` answers. A reporting model is believed across the boundary. The child's run is carried into the caller's (`decisions/internal/carried`): what an observed model receives there is counted in the caller as it arrives, and a reporting model it runs stops the caller counting what it does not report, so a model killed at its deadline or for its heap has on its failure the reads an observed model received before the kill, and a killed reporting model, which reported nothing, has none (#adr(85)). The reporting model's stop ends with the child's process, so the model around a killed child counts its own later reads; a read a tool of the child makes after the kill, while the caller's run is still open, counts as any read made then (#adr(88)).],
    [`isolated.try(source:, context:, sources:, model:)` is the try of an isolated model for `decisions.work`, which takes the key's try in one transaction of its `in:`, runs the try outside any transaction, and settles what it answered in another (#adr(94), #adr(101)): `Recommend` of the proposal around the model's recommendation, or `Failed` with its failure, which carries the reads the model received. The try is taken before the model runs, so workers that hold one try of a job record at most one failed attempt for it and one recommendation (a delivery that takes its try after a failure committed holds the next number, and its failure is the next attempt), and a key that ended or was recommended answers `Untried` with `Ended(cause)` or `Recommended(occurrence)` and runs no model (#adr(102)); a key nothing expects is refused `NotExpected` before the model runs. A model that answers after the expectation lapsed, was abandoned or given up is `Tried` with `Recommended(occurrence)`, the occurrence expired; one that answers after a newer event superseded the key is `Tried` with `Ended(Superseded(event))`, and nothing is recorded. `in:` is `store.transaction(s, _)`, or with PostgreSQL `decisions_postgres.transaction(db, _)`. A deadline or a raise is reported as `[decisions, model, failed]` by the try, under the point and key of the attempt it is handed (`decisions.attempt_point`, `decisions.attempt_key`). There is no precondition in the settling transaction: every trigger is expected when it arrives, and a try that finds its work moot answers `Abandon(reason)` (#adr(101)).],
  )
])

#section(title: "Fabric agent runs", lead: "A finished Fabric run's record is the source of its recommendation's reads, kept as evidence when the occurrence is admitted.", body: [
  #points(
    [A Fabric agent's tools run in Fabric's processes, outside `model.run`, so nothing observes their reads. Fabric keeps every call with its arguments and the result its model received, and answers a `tool.read` tool's repeated question from its first result. `decisions_fabric` reads that record as `decisions` reads a model (#term("term-derived-reads")): a call of a tool the application lists whose result reached the model, `Succeeded`, with its content as recorded whatever the tool's output codec reads today, or `Reconciled` unless Fabric's `tool.reconciled` reads it as a failure or note, once a model attempt was started with it, is the read named by the tool, the arguments as Fabric compares them (`tool.read_key`), and the digest of the result. A failed call is not a read, as a source's failure is not; a delegation is not, since a sub-agent's run reads for itself; a recalled call is the read it recalled. Only a finished run is read; one that is working, unattended or suspended is refused. A run whose model received media from a listed tool (Fabric's `tool.bind_with_media`) is refused, since a read holds text only. Where the record still gives one read two contents, the run is `Contradicted`, as in `decisions/model` (#adr(91)).],
    [The step that says what to record for the run keeps every read's content as evidence first, in the transaction that recommends or records the failure, so it is not a `decisions.work` try, which runs outside any transaction: the application expects the key and settles `outcome`'s answer in that one transaction (#adr(101)), so nothing names evidence that was not kept, so the record resolves after Fabric drops the run and the export needs no `Archive.reads`. The explanation names the run whose reads these are: `RunAction` for a handed-over call, naming this run's delegation when a sub-agent handed its call over, and `RunAnswer` otherwise. What the output is, which cause a run that did not answer has, and the facts are the application's; the signals are computed from the reads the recommendation carries, each with its content, so they and the record never disagree about what was read.],
    [A candidate Fabric agent replays an exported example through `answered`, which binds a read tool to answer from `model.recorded` with the argument the record names, so the canonical argument has one definition, for recording and for replay. Its finished run becomes the candidate model's answer through `replayed`, which asks the record again every question a listed tool's body was asked and fails with `NotRecorded` where the record holds none, so a replay never scores an answer given without the record's reads.],
  )
  #answers(title: "decisions_fabric", responsibility: [Turn what a finished Fabric run's model received into `decisions` reads, keep their content as evidence, and build the try's outcome, whose recommendation names the run.], interface: [`read(definition)`, `argument(definition, input)`, `answered(definition, by: sources)` for a candidate agent replayed from a record, `received(snapshot, reads:)`, `outcome(received, output:, by:, signals:, proposing:, keeping:, in:)` returning the try's `decisions.Outcome`, `Recommend` of the proposal `proposing` builds or `Failed`, `replayed(received, by:, output:)`.], interactions: [The application calls it with a `fabric/run.Snapshot` after the run finished, as the key's try, and settles the try with what `outcome` answered (#adr(101)); it reads the snapshot and writes only through the application's `model.Evidence`.], invariants: [A `Received` holds one content per read, each once in the order first received; a read's reference is `model.reference` of its tool, its canonical arguments and its content; keeping twice writes once.], failure: [`received` refuses a run that has not finished (`NotFinished`), a list naming one tool twice (`ListedTwice`) and a listed tool's result that reached the model with media (`ReadWithMedia`); `outcome` answers `Failed` with `Contradicted(read, argument)` and no reads when the record gives one read two contents; `outcome` returns `EvidenceFailed(read, reason)` when the evidence store fails to keep a read.])
])

#section(title: "Replay across processes", lead: "A replay is a pure function of each example, so it spreads over every core.", body: [
  #points(
    [`replay.replay(examples, candidate, same:, across:)` runs `learning.replay_one` over at most `across` processes and merges the results in order. The tally and the unanswered examples equal those of `learning.replay`.],
    [`replay.map(items, across, work)` is the bounded map underneath. It keeps the order of its input and reports a process that died as an `Error` in its place.],
  )
])

#section(title: "Live hints", lead: "A process holding a card or a queue is told after a commit that something it watches changed.", body: [
  #points(
    [In the OTP store, `store.subscribe(s, to: topic, hints:)` returns a `Result` (an `OwnerError` when the owner is stopped or does not answer in time) and registers a subject for an occurrence, a point, a queue or a point's review queue (`ToOccurrence`, `ToPoint`, `ToQueue`, `ToReviews`). A hint is sent after a commit and never for a transaction that rolled back. A subscriber that falls behind gets `Missed(count)` before its next hint, or by itself as soon as its mailbox has room again when no further change comes, so it reads everything it watches again; a subscriber that exits is forgotten.],
    [In PostgreSQL every append sends `NOTIFY` on `decisions_changed` inside the appending transaction, so it arrives only on commit. `decisions_postgres/live` runs one listener with a connection of its own, outside the pool, that forwards notifications to subscribers of `Everything`, a `Point` or an `Occurrence`, indexed by topic, so a notification costs the subscribers of its topics and not every subscription. `subscribe` is acknowledged and returns the listener's process: a subscriber monitors it to learn that the listener went away, then subscribes again. A notification is lost while the listener's connection is down and when the listener restarts; the listener checks its connection every 500 ms, opens a new one when the server closed it, and does not report the gap. Nothing bounds a subscriber's mailbox. The subscriber's contract is therefore: listen, and poll `queue.positions(db, ids)` for the occurrences it holds, reading again any whose last sequence number moved.],
  )
  #behavior(title: "A validator holding a card learns that someone else decided", area: "Live", level: "interface")[
    #given[Two validators have the same card open.]
    #when[One of them decides and the transaction commits.]
    #then[The other is told the card changed and, reading again, sees the outcome.]
    #then[When the notice is missed, reading the card again still shows the outcome.]
  ]
])

#section(title: "Telemetry", lead: "Sinal events describe deliveries after they committed or rolled back; no verb of the core emits anything.", body: [
  #md-table(2, (
    [*Package*], [*Events*],
    [`decisions_otp/telemetry`], [`settlement_delivered`, `trigger_worked`, `wake_delivered` with its outcome, `job_failed`, `job_dropped` for a job removed as done, `job_set_aside`, `model_failed` for a deadline or a raise. Every record carries `source` (the runtime's `Config.name` or the request's source), the point, the occurrence (the trigger's key for a trigger) and a correlation derived from the occurrence id; durations are in microseconds.],
    [`decisions_postgres/telemetry`], [`wake_delivered`, `wake_rescheduled`, `settlement_delivered`, `set_aside` for a wake-up, a notice or an occurrence; every record carries `source`, the store's name (`with_name`).],
  ))
  #points([A handler runs synchronously in the emitting process unless the application routes the prefix to a Sinal forwarder; a slow handler slows a delivery process, never a verb, and never holds a lock.], [Neither package attaches a handler. Sinal binds a handler to the process that attached it and detaches it when that process exits, so an application attaches a handler that must outlive a call from a long-lived supervised process.])
])

#section(title: "The stress suite", lead: "The port's clauses that need several processes, and the race and crash conditions, written once against any store.", body: [
  #points(
    [A race starts every process at a gate and releases them in shuffled order. A crash is `process.kill` at a named kill point. Every scenario ends with the invariant check over the points it used.],
    [A store runs the suite by building a `stress.Target` and calling `stress.run(target, load)`; `default_load` and `light_load` fix the sizes. The suite is `decisions_otp_bench/stress`, in a package that is not published (#adr(112)). Every scenario runs against the OTP store and against PostgreSQL, each as one test there, at the light load in `gleam test` and at the default load on request (#adr(26)). The PostgreSQL target drives `decisions_otp/runtime` over its own tables through a test-only backlog; production delivery there remains Grind's. Where a scenario restarts the store, the PostgreSQL target stops the runtime and its pool and opens a new pool over the same schema; it does not restart the server. In the OTP store the restart scenario commits while the restart is in flight, and the invisibility scenario checks that a commit appears whole.],
    [`decisions_otp_bench/scale` writes the workloads of condition H and use case 12 once against the same target: H1 to H6 and moderation at volume. Each asserts that the work was done as well as timing it. The results and their limits are in `docs/BENCHMARKS.md`.],
  )
])

]
