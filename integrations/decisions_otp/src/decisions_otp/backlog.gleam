//// The durable work a runtime delivers, as a contract any store can
//// implement: wake-ups that are due, settlement notices not yet
//// delivered, and triggers not yet turned into recommendations. Each is a
//// row in the store, so the processes that deliver them keep nothing that
//// a kill could lose.
////
//// `decisions_otp/store.backlog` implements it over the process-safe
//// in-memory store. Another store implements it over its own tables and
//// can then run `decisions_otp/runtime` and the scenarios of
//// `decisions_otp_bench/stress` unchanged.
////
//// What an implementation must guarantee:
////
//// - `move` is the one function that says where a job goes. It acts only
////   on the job **as it was received**: it compares `Received.version`
////   under the job's lock, and answers `False`, having changed nothing,
////   when the job was written since. So a job moves at most once for each
////   time it is received.
//// - **A version is a number the store never gives twice** as long as it
////   keeps its rows, to any job, also after a delete. It is not a count per
////   row and not a time: a wake-up delivered and then scheduled again for
////   the same instant is another job. Every write to a job gives it a new
////   one, and a `schedule` or an `add_wake` that finds the wake-up there
////   writes nothing.
//// - `due`, `undelivered` and `claim_trigger` take the job, its attempts,
////   its version and the end of its backoff from **one read of one row**.
//// - **The occurrence is locked before its wake-ups**, by `move`,
////   `add_wake` and `set_aside_occurrence`. A verb takes that lock with the
////   port's `load`, before it calls `schedule`.
//// - `move` writes the store's own job. From `Received` it uses only the
////   version and what names the job: the id of a notice or a trigger, and
////   the point, the occurrence and the time of a wake-up.
//// - `claim_trigger` claims outside any transaction, and **the claim dies
////   with the process that holds it**: a worker killed while it works a
////   trigger leaves the trigger to the next worker. It never hands out a
////   trigger already removed: check the row again after claiming it.
//// - A job set aside leaves its queue and stays readable through `aside`.
////   `SetAside` and `FailedForGood` set aside a **job** (a wake-up, a notice,
////   a trigger);
////   `set_aside_occurrence` acts on the occurrence a wake-up is about, when
////   its record cannot be acted on, so that it leaves every queue and
////   `waiting`, as in PostgreSQL.
//// - Reads outside a transaction (`due`, `undelivered`, `aside`) see only
////   committed rows.
////
//// ```gleam
//// import decisions_otp/backlog
//// import decisions_otp/store
////
//// let jobs = store.backlog(s)
//// let assert Ok(key) = decisions.key("message-42")
//// let assert Ok(Nil) =
////   store.transaction(s, fn(tx) { jobs.submit(tx, key, "{}") })
//// ```

import decisions.{type Key}
import decisions/store.{type Notice, type StoreError, type Wake}
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}

/// A settlement notice waiting for delivery, with the id the store gave it.
pub type Pending {
  Pending(id: Int, notice: Notice)
}

/// A trigger submitted for a worker (`runtime.submit`): `key` is the
/// expected key the worker settles with `decisions.work`, and `payload` is
/// the application's own text.
pub type Submitted {
  Submitted(id: Int, key: Key, payload: String)
}

/// One job of the backlog.
pub type Job {
  /// A wake-up for an occurrence.
  WakeJob(wake: Wake)
  /// A settlement notice.
  NoticeJob(pending: Pending)
  /// A trigger for a worker.
  TriggerJob(submitted: Submitted)
}

/// A job as a worker received it: how many attempts have failed so far, and
/// the version of what it read. A store makes one from the job's row.
pub type Received(job) {
  Received(job: job, attempts: Int, version: Int)
}

/// The same job received, as one of the kinds of `Job`.
pub fn as_job(received: Received(a), job: fn(a) -> Job) -> Received(Job) {
  Received(..received, job: job(received.job))
}

/// Where a job goes next.
pub type Next {
  /// Off its queue, as done.
  Remove
  /// Back in its queue with one more failed attempt, after the backoff for
  /// that many: the store's own wait after the first, doubled after each
  /// failure, at most 64 times it.
  Failed
  /// Back in its queue without a failed attempt, after the same backoff, for
  /// the given number of failures: a trigger whose try failed and left the next
  /// open, which the expectation's tries bound.
  NotYet(after_failures: Int)
  /// Set aside: out of its queue, where `aside` reads it with the reason and
  /// the attempts failed so far.
  SetAside(reason: String)
  /// Set aside with one more failed attempt, which was its last.
  FailedForGood(reason: String)
}

/// A job set aside after it failed, with why, and how many attempts
/// failed.
pub type Aside {
  Aside(job: Job, reason: String, attempts: Int, at: Timestamp)
}

/// What a runtime's transaction over the backlog found. It is the value
/// that `Backlog.transaction` carries, so one transaction function serves
/// every job.
pub type Handled {
  /// The job was acted on. `again` is when a wake-up must be delivered
  /// again, because it arrived early.
  Acted(again: Option(Timestamp))
  /// The job was written since it was received: nothing is done to it, and
  /// nothing else in the transaction either.
  Gone
}

/// The backlog of one store. Every function that takes `tx` runs in the
/// caller's transaction.
pub type Backlog(tx) {
  Backlog(
    /// Run `body` in one transaction: commit on `Ok`, roll back on
    /// `Error`. When it raises, roll back and raise again.
    transaction: fn(fn(tx) -> Result(Handled, String)) ->
      Result(Handled, String),
    /// The store's clock.
    now: fn() -> Timestamp,
    /// Committed wake-ups due at the given time, the earliest first, at
    /// most the given number.
    due: fn(Timestamp, Int) -> Result(List(Received(Wake)), StoreError),
    /// Add one wake-up, leaving the occurrence's others in place. One that
    /// is there already stays as it is, with its failures.
    add_wake: fn(tx, Wake) -> Result(Nil, StoreError),
    /// Committed notices not yet delivered, oldest first, at most the
    /// given number.
    undelivered: fn(Int) -> Result(List(Received(Pending)), StoreError),
    /// Admit a trigger, in the transaction that learnt of it.
    submit: fn(tx, Key, String) -> Result(Nil, StoreError),
    /// Claim the oldest trigger no live process holds, for the calling
    /// process.
    claim_trigger: fn() -> Result(Option(Received(Submitted)), StoreError),
    /// Release the calling process's claim on a trigger. The runtime
    /// calls it after the transaction that moved the trigger has ended,
    /// never inside it, so that no other worker claims a trigger whose fate
    /// is not yet committed.
    release: fn(Submitted) -> Nil,
    /// Put a job where it goes next. `False` when it was written since it was
    /// received (another delivery moved it, or it was cancelled): then
    /// nothing changes.
    move: fn(tx, Received(Job), Next) -> Result(Bool, StoreError),
    /// Set aside an occurrence whose record cannot be acted on (it no
    /// longer decodes, for one): take it out of every queue and of the
    /// port's `waiting`, and set aside each of its pending wake-ups, with
    /// the reason. The runtime calls it in the transaction that sets aside
    /// the wake-up that found the record so.
    set_aside_occurrence: fn(tx, String, String) -> Result(Nil, StoreError),
    /// Every job set aside, oldest first.
    aside: fn() -> Result(List(Aside), StoreError),
  )
}

/// The point and occurrence a job is about, or the trigger's key, for a
/// report.
pub fn about(job: Job) -> #(String, String) {
  case job {
    WakeJob(wake:) -> #(wake.point, wake.occurrence)
    NoticeJob(pending:) -> #(pending.notice.point, pending.notice.occurrence)
    TriggerJob(submitted:) -> #("", decisions.key_to_string(submitted.key))
  }
}
