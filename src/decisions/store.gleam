//// The storage port: everything the desk needs from a store, always inside
//// the caller's transaction. An adapter implements `Port` once for its
//// store; `decisions/memory` is the one in this package, and
//// `decisions/conformance` checks any adapter against the contract below.
////
//// The port has eight functions. Each exists because a guarantee rests on
//// the store and the core cannot provide it alone:
////
//// | Function | Why it exists |
//// | --- | --- |
//// | `load` | Reads an occurrence and **locks it, even when it does not exist yet**, so two deliveries of one trigger cannot both admit it |
//// | `append` | Adds entries and replaces the head in one write; refuses a sequence number it holds and a second release |
//// | `waiting` | Finds the undecided occurrences of a point about a subject, for superseding, in a stable order |
//// | `schedule` | Replaces an occurrence's pending wake-ups; an empty list cancels them |
//// | `settled` | Admits one durable notice that an occurrence settled, so what follows can start |
//// | `savepoint` | A mark the desk can go back to, around the guard and the gated tool, so a tool that writes and then refuses leaves nothing behind |
//// | `now` | The store's clock, read after the lock |
//// | `new_id` | A fresh id, for a key no trigger names (`decisions.new_key`) |
////
//// The port offers no way to take, acknowledge or postpone a wake-up or a
//// notice. Delivery belongs to the runtime that drives the desk: the
//// supervised runtime of `decisions_otp` (its sweeper and dispatcher), and
//// the Grind workers of `decisions_postgres`. The port only records what
//// is pending.
////
//// `Inspection` is not part of the port. It is what an adapter supplies so
//// that `decisions/conformance` and `decisions/testing` can look at what it
//// stored. An application reads where an occurrence stands through its
//// adapter's committed reads instead: `decisions_otp/store.head` and
//// `heads`, `decisions_postgres.head` and `decisions_postgres/queue`.
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/ending.{type Ending}
import decisions/internal/rescue
import decisions/key.{type Key}
import decisions/model.{type Cause}
import decisions/vocabulary.{type Subject}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}

/// An entry as the store keeps it. `kind` is the entry's kind (see
/// `decisions/entry.kind`), kept as a column so the store can hold "at
/// most one `released` per occurrence" behind a unique key. `event` is the
/// entry's JSON text, which only the point's codec decodes.
pub type Stored {
  Stored(seq: Int, at: Timestamp, kind: String, event: String)
}

/// What the store keeps beside an occurrence's entries, so that queues and
/// superseding can find it without decoding an entry. The desk writes it
/// with every append.
pub type Head {
  Head(
    /// The decision point's name.
    point: String,
    subject: Subject,
    /// Where the occurrence stands. `Pending` while the record is expected
    /// and has not begun. Store it with `status_name`.
    status: Status,
    /// The decision sets whose queues the occurrence waits in. Empty
    /// unless the status is `Awaiting`.
    awaiting: List(String),
    /// When the occurrence next needs attention: the end of its validity
    /// while it waits, the end of its hold while it is held, and its
    /// `recommend_by` while it is `Pending`, which always has one.
    due: Option(Timestamp),
    /// When the recommendation arrived, or the first attempt when there is
    /// no recommendation yet. A queue orders by `due`, then by this.
    arrived: Timestamp,
    /// Who has approved the output that stands. A queue leaves a card out
    /// for a validator who already approved it.
    approved: List(String),
    /// Who may not decide this occurrence whatever sets they hold: whoever
    /// already approved the output that stands, and the person who asked
    /// or recommended it as their own act when every alternative of the
    /// eligibility bars them. A queue leaves the card out for them. Someone
    /// barred only under the one alternative they qualify for (the
    /// requester holding only `finance` under
    /// `Either([SomeoneElseHolding("finance"), AnyoneHolding("head")])`)
    /// is not listed, so a queue may still show them the card, and `open`
    /// refuses them with `NotEligible`. Empty unless the status is
    /// `Awaiting`.
    may_not_decide: List(String),
    /// Sampled, released, and not yet reviewed.
    review_pending: Bool,
    /// The failed attempts on the record, `None` when no attempt failed.
    /// They all come before the recommendation, so they stop growing once
    /// it exists.
    failures: Option(Failures),
  )
}

/// The failed attempts on a record that has any: how many, at least one,
/// and the cause of the last. One value, so a head cannot hold a count
/// without a cause or a cause without a count, and opaque, so it cannot
/// count none: every store keeps the same heads.
pub opaque type Failures {
  Failures(count: Int, last: Cause)
}

/// Failed attempts: `count` of them, the last failed with `last`. Refused
/// for a count below one: a record with no failed attempt has none.
pub fn failures(count count: Int, last last: Cause) -> Result(Failures, Nil) {
  case count >= 1 {
    True -> Ok(Failures(count:, last:))
    False -> Error(Nil)
  }
}

/// How many attempts failed: at least one.
pub fn failure_count(failures: Failures) -> Int {
  failures.count
}

/// The cause of the last failed attempt.
pub fn last_failure(failures: Failures) -> Cause {
  failures.last
}

/// How many attempts failed: 0 when none did.
pub fn failed_attempts(failures: Option(Failures)) -> Int {
  case failures {
    Some(Failures(count:, ..)) -> count
    None -> 0
  }
}

/// Where an occurrence stands, as its head keeps it: the statuses of
/// `decisions/occurrence.Status` without their payloads, with
/// `WaitingForReturns` kept as `Recommended`, and `Pending` for
/// a record that has not begun: a recommendation is expected
/// (`decisions.expect`), perhaps with failed attempts recorded. A record
/// superseded before it began is `Expired`.
pub type Status {
  Pending
  Recommended
  Awaiting
  Accepted
  Held
  Released
  Rejected
  /// Ended by expiry, and how: a lapse, an abandon, a give-up, a
  /// supersession or an occurrence's own expiry, told apart without
  /// decoding an entry (ADR 0092). Only an expired head has an ending.
  Expired(ending: Ending)
  Withdrawn
  Refused
}

/// The name a store keeps for every status, in the order of `Status`.
pub const status_names = [
  "pending",
  "recommended",
  "awaiting",
  "accepted",
  "held",
  "released",
  "rejected",
  "expired",
  "withdrawn",
  "refused",
]

/// The stable name a store keeps for a status, such as `"awaiting"`. An
/// expired status keeps its ending beside the name (`ending_of`).
pub fn status_name(status: Status) -> String {
  case status {
    Pending -> "pending"
    Recommended -> "recommended"
    Awaiting -> "awaiting"
    Accepted -> "accepted"
    Held -> "held"
    Released -> "released"
    Rejected -> "rejected"
    Expired(_) -> "expired"
    Withdrawn -> "withdrawn"
    Refused -> "refused"
  }
}

/// The ending a store keeps beside a status's name: `Some` exactly for an
/// expired one.
pub fn ending_of(status: Status) -> Option(Ending) {
  case status {
    Expired(ending) -> Some(ending)
    Pending
    | Recommended
    | Awaiting
    | Accepted
    | Held
    | Released
    | Rejected
    | Withdrawn
    | Refused -> None
  }
}

/// The status a stored name and ending stand for: an `"expired"` name
/// with its ending, any other name without one. `Error(Nil)` for a name
/// no status has, an expired name with no ending, or an ending beside
/// another name.
pub fn status_of(
  name: String,
  ended ended: Option(Ending),
) -> Result(Status, Nil) {
  case name, ended {
    "expired", Some(ending) -> Ok(Expired(ending))
    _, Some(_) -> Error(Nil)
    "pending", None -> Ok(Pending)
    "recommended", None -> Ok(Recommended)
    "awaiting", None -> Ok(Awaiting)
    "accepted", None -> Ok(Accepted)
    "held", None -> Ok(Held)
    "released", None -> Ok(Released)
    "rejected", None -> Ok(Rejected)
    "withdrawn", None -> Ok(Withdrawn)
    "refused", None -> Ok(Refused)
    _, None -> Error(Nil)
  }
}

/// Whether `waiting` returns a record with this status: it has not begun,
/// or it is recommended, awaiting or held, so nothing has been released
/// and an event can still supersede it.
pub fn is_waiting(status: Status) -> Bool {
  case status {
    Pending | Recommended | Awaiting | Held -> True
    Accepted | Released | Rejected | Expired(_) | Withdrawn | Refused -> False
  }
}

/// Whether an occurrence with this status has settled: nothing changes its
/// outcome any more. A record that has not begun is `Pending`, not
/// settled; one superseded or lapsed before it began is `Expired`.
pub fn is_settled(status: Status) -> Bool {
  case status {
    Released | Rejected | Expired(_) | Withdrawn | Refused -> True
    Pending | Recommended | Awaiting | Accepted | Held -> False
  }
}

/// Why the store refused or failed.
pub type StoreError {
  /// The write breaks the contract: a sequence number the store already
  /// holds, a second `released` entry, or entries that do not follow the
  /// last one. Roll the transaction back. Running it again from the start
  /// reloads the record, so it is safe, but a conflict that repeats points
  /// at a second writer that does not take the lock.
  Conflict(detail: String)
  /// Contention: a deadlock, or a lock wait that timed out. The store
  /// wrote nothing. Roll the transaction back and run it again from the
  /// start; that is safe.
  Contended(detail: String)
  /// The store could not do it and the outcome is unknown: a lost
  /// connection, a timeout after the commit was sent. Roll back; before
  /// running it again, read the record to see whether it committed (every
  /// verb is safe to repeat on what it finds: `recommend_once` finds its
  /// occurrence, a verdict sent again on the same card stands).
  Unavailable(detail: String)
}

/// The longest a transaction waits for an occurrence's lock before the
/// store gives up with `Contended`: a whole number of milliseconds, at
/// least one, with this meaning in every adapter. Build it with
/// `lock_timeout`, so a wait that is never bounded, or that ends before
/// it starts, cannot be asked for.
pub opaque type LockTimeout {
  LockTimeout(milliseconds: Int)
}

/// Four seconds: below `pog`'s five-second connection checkout, so in
/// PostgreSQL a long wait ends as contention rather than as a lost
/// connection. Both integrations use it unless told otherwise.
pub const default_lock_timeout = LockTimeout(milliseconds: 4000)

/// A lock timeout of `milliseconds`; `Error(Nil)` when it is below one.
pub fn lock_timeout(
  milliseconds milliseconds: Int,
) -> Result(LockTimeout, Nil) {
  case milliseconds < 1 {
    True -> Error(Nil)
    False -> Ok(LockTimeout(milliseconds:))
  }
}

/// The lock timeout in milliseconds, at least one.
pub fn lock_timeout_milliseconds(timeout: LockTimeout) -> Int {
  timeout.milliseconds
}

/// A wake-up the store holds: deliver `decisions.wake` (or the point's
/// `decisions.waker`) for `occurrence` at `at`.
pub type Wake {
  Wake(point: String, occurrence: String, at: Timestamp)
}

/// A durable notice that an occurrence of `point` settled.
pub type Notice {
  Notice(point: String, occurrence: String)
}

/// Everything the desk needs from a store. Every function runs in the
/// caller's transaction `tx`.
pub type Port(tx) {
  Port(
    /// The occurrence's entries in sequence order, and a lock on its id
    /// for the rest of the transaction. **The lock is taken when no entry
    /// exists too**: a second transaction that loads the same id waits
    /// until the first ends, then sees what it stored. Empty when there is
    /// none.
    ///
    /// The core also loads ids that never hold entries, purely as locks:
    /// `decisions.happened` loads `decisions.subject_lock(point, subject)`
    /// (prefix `decisions.subject-lock:`) to serialise on a subject. Loading
    /// must not create a row, head or anything else `waiting` or an
    /// inspection could see; the lock alone must last until the
    /// transaction ends.
    load: fn(tx, Key) -> Result(List(Stored), StoreError),
    /// Append entries after the last one and replace the head. The first
    /// entry has `seq` 1 and each next one the next number. The store
    /// refuses with `Conflict` a sequence number it already holds, a gap,
    /// and a second `released` entry for one occurrence. Entries are never
    /// changed or removed.
    append: fn(tx, Key, Head, List(Stored)) -> Result(Nil, StoreError),
    /// The ids of a point's occurrences about a subject whose head status
    /// is `Pending`, `Recommended`, `Awaiting` or `Held` (`is_waiting`):
    /// records that have not begun, and occurrences nothing of which has
    /// been released. In ascending id order, so that
    /// every transaction locks several occurrences in one order. An adapter
    /// may leave out an occurrence it has set aside as poison (a record
    /// that no longer decodes), so that one bad record does not stop a
    /// supersession; the PostgreSQL adapter does.
    waiting: fn(tx, String, Subject) -> Result(List(String), StoreError),
    /// Replace every pending wake-up of a point's occurrence with one at
    /// each of these times. An empty list cancels them all. One whose time
    /// stays is left as it is, with its failures and its backoff. A wake-up
    /// the store already delivered is not affected.
    schedule: fn(tx, String, Key, List(Timestamp)) -> Result(Nil, StoreError),
    /// Admit a durable notice that a point's occurrence settled. The desk
    /// calls it once per occurrence.
    settled: fn(tx, String, Key) -> Result(Nil, StoreError),
    /// Mark this point of the transaction. `undo` takes back everything
    /// written since and leaves the transaction usable, also after a
    /// statement of it failed; `release` keeps what was written. The desk
    /// calls one of the two, once. Marks nest.
    savepoint: fn(tx) -> Result(Savepoint, StoreError),
    /// The wall clock at the moment of the call, at any resolution: the
    /// desk keeps whole milliseconds (rounded down), and every time it
    /// stores, schedules or puts on a head is a whole millisecond. It is
    /// not the start of the transaction: in PostgreSQL `clock_timestamp()`, not `now()`. The
    /// desk reads it after `load` has taken the lock, so a verb that waited
    /// for the lock is stamped with when it ran, and it never stores an
    /// entry earlier than the one before it. One process cannot check this
    /// clause honestly (a frozen clock looks the same), so
    /// `decisions/conformance` does not; the multi-process suites do.
    /// A store that cannot read its clock returns the error, as every other
    /// function does; it never stands in another clock's time.
    now: fn(tx) -> Result(Timestamp, StoreError),
    /// A new, unique occurrence id.
    new_id: fn(tx) -> String,
  )
}

/// What an adapter lets tests see of its store. `decisions/conformance`
/// and `decisions/testing` read through it; the desk never does.
pub type Inspection(tx) {
  Inspection(
    /// The ids of every record of a point, in any order.
    occurrences: fn(tx, String) -> Result(List(String), StoreError),
    /// The head of a record, `None` when there is none.
    head: fn(tx, Key) -> Result(Option(Head), StoreError),
    /// Every pending wake-up.
    wakes: fn(tx) -> Result(List(Wake), StoreError),
    /// Every settlement notice admitted, in the order admitted.
    notices: fn(tx) -> Result(List(Notice), StoreError),
  )
}

/// The error as one line of text.
pub fn describe(error: StoreError) -> String {
  case error {
    Conflict(detail:) -> "conflict: " <> detail
    Contended(detail:) -> "contention, nothing written: " <> detail
    Unavailable(detail:) -> "store unavailable: " <> detail
  }
}

/// A mark in a transaction (`Port.savepoint`).
pub type Savepoint {
  Savepoint(
    undo: fn() -> Result(Nil, StoreError),
    release: fn() -> Result(Nil, StoreError),
  )
}

/// Run `body` inside a savepoint. When it returns `Error`, or raises,
/// everything it wrote is undone and the transaction stays usable. The
/// outer `Result` is the savepoint's own failure.
pub fn atomically(
  port: Port(tx),
  tx: tx,
  body: fn(tx) -> Result(a, e),
) -> Result(Result(a, e), StoreError) {
  use mark <- result.try(port.savepoint(tx))
  let ran = rescue.on_raise(fn() { body(tx) }, mark.undo)
  case ran {
    Ok(_) -> mark.release()
    Error(_) -> mark.undo()
  }
  |> result.replace(ran)
}
