//// Several actions from one recommendation. A model reads an expense
//// report and proposes one payment per line. Each line is an occurrence
//// of its own, judged and released on its own, and all of them belong to
//// one bundle, whose composition, the list of lines, is an occurrence too.
//// A person who sees a line the model missed adds it, and closing the
//// report is their verdict on the list: an approval when nothing was
//// added, a correction when something was. What follows pays the report
//// out once, when the list and every line have settled.

// snips-start: bundle
import decisions
import decisions/memory.{type Memory, type Tx}
import decisions/occurrence
import decisions/policy.{AnyoneHolding, Never, Proceed}
import decisions/vocabulary.{
  Approve, Manifest, ModelCall, Reason, Recommendation, Reject, RuleFired,
  Subject, Trigger,
}
import decisions/wire
import decisions_usage/clinic
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result

fn tool(table: String) -> decisions.Gated(String, Tx) {
  decisions.Gated(
    name: table,
    guard: fn(_, _) { Ok([]) },
    execute: fn(tx, released) {
      memory.put(
        tx,
        table <> ":" <> decisions.occurrence_of(released),
        decisions.output(released),
      )
      Ok(Nil)
    },
  )
}

/// Each line asks finance.
pub fn lines() -> decisions.Desk(String, Tx) {
  decisions.desk(
    decisions.point("expense.line", wire.text()),
    drives: fn(_) { tool("approved") },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("finance"))))
    },
    over: memory.port(),
  )
}

/// The list of a report's lines. Finance closes it.
pub fn reports() -> decisions.Desk(decisions.Composition, Tx) {
  decisions.desk(
    decisions.composition_point("expense.report"),
    drives: fn(_) {
      decisions.Gated(
        name: "reports",
        guard: fn(_, _) { Ok([]) },
        execute: fn(_, _) { Ok(Nil) },
      )
    },
    under: fn(_) {
      Ok(clinic.well_formed(policy.new(1, [], AnyoneHolding("finance"))))
    },
    over: memory.port(),
  )
}

/// The payout of a whole report proceeds on its own.
pub fn payouts() -> decisions.Desk(String, Tx) {
  decisions.desk(
    decisions.point("expense.payout", wire.text()),
    drives: fn(_) { tool("paid") },
    under: fn(_) {
      Ok(
        clinic.well_formed(policy.new(
          1,
          [policy.When(policy.Always, Proceed(Never, None))],
          AnyoneHolding("finance"),
        )),
      )
    },
    over: memory.port(),
  )
}

fn proposal(report: String, output: String) -> decisions.Proposal(String) {
  decisions.proposal(
    trigger: Trigger(kind: "expense_report", id: report),
    about: Subject(kind: "employee", id: "ana"),
    context: Manifest(refs: [], renderer: "expense-1"),
    recommending: Recommendation(
      output:,
      by: ModelCall(configuration: "expense-reader", version: "3"),
      explanation: RuleFired("one line, one payment"),
      signals: [],
      reads: [],
    ),
  )
}

/// The model's answer for a report: its list of lines and one occurrence
/// per line, admitted as one bundle in one transaction.
pub fn admit(
  store: Memory,
  report: String,
  amounts: List(String),
) -> Result(List(String), decisions.Refusal) {
  memory.transaction(store, decisions.recommend_bundle(
    lines(),
    _,
    bundle: report,
    composed_at: reports(),
    items: list.index_map(amounts, fn(amount, n) {
      // An item names a member within its bundle and holds no slash.
      let assert Ok(line) =
        vocabulary.item(name: "line-" <> int.to_string(n + 1))
      #(line, proposal(report, amount))
    }),
  ))
  |> result.map(list.map(_, fn(line) { line.id }))
}

/// A person adds a line the model missed, on the report's card. The line
/// is theirs: someone else in finance approves it.
pub fn add(
  tx: Tx,
  report: String,
  by validator: vocabulary.Validator,
  line name: String,
  amount amount: String,
) -> Result(String, decisions.Refusal) {
  use card <- result.try(
    decisions.open(
      reports(),
      tx,
      occurrence: decisions.composition_key(report),
      by: validator,
      latest: fn(ref) { ref.revision },
    ),
  )
  let assert Ok(line) = vocabulary.item(name:)
  decisions.add_member(
    lines(),
    tx,
    to: card,
    composed_at: reports(),
    item: line,
    output: amount,
    signals: [],
  )
  |> result.map(fn(added) { added.id })
}

/// Close the report: the person's verdict on its list of lines.
pub fn close(
  tx: Tx,
  report: String,
  by validator: vocabulary.Validator,
) -> Result(List(String), decisions.Refusal) {
  use card <- result.try(
    decisions.open(
      reports(),
      tx,
      occurrence: decisions.composition_key(report),
      by: validator,
      latest: fn(ref) { ref.revision },
    ),
  )
  use closed <- result.map(decisions.close_bundle(reports(), tx, card))
  occurrence.standing(closed).0
  |> decisions.composition_items
  |> list.map(vocabulary.item_name)
}

/// What the report became against what the model proposed: one change
/// per line, saying whether the model proposed it or a person added it,
/// and whether it was kept, corrected, removed or is still open.
pub fn changes(
  tx: Tx,
  report: String,
) -> Result(
  List(#(String, decisions.Origin, decisions.Outcome)),
  decisions.Refusal,
) {
  use changes <- result.map(decisions.diff(
    lines(),
    tx,
    bundle: report,
    composed_at: reports(),
  ))
  list.map(changes, fn(change) {
    #(vocabulary.item_name(change.item), change.origin, change.outcome)
  })
}

/// What follows the line point and the report point, handed each settled
/// line or report: once the bundle is complete, recommend the payout
/// under a key derived from the bundle, so a second follower that sees it
/// complete adds nothing.
pub fn settled(tx: Tx, report: String) -> Result(Nil, decisions.Refusal) {
  use found <- result.try(decisions.members(lines(), tx, bundle: report))
  case decisions.is_complete(found) {
    False -> Ok(Nil)
    True ->
      decisions.recommend_once(
        payouts(),
        tx,
        key: "payout:" <> report,
        proposal: proposal(report, "pay " <> report),
      )
      |> result.replace(Nil)
  }
}

// snips-end: bundle

/// The whole topic: three lines, the second rejected, and a fourth the
/// model missed, added by Bia and approved by Caio. Every line settles
/// before the report is closed, so it is paid only once Bia closes it,
/// with the fourth line listed after the model's three.
pub fn run() -> #(
  Bool,
  Bool,
  List(String),
  List(String),
  List(#(String, decisions.Origin, decisions.Outcome)),
) {
  let store = memory.new()
  let bia = vocabulary.Validator(subject: "bia", holds: ["finance"])
  let caio = vocabulary.Validator(subject: "caio", holds: ["finance"])
  let assert Ok(ids) = admit(store, "report-7", ["30.00", "1200.00", "80.00"])
  // A runtime hands each settlement to the follower in a transaction of
  // its own, after the verdict committed.
  let follow = fn() {
    let assert Ok(Nil) = memory.transaction(store, settled(_, "report-7"))
    Nil
  }
  let decide = fn(id, by, verdict) {
    let assert Ok(_) =
      memory.transaction(store, fn(tx) {
        use card <- result.try(
          decisions.open(lines(), tx, occurrence: id, by:, latest: fn(ref) {
            ref.revision
          }),
        )
        decisions.decide(lines(), tx, card, verdict)
      })
    follow()
  }
  let assert [first, second, third] = ids
  decide(first, bia, Approve)
  decide(second, bia, Reject(Reason("over_limit", None)))
  decide(third, bia, Approve)
  let assert Ok(fourth) =
    memory.transaction(store, add(
      _,
      "report-7",
      by: bia,
      line: "line-4",
      amount: "12.50",
    ))
  decide(fourth, caio, Approve)
  let paid_before =
    memory.transaction(store, memory.get(_, "paid:payout:report-7"))
    == Ok("pay report-7")
  let assert Ok(listed) =
    memory.transaction(store, close(_, "report-7", by: bia))
  follow()
  let paid_after =
    memory.transaction(store, memory.get(_, "paid:payout:report-7"))
    == Ok("pay report-7")
  let approved =
    list.filter_map(list.append(ids, [fourth]), fn(id) {
      memory.transaction(store, memory.get(_, "approved:" <> id))
    })
  let assert Ok(changed) = memory.transaction(store, changes(_, "report-7"))
  #(paid_before, paid_after, approved, listed, changed)
}
