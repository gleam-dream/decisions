//// Reads a member that holds a value of the same kind as the object around
//// it, such as the condition inside a `not`.
////
//// Target-independent: builds for Erlang and JavaScript.

import gleam/dynamic/decode.{type Decoder}

/// `decode.field` for a member whose decoder is the one now running. When a
/// member is missing, `decode.field` runs its decoder on the object around it
/// to get a placeholder. That object is of the same kind and lacks the same
/// member, so the decoder would start again without end. This asks for the
/// member first, and uses `placeholder` when it is missing.
pub fn field(
  named name: String,
  of decoder: Decoder(inner),
  or placeholder: inner,
  next next: fn(inner) -> Decoder(outer),
) -> Decoder(outer) {
  use _ <- decode.field(name, decode.dynamic)
  decode.optional_field(name, placeholder, decoder, next)
}
