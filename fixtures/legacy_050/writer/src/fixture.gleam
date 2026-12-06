//// The records one version wrote, as stored rows plus the head beside
//// them, in a JSON file the other version reads. Identical in hex_side
//// and proto_side: both versions share `store.Stored` and `store.Head`.

import decisions/store.{type Head, type Stored, Head, Stored}
import decisions/vocabulary.{Subject}
import gleam/dynamic/decode
import gleam/json
import gleam/option
import gleam/time/timestamp.{type Timestamp}

pub type Record {
  Record(name: String, id: String, head: Head, entries: List(Stored))
}

pub fn ms(at: Timestamp) -> Int {
  let #(seconds, nanos) = timestamp.to_unix_seconds_and_nanoseconds(at)
  seconds * 1000 + nanos / 1_000_000
}

pub fn from_ms(ms: Int) -> Timestamp {
  timestamp.from_unix_seconds_and_nanoseconds(
    ms / 1000,
    { ms % 1000 } * 1_000_000,
  )
}

pub fn encode(records: List(Record)) -> String {
  json.array(records, fn(record) {
    let head = record.head
    json.object([
      #("name", json.string(record.name)),
      #("id", json.string(record.id)),
      #(
        "head",
        json.object([
          #("point", json.string(head.point)),
          #("subject_kind", json.string(head.subject.kind)),
          #("subject_id", json.string(head.subject.id)),
          #("status", json.string(store.status_name(head.status))),
          #("awaiting", json.array(head.awaiting, json.string)),
          #("due_ms", json.nullable(option.map(head.due, ms), json.int)),
          #("arrived_ms", json.int(ms(head.arrived))),
          #("approved", json.array(head.approved, json.string)),
          #("may_not_decide", json.array(head.may_not_decide, json.string)),
          #("review_pending", json.bool(head.review_pending)),
        ]),
      ),
      #(
        "entries",
        json.array(record.entries, fn(stored) {
          json.object([
            #("seq", json.int(stored.seq)),
            #("at_ms", json.int(ms(stored.at))),
            #("kind", json.string(stored.kind)),
            #("event", json.string(stored.event)),
          ])
        }),
      ),
    ])
  })
  |> json.to_string
}

pub fn decode(text: String) -> Result(List(Record), json.DecodeError) {
  let head = {
    use point <- decode.field("point", decode.string)
    use kind <- decode.field("subject_kind", decode.string)
    use id <- decode.field("subject_id", decode.string)
    use status <- decode.field("status", decode.string)
    use awaiting <- decode.field("awaiting", decode.list(decode.string))
    use due <- decode.field("due_ms", decode.optional(decode.int))
    use arrived <- decode.field("arrived_ms", decode.int)
    use approved <- decode.field("approved", decode.list(decode.string))
    use may_not <- decode.field("may_not_decide", decode.list(decode.string))
    use review <- decode.field("review_pending", decode.bool)
    let assert Ok(status) = store.parse_status(status)
    decode.success(Head(
      point:,
      subject: Subject(kind:, id:),
      status:,
      awaiting:,
      due: option.map(due, from_ms),
      arrived: from_ms(arrived),
      approved:,
      may_not_decide: may_not,
      review_pending: review,
    ))
  }
  let stored = {
    use seq <- decode.field("seq", decode.int)
    use at <- decode.field("at_ms", decode.int)
    use kind <- decode.field("kind", decode.string)
    use event <- decode.field("event", decode.string)
    decode.success(Stored(seq:, at: from_ms(at), kind:, event:))
  }
  json.parse(
    text,
    decode.list({
      use name <- decode.field("name", decode.string)
      use id <- decode.field("id", decode.string)
      use head <- decode.field("head", head)
      use entries <- decode.field("entries", decode.list(stored))
      decode.success(Record(name:, id:, head:, entries:))
    }),
  )
}
