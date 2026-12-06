//// What a Fabric agent run's model received, as `decisions` reads it.
////
//// An application whose recommender is a Fabric agent derives the reads of
//// its recommendation from the finished run's record, keeps their content
//// as evidence in the same step that builds the recommendation, and names
//// the run in the explanation:
////
//// ```gleam
//// import decisions_fabric
////
//// let reads = [decisions_fabric.read(order_definition())]
//// // Refused while the run may still read.
//// use received <- result.try(decisions_fabric.received(snapshot, reads:))
//// // In the transaction that admits the run, which keeps the evidence:
//// case decisions_fabric.recommendation(received, output:, by:, signals:,
////   keeping: evidence, in: tx) {
////   Ok(Recommend(recommendation)) ->
////     decisions.settle(desk, tx, attempt:, with: decisions.Recommend(..))
////   Ok(RecordFailure(failure)) ->
////     decisions.settle(desk, tx, attempt:, with: decisions.GaveUp(failure))
////   Error(store) -> Error(store)
//// }
//// ```
////
//// `output` decodes the point's output from how the run ended (its answer
//// or its handed-over call), or gives the cause the application chose for
//// a run that has none.
////
//// A read is a call of a tool the application lists with `read` whose
//// result reached the model, with its content as recorded: `Succeeded`,
//// whatever the tool's output codec reads today, or `Reconciled` unless
//// it is Fabric's form for a reconciled failure or an unconfirmed note
//// (Fabric places a reconciliation's content in the transcript; a
//// reconciled failure or note is not a read, as a failed call is not),
//// once a model attempt was started with it. A result of the run's last batch that the
//// run ended before sending (cancelled, failed, handed over on an
//// approval) never reached a model, and is not a read. A call that failed,
//// was denied, rejected, withdrawn or handed over is not a read, and a
//// delegation to a sub-agent never is: a sub-agent's run is a run of its
//// own, and its reads are not this run's. Tool results seeded into the
//// run's starting transcript (`fabric.start_with_input`) are not actions,
//// so they are never reads: what a run starts from belongs in the
//// recommendation's context (`vocabulary.Manifest`).
////
//// Each read is named as `decisions` names a read
//// (`decisions/model.reference`): the tool's name, the call's arguments
//// as Fabric compares them, and the digest of the result's text. So two
//// spellings of one question are one read, and a call Fabric answered
//// from an earlier one (`run.ActionRecord.recalled_from`) is that read
//// again. Fabric guarantees one content per read for a tool bound with
//// `tool.read` in a run that only Fabric 0.8 or later touched; where the
//// record still holds two contents for one read, the run's failure is
//// `decisions/model.Contradicted`, and nothing is dropped or renamed.

import decisions/model.{
  type Cause, type Evidence, type Failure, type Sources, Failure,
}
import decisions/vocabulary.{
  type Explanation, type Facts, type Reads, type Recommendation,
  type Recommender, type Ref, Recommendation, RunAction, RunAnswer,
}
import fabric/run.{type Snapshot}
import fabric/tool
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import json/blueprint/codec
import json/blueprint/value.{type Value}

/// A tool whose calls are reads: its name, how the run compares its
/// arguments, and how a replay checks that a recorded content is an output
/// the tool returns today. Build it with `read`.
pub opaque type Read {
  Read(
    name: String,
    question: fn(String) -> Result(String, Nil),
    decodes: fn(String) -> Result(Nil, String),
  )
}

/// The tool `definition` defines, as a read. Its calls are compared as
/// Fabric compares the calls of a tool bound with `tool.read`: the
/// arguments decoded with the definition's input codec and encoded again,
/// with every object's keys sorted, so the order of keys and the spacing
/// do not matter. That text is the read's argument.
///
/// List the tools bound with `tool.read`. A tool bound otherwise can be
/// listed too; its calls are not recalled by Fabric, so a run that read
/// one question twice while the source changed fails with `Contradicted`.
pub fn read(definition: tool.Definition(input, output)) -> Read {
  let input = tool.input_codec(definition)
  let output = tool.output_codec(definition)
  Read(
    name: tool.name(definition),
    question: fn(arguments) {
      codec.decode_json(input, arguments)
      |> result.replace_error(Nil)
      |> result.try(canonical_text(input, _))
    },
    decodes: fn(content) {
      codec.decode_json(output, content)
      |> result.replace(Nil)
      |> result.map_error(codec.describe_decode_error)
    },
  )
}

/// The tool `definition` defines, bound with `tool.read` to answer from
/// `sources` (`decisions/model.Sources`) instead of the world: a call asks
/// `sources.read` with the tool's name and the call's arguments as `read`
/// names them, and returns the content decoded with the output codec. Give
/// a candidate agent its read tools this way, over
/// `model.recorded(context: learning.context(example), reads:
/// learning.reads(example))`, and it receives what the recorded agent
/// received, from the record alone. A read the sources do not answer is a
/// failure the model sees, with the cause described.
pub fn answered(
  definition: tool.Definition(input, output),
  by sources: Sources,
) -> tool.Tool(context) {
  let name = tool.name(definition)
  let input = tool.input_codec(definition)
  let output = tool.output_codec(definition)
  tool.read(definition, fn(_context, _call, value) {
    use argument <- result.try(
      canonical_text(input, value)
      |> result.replace_error("the arguments do not encode"),
    )
    use content <- result.try(
      sources.read(name, argument)
      |> result.map_error(fn(failure: Failure) { model.describe(failure.cause) }),
    )
    codec.decode_json(output, content)
    |> result.map_error(codec.describe_decode_error)
  })
}

/// The argument a read of the tool `definition` defines, asked `input`,
/// is named by: `input` encoded with the input codec, every object's keys
/// sorted, as text. This is the `Ref.id` the record gives that read, so an
/// application that needs one read, such as the order it is deciding on,
/// finds it by this text and never builds it itself. `Error(Nil)` when the
/// input codec does not encode `input`.
pub fn argument(
  definition: tool.Definition(input, output),
  input: input,
) -> Result(String, Nil) {
  canonical_text(tool.input_codec(definition), input)
}

fn canonical_text(
  input: codec.Codec(input),
  value: input,
) -> Result(String, Nil) {
  codec.encode(input, value)
  |> result.replace_error(Nil)
  |> result.map(fn(encoded) { value.to_string(canonical(encoded)) })
}

/// `item` with the members of every object sorted by key, as Fabric makes
/// a read's arguments canonical before it compares them.
fn canonical(item: Value) -> Value {
  case item {
    value.Object(members) ->
      members
      |> list.map(fn(member) { #(member.0, canonical(member.1)) })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> value.Object
    value.Array(items) -> value.Array(list.map(items, canonical))
    other -> other
  }
}

/// What one finished run's model received from its reads, each with the
/// content it received, and how the run ended. Only `received` builds one,
/// from a run that finished.
pub opaque type Received(answer) {
  Received(
    ended: run.Outcome(answer),
    /// The reads with their contents, or the failure of a run whose record
    /// gives one read two contents.
    reads: Result(#(Reads, List(#(Ref, String))), Failure),
    /// Every question a listed tool's body was asked, as a name and an
    /// argument, received or not: what a replay must find on the record.
    asked: List(#(Read, String)),
    explanation: Explanation,
  )
}

/// Why `received` takes nothing from a run.
pub type Refusal {
  /// The run is working, unattended or suspended: it may still read, so
  /// what its model received is not known yet.
  NotFinished
  /// Two of the listed reads are tools named `name`: no call of that tool
  /// could say which of them it was.
  ListedTwice(name: String)
}

/// What the finished run's model received: each call of a listed tool
/// whose result reached the model, `Succeeded` or `Reconciled`, named
/// `model.reference(name: tool, argument:, content: result)`, once, in the
/// order first received.
///
/// A run that has not finished is refused with `NotFinished`. When the
/// record gives one read two contents (a tool not bound with `tool.read`, a
/// run a Fabric 0.7 node touched, or a reconciliation followed by a fresh
/// result) the run's failure is `Contradicted(read, argument)`, with no
/// reads, as a run that fails so does in `decisions/model`, and
/// `recommendation` returns it.
///
/// Its explanation names this run, whose reads these are: `RunAction`
/// naming the handed-over action when the run ended `HandedOver`, or, when
/// a sub-agent handed its call over, this run's delegation to it (the
/// sub-agent's call is in the outcome); `RunAnswer` otherwise.
///
/// List each tool once: two reads with one tool name are refused with
/// `ListedTwice`. A call whose arguments the definition no longer decodes,
/// after a change to its input codec, keeps its arguments as sent, so two
/// spellings of one question are then two reads, and a contradiction
/// between them is not seen; Fabric does not recall across them either.
pub fn received(
  snapshot: Snapshot(answer),
  reads tools: List(Read),
) -> Result(Received(answer), Refusal) {
  use Nil <- result.try(once_each(tools, []))
  use ended <- result.map(case snapshot.status {
    run.Finished(ended) -> Ok(ended)
    run.Working | run.Unattended | run.Suspended(..) -> Error(NotFinished)
  })
  let asked =
    list.filter_map(snapshot.actions, fn(action) {
      use tool <- result.try(
        list.find(tools, fn(tool) { tool.name == action.call.name }),
      )
      use <- bool.guard(!body_asked(action), Error(Nil))
      Ok(#(tool, argument_of(tool, action)))
    })
    |> list.unique
  let contents =
    list.filter_map(snapshot.actions, fn(action) {
      use tool <- result.try(
        list.find(tools, fn(tool) { tool.name == action.call.name }),
      )
      use content <- result.try(reached(snapshot, action))
      let argument = argument_of(tool, action)
      Ok(#(model.reference(name: tool.name, argument:, content:), content))
    })
    |> list.unique
  let reads =
    vocabulary.reads(list.map(contents, fn(pair) { pair.0 }))
    |> result.map(fn(reads) { #(reads, contents) })
    |> result.map_error(fn(two) {
      model.failure(model.Contradicted(read: two.name, argument: two.argument))
    })
  Received(ended:, reads:, asked:, explanation: explanation(snapshot))
}

/// The call's arguments as `read` names them, or as sent when the
/// definition no longer decodes them.
fn argument_of(tool: Read, action: run.ActionRecord) -> String {
  tool.question(action.call.arguments_json)
  |> result.unwrap(action.call.arguments_json)
}

/// Whether the tool's body was asked the call's question: it ran, or the
/// call took the result of a body that ran. A delegation is no read.
fn body_asked(action: run.ActionRecord) -> Bool {
  case action.child, action.state {
    Some(_), _ -> False
    None, run.Running
    | None, run.Succeeded(_)
    | None, run.ToolFailed(_)
    | None, run.Uncertain(_)
    | None, run.Reconciled(_)
    | None, run.Faulted(_)
    -> True
    None, _ -> False
  }
}

/// The result of `action` that reached the run's model, as recorded. A
/// `Succeeded` result is always one: what the model received is a read,
/// whatever the tool's output codec reads today. A reconciliation is one
/// unless it is Fabric's form for a reconciled failure, `{"error":
/// message}` (`tool.reconciliation(definition, Error(..))`), or for an
/// unconfirmed note, `{"unconfirmed": note}`
/// (`tool.unconfirmed_reconciliation`): those say there was no answer, as
/// a failed call does. The forms are Fabric's own, not the tool's codec,
/// so a reconciliation recorded before a change to the output codec stays
/// a read.
///
/// Fabric puts a turn's results in the transcript all together, once
/// every call of the turn has one, and then starts the next model attempt
/// with them; a turn whose results never got there ends the run without
/// another attempt. So a result counts when a model attempt was started
/// with it: the run started one after the action's turn. Fabric commits
/// the started attempt before it sends the request, so a runner lost in
/// between, on a run then cancelled, counts results no request carried;
/// only a failure's reads can hold them. A delegation's result
/// is the sub-agent's answer, never a read.
fn reached(
  snapshot: Snapshot(answer),
  action: run.ActionRecord,
) -> Result(String, Nil) {
  case action.id.turn < snapshot.turns_used, action.child, action.state {
    True, None, run.Succeeded(content:) -> Ok(content)
    True, None, run.Reconciled(content:) ->
      case no_answer(content) {
        True -> Error(Nil)
        False -> Ok(content)
      }
    _, _, _ -> Error(Nil)
  }
}

/// Whether a reconciliation's content is Fabric's form for a failure or an
/// unconfirmed note: an object whose one member is `error` or
/// `unconfirmed`, holding text. Anything else, `{"error": 42}` or an object
/// with more members, is a read.
///
/// Fabric bounds a tool's result but not a reconciliation, and reads the
/// text its record holds with no byte bound (its `stored_json`), so neither
/// does this: a failure of any size is told from an answer. Both forms
/// nest one level, so the parse admits one level and a deeper document is
/// refused before a value is built, and is a read.
fn no_answer(content: String) -> Bool {
  case value.parse(content, value.unlimited() |> value.with_max_depth(1)) {
    Ok(value.Object([#("error", value.String(_))]))
    | Ok(value.Object([#("unconfirmed", value.String(_))])) -> True
    _ -> False
  }
}

fn once_each(tools: List(Read), seen: List(String)) -> Result(Nil, Refusal) {
  case tools {
    [] -> Ok(Nil)
    [tool, ..rest] ->
      case list.contains(seen, tool.name) {
        True -> Error(ListedTwice(name: tool.name))
        False -> once_each(rest, [tool.name, ..seen])
      }
  }
}

/// The run whose reads these are, and the action of it that was handed
/// over: its own; the delegation that started the sub-agent run whose call
/// was handed over; or, for a call handed over deeper down (a sub-agent's
/// own sub-agent), the delegation Fabric put in `Handover` on the way.
fn explanation(snapshot: Snapshot(answer)) -> Explanation {
  let this = run.id_to_string(snapshot.run)
  case snapshot.status {
    run.Finished(run.HandedOver(action:, ..)) ->
      case action.run == snapshot.run {
        True -> Ok(action.id)
        False ->
          list.find(snapshot.actions, fn(own) { own.child == Some(action.run) })
          |> result.lazy_or(fn() {
            list.find(snapshot.actions, fn(own) {
              case own.child, own.state {
                Some(_), run.Handover(_) -> True
                _, _ -> False
              }
            })
          })
          |> result.map(fn(own) { own.id })
      }
      |> result.map(fn(id) {
        RunAction(run: this, action: run.action_id_to_string(id))
      })
      |> result.unwrap(RunAnswer(run: this))
    _ -> RunAnswer(run: this)
  }
}

/// The evidence store failed to keep a read's content: the read, and the
/// reason the store's `put` gave. Reads kept before it stay kept unless
/// the caller rolls its transaction back.
pub type EvidenceFailed {
  EvidenceFailed(read: Ref, reason: String)
}

/// What the application records for a finished run.
pub type Admission(output) {
  /// Recommend it: settle the key's try with `decisions.Recommend`.
  Recommend(Recommendation(output))
  /// The run failed: settle the key's try with `decisions.Failed`, or with
  /// `decisions.GaveUp` when the run is the key's only try (a run that
  /// ended is not run again).
  RecordFailure(Failure)
}

/// What the application records for the run, with every read's content
/// kept as evidence first, under the reference the record names it by
/// (`decisions/model.capture`), in `tx`, so a card and the export resolve
/// the record after Fabric no longer retains the run. Call it in the
/// transaction that recommends or records the failure. An `Error` is
/// `EvidenceFailed`: the read the evidence store failed to keep, and the
/// reason its `put` gave. What was kept before it stays kept unless the caller
/// rolls its transaction back, which is the caller's to do. Evidence left
/// behind is harmless: it never changes and is named by its digest.
///
/// `output` decodes the point's output from how the run ended (its answer,
/// or its handed-over call): the recommendation has it, the reads its model
/// received and the run as its explanation. `signals` computes the facts
/// the recommendation reports from the same reads, each with the content
/// its model received, once, in the order first received: the pairs
/// `learning.reads` gives an export. A read is named by its tool
/// (`Ref.kind`) and its argument (`Ref.id`, built by `argument`), and its
/// content is the tool's output as its output codec encodes it. A failure
/// records no signals. When `output` gives the cause
/// the application chose instead, because the run did not answer or its
/// answer does not decode, the failure to record has that cause and the
/// reads received before it. A run whose record gives one read two
/// contents is that `Contradicted` failure, with no reads to keep.
///
/// Safe to deliver again: a read whose evidence is already kept is not
/// written again. Two deliveries at once may both write one reference,
/// with one content, so the evidence store's `put` must accept a reference
/// it already holds.
pub fn recommendation(
  received: Received(answer),
  output output: fn(run.Outcome(answer)) -> Result(output, Cause),
  by by: Recommender,
  signals signals: fn(List(#(Ref, String))) -> Facts,
  keeping evidence: Evidence(tx),
  in tx: tx,
) -> Result(Admission(output), EvidenceFailed) {
  case received.reads {
    Error(contradicted) -> Ok(RecordFailure(contradicted))
    Ok(#(reads, contents)) -> {
      use Nil <- result.map(list.try_each(contents, keep(evidence, tx, _)))
      case output(received.ended) {
        Ok(output) ->
          Recommend(Recommendation(
            output:,
            by:,
            explanation: received.explanation,
            signals: signals(contents),
            reads:,
          ))
        Error(cause) -> RecordFailure(Failure(cause:, evidence: [], reads:))
      }
    }
  }
}

/// Keep one read's content, unless the store already holds it.
fn keep(
  evidence: Evidence(tx),
  tx: tx,
  read: #(Ref, String),
) -> Result(Nil, EvidenceFailed) {
  let #(ref, content) = read
  case evidence.get(tx, ref) {
    Ok(_) -> Ok(Nil)
    Error(_) ->
      model.capture(evidence, tx, name: ref.kind, argument: ref.id, fetch: fn() {
        Ok(content)
      })
      |> result.replace(Nil)
      |> result.map_error(fn(reason) { EvidenceFailed(read: ref, reason:) })
  }
}

/// The answer of a candidate run replayed over `sources`, as a `decisions`
/// model returns it: the output `output` decodes from how the run ended,
/// or the failure that makes the replay list the example as unanswered.
///
/// Every question a listed tool's body was asked is asked of `sources`
/// again: a read the record does not hold fails with the cause `sources`
/// gives (`model.recorded` gives `NotRecorded(read, argument)`), though
/// the candidate's model answered after its tool reported the failure, so
/// a replay never scores an answer given without what the record holds.
/// A recorded content the tool's output codec no longer decodes, recorded
/// before a change to that codec, cannot be given to the candidate as the
/// tool's output: `answered` hands its model the decode error, and
/// `replayed` fails with `ReadFailed(read, argument, reason)`.
/// Call it on the run of a candidate agent whose read tools are bound with
/// `answered` over the same `sources`. A run whose record gives one read
/// two contents is that `Contradicted` failure; a cause `output` gives
/// fails with the reads the run received.
pub fn replayed(
  received: Received(answer),
  by sources: Sources,
  output output: fn(run.Outcome(answer)) -> Result(output, Cause),
) -> Result(output, Failure) {
  use #(reads, _) <- result.try(received.reads)
  use Nil <- result.try(
    list.try_each(received.asked, fn(question) {
      let #(tool, argument) = question
      use content <- result.try(sources.read(tool.name, argument))
      tool.decodes(content)
      |> result.map_error(fn(reason) {
        model.failure(model.ReadFailed(
          read: tool.name,
          argument:,
          reason: "the recorded content is not the tool's output: " <> reason,
        ))
      })
    }),
  )
  output(received.ended)
  |> result.map_error(fn(cause) { Failure(cause:, evidence: [], reads:) })
}
