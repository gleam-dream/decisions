//// Typed fact keys. A fact's name and type are declared once, as a key.
////
//// A point declares the facts a policy may read with the key
//// (`decisions.fact` and `decisions.signal`), a policy written in Gleam
//// builds its conditions with the same key (`decisions/policy.below` and
//// the others), and a model reports its signals with `set`. A misspelt
//// name, or a number rule on a text fact, then does not compile. A policy
//// that arrives as stored data is checked against the point's declared
//// keys by `decisions.publishable`.
////
//// ```gleam
//// import decisions/fact
////
//// pub fn amount() -> fact.Key(Float) {
////   fact.number("amount")
//// }
////
//// let signals = [fact.set(amount(), 80.0)]
//// ```
////
//// Target-independent: builds for Erlang and JavaScript.

import decisions/vocabulary.{type Fact, type Facts, Flag, Number, Text}
import gleam/list

/// A named fact of type `a`. Build one with `number`, `text` or `flag`.
pub opaque type Key(a) {
  Key(
    name: String,
    kind: Kind,
    wrap: fn(a) -> Fact,
    unwrap: fn(Fact) -> Result(a, Nil),
  )
}

/// The type of a fact, as a stored policy and the publish check see it.
pub type Kind {
  NumberFact
  TextFact
  FlagFact
}

/// A key for a number, such as an amount or a score.
pub fn number(name: String) -> Key(Float) {
  Key(name:, kind: NumberFact, wrap: Number, unwrap: fn(fact) {
    case fact {
      Number(value) -> Ok(value)
      _ -> Error(Nil)
    }
  })
}

/// A key for a text, such as an environment or a category.
pub fn text(name: String) -> Key(String) {
  Key(name:, kind: TextFact, wrap: Text, unwrap: fn(fact) {
    case fact {
      Text(value) -> Ok(value)
      _ -> Error(Nil)
    }
  })
}

/// A key for a yes or no.
pub fn flag(name: String) -> Key(Bool) {
  Key(name:, kind: FlagFact, wrap: Flag, unwrap: fn(fact) {
    case fact {
      Flag(value) -> Ok(value)
      _ -> Error(Nil)
    }
  })
}

/// The fact the library supplies to every policy: whole minutes since the
/// recommendation. A rule that reads it makes a policy change its answer as
/// an occurrence waits, which is how escalation and "proceed if nobody
/// objects within the hour" are written. A point never declares it.
pub fn waited_minutes() -> Key(Float) {
  number("waited_minutes")
}

/// On a bundle point, the number of items that still need a person: the
/// item policy left them to the operators and nobody has judged them
/// (ADR 0078). The library declares it, with the six counts below, on
/// every bundle point and counts it from the record; a policy reads it as
/// any number fact, and a bundle whose count is above zero never proceeds.
pub fn pending() -> Key(Float) {
  number("pending")
}

/// On a bundle point, the items the item policy pre-approved and nobody
/// has judged since.
pub fn pre_approved() -> Key(Float) {
  number("pre_approved")
}

/// On a bundle point, the items a person judged and kept.
pub fn approved_by_person() -> Key(Float) {
  number("approved_by_person")
}

/// On a bundle point, the items the item policy pre-denied and nobody has
/// judged since.
pub fn pre_denied() -> Key(Float) {
  number("pre_denied")
}

/// On a bundle point, the items a person judged and left out.
pub fn denied_by_person() -> Key(Float) {
  number("denied_by_person")
}

/// On a bundle point, the items handed to a delegate point, ever.
pub fn handed_over() -> Key(Float) {
  number("handed_over")
}

/// On a bundle point, the items whose person judgment overrides the item
/// policy's pre-judgment: a pre-approved item left out, a pre-denied item
/// kept.
pub fn overridden() -> Key(Float) {
  number("overridden")
}

/// The names of the seven judgment counts a bundle point declares, in the
/// order above. An application fact of one of these names on a bundle
/// point is refused by `decisions.publishable`.
pub fn judgment_counts() -> List(String) {
  [
    pending(),
    pre_approved(),
    approved_by_person(),
    pre_denied(),
    denied_by_person(),
    handed_over(),
    overridden(),
  ]
  |> list.map(name)
}

/// The key's name.
pub fn name(key: Key(a)) -> String {
  key.name
}

/// The key's type.
pub fn kind(key: Key(a)) -> Kind {
  key.kind
}

/// The type of a fact value.
pub fn kind_of(fact: Fact) -> Kind {
  case fact {
    Number(_) -> NumberFact
    Text(_) -> TextFact
    Flag(_) -> FlagFact
  }
}

/// One named fact, for a model's signals or a consulted point's answer.
pub fn set(key: Key(a), value: a) -> #(String, Fact) {
  #(key.name, key.wrap(value))
}

/// The fact value as stored, for building a condition over it.
pub fn wrap(key: Key(a), value: a) -> Fact {
  key.wrap(value)
}

/// The value of this key among `facts`. `Error(Nil)` when it is absent or
/// has another type.
pub fn get(facts: Facts, key: Key(a)) -> Result(a, Nil) {
  case list.key_find(facts, key.name) {
    Ok(found) -> key.unwrap(found)
    Error(Nil) -> Error(Nil)
  }
}
