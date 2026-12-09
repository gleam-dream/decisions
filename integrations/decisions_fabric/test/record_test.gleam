//// A run's recommendation on a decisions record: its reads kept as
//// evidence, recorded, exported and replayed without the run.

import admit_example.{FailedAttempt, Recommended, desk}
import decisions
import decisions/fact
import decisions/learning
import decisions/memory.{type Memory, type Tx}
import decisions/model.{type Evidence, Contradicted, Evidence, ProviderFailed}
import decisions/vocabulary
import decisions_fabric
import fabric/run
import fabric/store
import gleam/int
import gleam/list
import gleam/result
import gleam/time/timestamp
import json/blueprint/codec
import support.{Call, Fail, Finish}

const acme = "{\"account\":\"acme\"}"

const beta = "{\"account\":\"beta\"}"

const gamma = "{\"account\":\"gamma\"}"

/// The store's evidence, counting what it writes.
fn counting() -> Evidence(Tx) {
  let kept = memory.evidence()
  Evidence(get: kept.get, put: fn(tx, ref, content) {
    let writes = memory.get(tx, "writes") |> result.try(int.parse)
    memory.put(tx, "writes", int.to_string(result.unwrap(writes, 0) + 1))
    kept.put(tx, ref, content)
  })
}

fn writes(store: Memory) -> Int {
  let assert Ok(writes) =
    memory.transaction(store, fn(tx) {
      Ok(memory.get(tx, "writes") |> result.try(int.parse) |> result.unwrap(0))
    })
  writes
}

fn resolver(store: Memory) -> model.Resolver {
  fn(ref: vocabulary.Ref) {
    memory.transaction(store, fn(tx) { memory.evidence().get(tx, ref) })
    |> result.replace_error(
      model.failure(model.NotRecorded(read: ref.kind, argument: ref.id)),
    )
  }
}

/// A run that read acme and beta and answered with what it read, still in
/// its run store.
fn answered() -> #(run.Snapshot(String), store.Store) {
  let source = support.source()
  let runs = support.runs()
  let #(handle, _) =
    support.start(
      runs,
      support.agent(
        "teller",
        [Call([#("balance", acme)]), Call([#("balance", beta)]), Finish],
        fn() { [support.read_of(support.balance(), source)] },
      ),
    )
  #(support.snapshot(handle), runs)
}

pub fn evidence_is_kept_once_and_outlives_the_run_test() {
  let store = memory.new()
  let #(snapshot, runs) = answered()
  let assert Ok(Recommended(first)) =
    admit_example.admit(store, counting(), snapshot)
  // The job is delivered again: one occurrence, and no evidence written
  // twice.
  let assert Ok(Recommended(again)) =
    admit_example.admit(store, counting(), snapshot)
  assert again == first
  assert writes(store) == 2
  // Fabric no longer holds the run.
  let assert Ok(Nil) = store.stop(runs)
  let resolve = resolver(store)
  let assert [acme_read, beta_read] =
    vocabulary.received(first.recommendation.reads)
  let assert Ok(acme_content) = resolve(acme_read)
  let assert Ok(beta_content) = resolve(beta_read)
  assert first.recommendation.output == acme_content <> "|" <> beta_content
  assert acme_read.revision == model.digest(acme_content)
}

pub fn signals_come_from_the_reads_the_recommendation_carries_test() {
  let store = memory.new()
  let #(snapshot, runs) = answered()
  let assert Ok(Recommended(known)) =
    admit_example.admit(store, memory.evidence(), snapshot)
  let assert Ok(Nil) = store.stop(runs)
  // The signal is the balance the agent read for acme: the content the
  // record names for that read, as the evidence resolves it.
  let assert Ok(argument) = decisions_fabric.argument(support.balance(), "acme")
  assert argument == acme
  let assert Ok(read) =
    vocabulary.received(known.recommendation.reads)
    |> list.find(fn(read) { read.kind == "balance" && read.id == argument })
  let assert Ok(content) = resolver(store)(read)
  let assert Ok(balance) = codec.decode_json(codec.string(), content)
  assert known.recommendation.signals
    == [fact.set(admit_example.acme_balance(), balance)]
}

pub fn the_recommendation_is_recorded_exported_and_replayed_test() {
  let store = memory.new()
  let #(snapshot, runs) = answered()
  let assert Ok(Recommended(known)) =
    admit_example.admit(store, memory.evidence(), snapshot)
  let assert Ok(Nil) = store.stop(runs)
  // What the record gives back is what was recommended.
  let assert Ok(read_back) =
    memory.transaction(store, decisions.read(desk(), _, occurrence: known.id))
  assert read_back == known
  let reads = vocabulary.received(known.recommendation.reads)
  let assert [_, _] = reads
  assert known.recommendation.explanation
    == vocabulary.RunAnswer(run: run.id_to_string(snapshot.run))
  // The export needs nothing from the run: the evidence holds every read,
  // so the archive adds none.
  let archive =
    learning.Archive(
      render: fn(_) { Ok("What is the balance?") },
      reads: fn(_) { [] },
      content: resolver(store),
    )
  let assert Ok(example) =
    learning.example(
      known,
      as_of: timestamp.from_unix_seconds(4_000_000_000),
      from: archive,
    )
  assert list.map(learning.reads(example), fn(pair) { pair.0 }) == reads
  // A candidate Fabric agent whose read tool answers from the example
  // asks with its own spelling of the arguments, and receives what the
  // agent received, from the record alone.
  let runs = support.runs()
  let candidate =
    admit_example.candidate(runs, fn(sources) {
      support.agent(
        "candidate",
        [
          Call([#("balance", "{ \"account\" : \"acme\" }")]),
          Call([#("balance", beta)]),
          Finish,
        ],
        fn() { [decisions_fabric.answered(support.balance(), by: sources)] },
      )
    })
  let assert Ok(replayed) = learning.answer(example, candidate)
  assert replayed.output == known.recommendation.output
  assert replayed.reads == known.recommendation.reads
  assert admit_example.score([example], candidate).unanswered == []
  // A candidate that asks a read the record does not hold is unanswered,
  // with the cause the record gives, though its model answered.
  let curious =
    admit_example.candidate(runs, fn(sources) {
      support.agent(
        "curious",
        [Call([#("balance", acme)]), Call([#("balance", gamma)]), Finish],
        fn() { [decisions_fabric.answered(support.balance(), by: sources)] },
      )
    })
  let assert [#(id, failure)] =
    admit_example.score([example], curious).unanswered
  assert id == known.id
  assert failure.cause == model.NotRecorded(read: "balance", argument: gamma)
  let assert Ok(Nil) = store.stop(runs)
}

pub fn a_failed_run_is_a_failed_attempt_with_its_reads_test() {
  let store = memory.new()
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent("teller", [Call([#("balance", acme)]), Fail], fn() {
        [support.read_of(support.balance(), source)]
      }),
    )
  let assert run.Finished(run.Failed(_)) = snapshot.status
  let assert Ok(FailedAttempt([attempt])) =
    admit_example.admit(store, memory.evidence(), snapshot)
  let assert ProviderFailed(..) = attempt.failure.cause
  let assert [read] = vocabulary.received(attempt.failure.reads)
  assert read.kind == "balance" && read.id == acme
  let assert Ok(_) = resolver(store)(read)
  // Delivered again, the attempt is on the record once.
  let assert Ok(FailedAttempt([again])) =
    admit_example.admit(store, memory.evidence(), snapshot)
  assert again == attempt
}

pub fn a_contradicted_run_is_a_failed_attempt_without_reads_test() {
  let store = memory.new()
  let source = support.source()
  let snapshot =
    support.finished(
      support.agent(
        "teller",
        [Call([#("balance", acme)]), Call([#("balance", acme)]), Finish],
        fn() { [support.bound_to(support.balance(), source)] },
      ),
    )
  let assert Ok(FailedAttempt([attempt])) =
    admit_example.admit(store, memory.evidence(), snapshot)
  assert attempt.failure.cause == Contradicted(read: "balance", argument: acme)
  assert attempt.failure.reads == vocabulary.no_reads
  // The run's answer was never recommended.
  let assert Ok(decisions.NotBegun(_)) =
    memory.transaction(store, decisions.read_record(
      desk(),
      _,
      key: run_key(snapshot),
    ))
}

/// The store's evidence, whose second write fails.
fn failing_second() -> Evidence(Tx) {
  let kept = memory.evidence()
  Evidence(get: kept.get, put: fn(tx, ref, content) {
    let writes = memory.get(tx, "writes") |> result.try(int.parse)
    let writes = result.unwrap(writes, 0) + 1
    memory.put(tx, "writes", int.to_string(writes))
    case writes {
      2 -> Error("the evidence store is full")
      _ -> kept.put(tx, ref, content)
    }
  })
}

pub fn a_failed_evidence_write_records_nothing_test() {
  let store = memory.new()
  let #(snapshot, runs) = answered()
  let assert Error("the evidence store is full") =
    admit_example.admit(store, failing_second(), snapshot)
  let assert Ok(Nil) = store.stop(runs)
  // The job's transaction rolled back: no occurrence, and the read kept
  // before the failure went with it.
  let assert Error(decisions.UnknownOccurrence) =
    memory.transaction(store, decisions.read_record(
      desk(),
      _,
      key: run_key(snapshot),
    ))
  assert writes(store) == 0
  // The same run admitted in another store names its two reads. Neither
  // read's evidence is in the store whose write failed, the first one's
  // included: it was written before the failure and rolled back with it.
  let other = memory.new()
  let assert Ok(Recommended(elsewhere)) =
    admit_example.admit(other, memory.evidence(), snapshot)
  let assert [acme_read, beta_read] =
    vocabulary.received(elsewhere.recommendation.reads)
  let assert Ok(_) = resolver(other)(acme_read)
  let assert Error(_) = resolver(store)(acme_read)
  let assert Error(_) = resolver(store)(beta_read)
  // Delivered again with a working store, the run is recommended, and its
  // evidence is kept.
  let assert Ok(Recommended(_)) =
    admit_example.admit(store, memory.evidence(), snapshot)
  let assert Ok(_) = resolver(store)(acme_read)
  let assert Ok(_) = resolver(store)(beta_read)
}

pub fn a_result_the_current_codec_no_longer_decodes_is_still_a_read_test() {
  let store = memory.new()
  let #(snapshot, runs) = answered()
  let assert Ok(Nil) = store.stop(runs)
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance_in_cents()),
    ])
  let assert Ok(decisions_fabric.Recommend(recommendation)) =
    memory.transaction(store, fn(tx) {
      decisions_fabric.recommendation(
        received,
        output: fn(_) { Ok("done") },
        by: admit_example.teller,
        signals: fn(_) { [] },
        keeping: memory.evidence(),
        in: tx,
      )
    })
  // Both reads the model received are on the recommendation, and their
  // contents are kept, as recorded.
  let assert [acme_read, beta_read] = vocabulary.received(recommendation.reads)
  assert acme_read.id == acme && beta_read.id == beta
  let assert Ok(acme_content) = resolver(store)(acme_read)
  assert acme_read.revision == model.digest(acme_content)
  let assert Ok(_) = resolver(store)(beta_read)
}

pub fn a_recorded_content_the_candidates_codec_cannot_decode_fails_the_replay_test() {
  let #(snapshot, runs) = answered()
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
    ])
  let assert Ok(decisions_fabric.Recommend(recorded)) =
    memory.transaction(memory.new(), fn(tx) {
      decisions_fabric.recommendation(
        received,
        output: fn(_) { Ok("done") },
        by: admit_example.teller,
        signals: fn(_) { [] },
        keeping: memory.evidence(),
        in: tx,
      )
    })
  let assert [acme_read, ..] = vocabulary.received(recorded.reads)
  let assert Ok(content) = resolver_of(snapshot, acme_read)
  let sources = model.recorded(context: [], reads: [#(acme_read, content)])
  // The candidate's balance tool returns cents since a deploy.
  let #(handle, _) =
    support.start(
      runs,
      support.agent("candidate", [Call([#("balance", acme)]), Finish], fn() {
        [decisions_fabric.answered(support.balance_in_cents(), by: sources)]
      }),
    )
  let replayed = support.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  let assert Ok(candidate) =
    decisions_fabric.received(replayed, reads: [
      decisions_fabric.read(support.balance_in_cents()),
    ])
  let assert Error(failure) =
    decisions_fabric.replayed(candidate, by: sources, output: fn(_) {
      Ok("guess")
    })
  let assert model.ReadFailed(read: "balance", argument:, reason: _) =
    failure.cause
  assert argument == acme
}

/// The content the run recorded for `read`.
fn resolver_of(
  snapshot: run.Snapshot(String),
  read: vocabulary.Ref,
) -> Result(String, Nil) {
  list.find_map(snapshot.actions, fn(action) {
    case action.state {
      run.Succeeded(content) ->
        case model.digest(content) == read.revision {
          True -> Ok(content)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

pub fn a_failed_evidence_write_names_the_read_it_failed_on_test() {
  let #(snapshot, runs) = answered()
  let assert Ok(Nil) = store.stop(runs)
  let assert Ok(received) =
    decisions_fabric.received(snapshot, reads: [
      decisions_fabric.read(support.balance()),
    ])
  let assert Error(decisions_fabric.EvidenceFailed(read:, reason:)) =
    memory.transaction(memory.new(), fn(tx) {
      decisions_fabric.recommendation(
        received,
        output: fn(_) { Ok("done") },
        by: admit_example.teller,
        signals: fn(_) { [] },
        keeping: failing_second(),
        in: tx,
      )
    })
  // The second read is the one whose write failed.
  assert read.kind == "balance" && read.id == beta
  assert reason == "the evidence store is full"
}

/// The run's key, as `admit_example.admit` keys its record.
fn run_key(snapshot: run.Snapshot(answer)) -> decisions.Key {
  let assert Ok(key) = decisions.key(admit_example.key(snapshot))
    as "a run's key is a key"
  key
}
