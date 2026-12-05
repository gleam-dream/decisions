//// What a Fabric agent run's model received, as `decisions` reads it.
////
//// An application whose recommender is a Fabric agent derives the reads of
//// its recommendation from the finished run's record, keeps them as
//// evidence when it admits the recommendation, and names the run in the
//// explanation:
////
//// ```gleam
//// import decisions_fabric
////
//// // In the transaction that admits the finished run:
//// let reads = [decisions_fabric.read(order_definition())]
//// case decisions_fabric.received(snapshot, reads:) {
////   // Two contents for one read: record the failure, with no reads.
////   Error(failure) -> decisions.record_failure(desk, tx, key:, ..)
////   Ok(received) -> {
////     use Nil <- result.try(decisions_fabric.capture(received, evidence, tx))
////     case
////       decisions_fabric.recommendation(received, output:, by:, signals:)
////     {
////       Ok(recommendation) -> decisions.recommend_once(desk, tx, key:, ..)
////       Error(failure) -> decisions.record_failure(desk, tx, key:, ..)
////     }
////   }
//// }
//// ```
////
//// `output` is what the application decoded from the run's answer or its
//// handed-over call, or the cause it chose for a run that has none.
////
//// A read is a call of a tool the application lists with `read` whose
//// result reached the model: `Succeeded`, or `Reconciled` (Fabric places a
//// reconciliation's content in the transcript), in a turn after which the
//// run asked its model again. A result of the run's last batch that the
//// run ended before sending (cancelled, failed, handed over on an
//// approval) never reached a model, and is not a read. A call that failed, was
//// denied, rejected, withdrawn or handed over is not a read, and a
//// delegation to a sub-agent never is: a sub-agent's run is a run of its
//// own, and its reads are not this run's.
////
//// Each read is named as `decisions` names a read
//// (`decisions/model.reference`): the tool's name, the call's arguments
//// as Fabric compares them, and the digest of the result's text. So two
//// spellings of one question are one read, and a call Fabric answered
//// from an earlier one (`run.ActionRecord.recalled_from`) is that read
//// again. Fabric guarantees one content per read for a tool bound with
//// `tool.read` in a run that only Fabric 0.8 or later touched; where the
//// record still holds two contents for one read, the run fails with
//// `decisions/model.Contradicted`, and nothing is dropped or renamed.

import decisions/model.{type Cause, type Evidence, type Failure, Failure}
import decisions/vocabulary.{
  type Explanation, type Facts, type Reads, type Recommendation,
  type Recommender, type Ref, Recommendation, RunAction, RunAnswer,
}
import fabric/run.{type Snapshot}
import fabric/tool
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import json/blueprint/codec
import json/blueprint/value.{type Value}

/// A tool whose calls are reads: its name, and how the run compares its
/// arguments. Build it with `read`.
pub opaque type Read {
  Read(name: String, question: fn(String) -> Result(String, Nil))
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
  Read(name: tool.name(definition), question: fn(arguments) {
    use decoded <- result.try(
      codec.decode_json(input, arguments) |> result.replace_error(Nil),
    )
    codec.encode(input, decoded)
    |> result.replace_error(Nil)
    |> result.map(fn(encoded) { value.to_string(canonical(encoded)) })
  })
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

/// What one run's model received from its reads, each with the content it
/// received, and the run that received them. Only `received` builds one,
/// so it holds one content per read.
pub opaque type Received {
  Received(
    reads: Reads,
    contents: List(#(Ref, String)),
    explanation: Explanation,
  )
}

/// The reads the run's model received: each call of a listed tool whose
/// result reached the model, `Succeeded` or `Reconciled`, named
/// `model.reference(name: tool, argument:, content: result)`, once, in the
/// order first received. A call whose arguments the definition no longer
/// decodes is named by its arguments as the model sent them.
///
/// Fails with `Contradicted(read, argument)` when the record gives one read
/// two contents: a tool not bound with `tool.read`, a run a Fabric 0.7 node
/// touched, or a reconciliation followed by a fresh result. The failure
/// keeps no reads, as a run that fails so does in `decisions/model`.
///
/// The run is read as the snapshot holds it: call it on a finished run.
/// Its explanation is `RunAction` naming the handed-over action when the
/// run ended `HandedOver`, and `RunAnswer` naming the run otherwise.
pub fn received(
  snapshot: Snapshot(answer),
  reads tools: List(Read),
) -> Result(Received, Failure) {
  let contents =
    list.filter_map(snapshot.actions, fn(action) {
      use tool <- result.try(
        list.find(tools, fn(tool) { tool.name == action.call.name }),
      )
      use content <- result.map(reached(snapshot, action))
      let argument =
        tool.question(action.call.arguments_json)
        |> result.unwrap(action.call.arguments_json)
      #(model.reference(name: tool.name, argument:, content:), content)
    })
    |> list.unique
  use reads <- result.map(
    vocabulary.reads(list.map(contents, fn(pair) { pair.0 }))
    |> result.map_error(fn(two) {
      model.failure(model.Contradicted(read: two.name, argument: two.argument))
    }),
  )
  Received(reads:, contents:, explanation: explanation(snapshot))
}

/// The result of `action` that reached the run's model. Fabric puts a
/// turn's results in the transcript all together, once every call of the
/// turn has one, and then starts the next model attempt with them; a turn
/// whose results never got there ends the run without another attempt. So
/// a result reached a model exactly when the run started a model attempt
/// after the action's turn. A delegation's result is the sub-agent's
/// answer, never a read.
fn reached(
  snapshot: Snapshot(answer),
  action: run.ActionRecord,
) -> Result(String, Nil) {
  case action.id.turn < snapshot.turns_used, action.child, action.state {
    True, None, run.Succeeded(content:)
    | True, None, run.Reconciled(content:)
    -> Ok(content)
    _, _, _ -> Error(Nil)
  }
}

fn explanation(snapshot: Snapshot(answer)) -> Explanation {
  case snapshot.status {
    run.Finished(run.HandedOver(action:, ..)) ->
      RunAction(
        run: run.id_to_string(action.run),
        action: run.action_id_to_string(action.id),
      )
    _ -> RunAnswer(run: run.id_to_string(snapshot.run))
  }
}

/// The reads, each once, in the order first received.
pub fn reads(received: Received) -> Reads {
  received.reads
}

/// Keep the content of every read as evidence, under the reference the
/// record names it by, through `decisions/model.capture`. Call it in the
/// transaction that recommends or records the failure, so the record can
/// be resolved, by a card and by the export, after Fabric no longer
/// retains the run.
///
/// Safe to repeat, as a job delivered again does: a read whose evidence
/// is already kept is not written again. Evidence under a reference that
/// holds another content is refused, since a reference names one content.
pub fn capture(
  received: Received,
  into evidence: Evidence(tx),
  in tx: tx,
) -> Result(Nil, String) {
  list.try_each(received.contents, fn(pair) {
    let #(ref, content) = pair
    case evidence.get(tx, ref) {
      Ok(kept) if kept == content -> Ok(Nil)
      Ok(_) ->
        Error(
          "the evidence for "
          <> ref.kind
          <> "("
          <> ref.id
          <> ") at "
          <> ref.revision
          <> " holds another content",
        )
      Error(_) ->
        model.capture(
          evidence,
          tx,
          name: ref.kind,
          argument: ref.id,
          fetch: fn() { Ok(content) },
        )
        |> result.replace(Nil)
    }
  })
}

/// The recommendation of the run: `output`, decoded by the application
/// from the run's answer or its handed-over call, with the reads its model
/// received and the run as its explanation. When the application has no
/// output, because the run did not answer or its answer does not decode,
/// `output` is the cause it chose, and the result is the failure to record
/// (`decisions.record_failure`), with the reads received before it.
pub fn recommendation(
  received: Received,
  output output: Result(output, Cause),
  by by: Recommender,
  signals signals: Facts,
) -> Result(Recommendation(output), Failure) {
  case output {
    Ok(output) ->
      Ok(Recommendation(
        output:,
        by:,
        explanation: received.explanation,
        signals:,
        reads: received.reads,
      ))
    Error(cause) -> Error(Failure(cause:, evidence: [], reads: received.reads))
  }
}
