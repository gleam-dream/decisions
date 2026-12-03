//// The item policy of a bundle point: a versioned value that pre-judges
//// each command of a bundle from facts of that one command, before any
//// person looks at the list (ADR 0078). It shares the condition language
//// of `decisions/policy`, and its answers are only what an item can mean,
//// so an eligibility, a sample, a hold or a later step cannot be written.
////
//// ```gleam
//// import decisions/fact
//// import decisions/item_policy.{HandTo, NeedsOperator, PreApprove, When}
//// import decisions/policy
////
//// let kind = fact.text("kind")
//// let amount = fact.number("amount")
//// let assert Ok(items) =
////   item_policy.new(
////     version: 1,
////     rules: [
////       When(policy.is(kind, "reply"), PreApprove),
////       When(
////         policy.All([policy.is(kind, "invoice"), policy.at_least(amount, 1000.0)]),
////         HandTo("invoice-review"),
////       ),
////     ],
////     otherwise: NeedsOperator,
////   )
//// ```
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/fact.{type Kind}
import decisions/policy.{type Condition, type Fault}
import decisions/vocabulary.{type Facts, type Reason, type Recommender, Reason}
import decisions/wire
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None}
import gleam/string

/// An item policy: its version, its rules read in order, and the answer
/// when no rule holds. Build it with `new`.
pub opaque type ItemPolicy {
  ItemPolicy(version: Int, rules: List(Rule), otherwise: Answer)
}

/// When `condition` holds for a command's facts, the command is
/// pre-judged `then`.
pub type Rule {
  When(condition: Condition, then: Answer)
}

/// What the item policy says about one command.
pub type Answer {
  /// It may be released without a person.
  PreApprove
  /// It is left out of the release unless a person keeps it, with a
  /// reason.
  PreDeny(reason: Reason)
  /// A person on the bundle judges it.
  NeedsOperator
  /// It is handed at once to the delegate point named `point`, where
  /// someone judges it alone.
  HandTo(point: String)
}

/// Why `new` refuses an item policy.
pub type Malformed {
  /// A `PreDeny` whose reason has an empty category.
  DenyWithoutReason
  /// A `HandTo` that names no point.
  HandToNobody
}

/// An item policy, or every reason it cannot be used.
pub fn new(
  version version: Int,
  rules rules: List(Rule),
  otherwise otherwise: Answer,
) -> Result(ItemPolicy, List(Malformed)) {
  let faults =
    list.flat_map(
      [otherwise, ..list.map(rules, fn(rule) { rule.then })],
      fn(answer) {
        case answer {
          PreDeny(reason:) ->
            case string.trim(reason.category) {
              "" -> [DenyWithoutReason]
              _ -> []
            }
          HandTo(point:) ->
            case string.trim(point) {
              "" -> [HandToNobody]
              _ -> []
            }
          PreApprove | NeedsOperator -> []
        }
      },
    )
    |> list.unique
  case faults {
    [] -> Ok(ItemPolicy(version:, rules:, otherwise:))
    faults -> Error(faults)
  }
}

/// The version, recorded beside every pre-judgment it gave.
pub fn version(policy: ItemPolicy) -> Int {
  policy.version
}

/// The rules, in the order they are read.
pub fn rules(policy: ItemPolicy) -> List(Rule) {
  policy.rules
}

/// The answer when no rule holds.
pub fn otherwise(policy: ItemPolicy) -> Answer {
  policy.otherwise
}

/// The pre-judgment of one command, from its facts. The rules are read in
/// order and the first whose condition holds decides; a condition that
/// cannot be told (a fact absent or of another type) stops the reading
/// and answers `NeedsOperator`, so what is unknown is never pre-approved.
pub fn evaluate(policy: ItemPolicy, by: Recommender, facts: Facts) -> Answer {
  do_evaluate(policy.rules, policy.otherwise, by, facts)
}

fn do_evaluate(
  rules: List(Rule),
  otherwise: Answer,
  by: Recommender,
  facts: Facts,
) -> Answer {
  case rules {
    [] -> otherwise
    [rule, ..rest] ->
      case policy.condition_holds(rule.condition, by, facts) {
        option.Some(True) -> rule.then
        option.Some(False) -> do_evaluate(rest, otherwise, by, facts)
        None -> NeedsOperator
      }
  }
}

/// Every fact the item policy reads, each once.
pub fn reads(policy: ItemPolicy) -> List(String) {
  list.flat_map(policy.rules, fn(rule) {
    policy.condition_reads(rule.condition)
  })
  |> list.unique
}

/// Refuse an item policy that reads a fact not in `declared` (the point's
/// item facts) or compares one as the wrong type, or that hands a command
/// to a point not in `delegates` (the points the bundle point declares
/// with `decisions.hands_to`).
pub fn check(
  policy: ItemPolicy,
  declared declared: List(#(String, Kind)),
  delegates declared_delegates: List(String),
) -> Result(Nil, List(Fault)) {
  let undeclared =
    list.filter(delegates(policy), fn(point) {
      !list.contains(declared_delegates, point)
    })
    |> list.map(policy.UndeclaredDelegate)
  let conditions =
    policy.check_conditions(
      list.map(policy.rules, fn(rule) { rule.condition }),
      declared:,
    )
  case conditions, undeclared {
    Ok(Nil), [] -> Ok(Nil)
    Ok(Nil), _ -> Error(undeclared)
    Error(faults), _ -> Error(list.append(faults, undeclared))
  }
}

/// Every delegate point the item policy may hand a command to.
pub fn delegates(policy: ItemPolicy) -> List(String) {
  [policy.otherwise, ..list.map(policy.rules, fn(rule) { rule.then })]
  |> list.filter_map(fn(answer) {
    case answer {
      HandTo(point:) -> Ok(point)
      _ -> Error(Nil)
    }
  })
  |> list.unique
}

/// Why `new` refused, as one line of text, for an operator.
pub fn describe_malformed(malformed: Malformed) -> String {
  case malformed {
    DenyWithoutReason -> "pre-denies with no reason category"
    HandToNobody -> "hands a command to no point"
  }
}

// -- As data --------------------------------------------------------------------

/// The item policy as JSON.
pub fn to_json(policy: ItemPolicy) -> Json {
  json.object([
    #("version", json.int(policy.version)),
    #(
      "rules",
      json.array(policy.rules, fn(rule) {
        json.object([
          #("when", policy.condition_to_json(rule.condition)),
          #("then", answer_to_json(rule.then)),
        ])
      }),
    ),
    #("otherwise", answer_to_json(policy.otherwise)),
  ])
}

/// Decodes an item policy written by `to_json`. One `new` refuses does not
/// decode.
pub fn decoder() -> Decoder(ItemPolicy) {
  use version <- decode.field("version", decode.int)
  use rules <- decode.field(
    "rules",
    decode.list({
      use condition <- decode.field("when", policy.condition_decoder())
      use then <- decode.field("then", answer_decoder())
      decode.success(When(condition:, then:))
    }),
  )
  use otherwise <- decode.field("otherwise", answer_decoder())
  case new(version:, rules:, otherwise:) {
    Ok(made) -> decode.success(made)
    Error(_) ->
      decode.failure(
        ItemPolicy(version:, rules: [], otherwise: NeedsOperator),
        "ItemPolicy",
      )
  }
}

/// An answer as JSON.
pub fn answer_to_json(answer: Answer) -> Json {
  case answer {
    PreApprove -> wire.tagged("pre_approve", [])
    PreDeny(reason:) ->
      wire.tagged("pre_deny", [
        #("category", json.string(reason.category)),
        #("note", json.nullable(reason.note, json.string)),
      ])
    NeedsOperator -> wire.tagged("needs_operator", [])
    HandTo(point:) -> wire.tagged("hand_to", [#("point", json.string(point))])
  }
}

/// Decodes an answer written by `answer_to_json`.
pub fn answer_decoder() -> Decoder(Answer) {
  use tag <- decode.field("t", decode.string)
  case tag {
    "pre_approve" -> decode.success(PreApprove)
    "pre_deny" -> {
      use category <- decode.field("category", decode.string)
      use note <- decode.optional_field(
        "note",
        None,
        decode.optional(decode.string),
      )
      decode.success(PreDeny(Reason(category:, note:)))
    }
    "needs_operator" -> decode.success(NeedsOperator)
    "hand_to" -> {
      use point <- decode.field("point", decode.string)
      decode.success(HandTo(point:))
    }
    _ -> decode.failure(NeedsOperator, "Answer")
  }
}
