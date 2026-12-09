//// Decoders for the columns of `decisions_occurrences` that hold more
//// than one plain value, shared by the store and its queues.

import decisions/ending
import decisions/model
import decisions/store
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}

/// A nullable column of JSON text, decoded with `inner`.
pub fn json(inner: decode.Decoder(a)) -> decode.Decoder(Option(a)) {
  use text <- decode.then(decode.optional(decode.string))
  case text {
    None -> decode.success(None)
    Some(text) ->
      case json.parse(text, inner) {
        Ok(value) -> decode.success(Some(value))
        Error(_) -> decode.failure(None, "a JSON column")
      }
  }
}

fn refused() -> decode.Decoder(Option(store.Failures)) {
  decode.failure(None, "failed attempts with the last one's cause")
}

/// A head's failed attempts from its `attempts` column at `attempts` and
/// its `last_failure` column at `last`: none with no count and no cause,
/// and a count of at least one with its cause. Any other pair is refused.
pub fn failures(
  attempts attempts: Int,
  last last: Int,
) -> decode.Decoder(Option(store.Failures)) {
  use count <- decode.field(attempts, decode.int)
  use cause <- decode.field(last, json(model.cause_decoder()))
  case count, cause {
    0, None -> decode.success(None)
    count, Some(last) ->
      case store.failures(count:, last:) {
        Ok(failures) -> decode.success(Some(failures))
        Error(Nil) -> refused()
      }
    _, None -> refused()
  }
}

/// A head's status from its `status` column at `name` and its `ended`
/// column at `ended`: an expired status with its ending, any other
/// without one.
pub fn status(
  name name: Int,
  ended ended: Int,
) -> decode.Decoder(store.Status) {
  use name <- decode.field(name, decode.string)
  use ended <- decode.field(ended, json(ending.decoder()))
  case store.status_of(name, ended:) {
    Ok(status) -> decode.success(status)
    Error(Nil) -> decode.failure(store.Pending, "a head status with its ending")
  }
}
