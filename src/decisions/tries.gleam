//// How many tries an expectation allows (ADR 0100): at least one. The
//// failure of the last ends the expectation `GaveUp`. An expectation, its
//// stored `expected` entry and a record that has not begun all hold a
//// `Tries`, so none holds fewer than one.

/// How many tries an expectation allows: at least one. `decisions.tries`
/// is the only public constructor.
pub opaque type Tries {
  Tries(count: Int)
}

/// Why `new` refused a count.
pub type TriesError {
  /// An expectation needs at least one try.
  TooFewTries(tries: Int)
}

/// `count` tries, refused `TooFewTries` below one. Not part of the API:
/// `decisions.tries` is the constructor.
@internal
pub fn new(count: Int) -> Result(Tries, TriesError) {
  case count >= 1 {
    True -> Ok(Tries(count))
    False -> Error(TooFewTries(count))
  }
}

/// One try: a hand-over's, whose delegate fails nothing. Not part of the
/// API.
@internal
pub const one = Tries(1)

/// How many tries there are.
pub fn count(tries: Tries) -> Int {
  tries.count
}

/// Whether the try numbered `number` is the last, or past it. Not part of
/// the API: the rule table decides what the last try's failure does.
@internal
pub fn is_last(tries: Tries, number: Int) -> Bool {
  number >= tries.count
}

/// More tries than any scenario of the shipped harnesses fails: the
/// conformance suite and the OTP stress and scale runs. Not part of the
/// API.
@internal
pub const plenty = Tries(1000)
