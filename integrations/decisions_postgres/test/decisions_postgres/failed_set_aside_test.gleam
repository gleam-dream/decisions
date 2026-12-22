//// A job is set aside while the database refuses the write that does it.
//// The worker's promise is that setting aside emits `telemetry.set_aside`
//// and that nothing drops a job silently, so a write refused once must not
//// end the job with its row still pending and nobody told.

import decisions
import decisions_postgres
import decisions_postgres/telemetry
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/option.{Some}
import gleam/result
import gleam/time/duration
import kit
import pog
import sinal

/// Refuse the first update that sets one of `point`'s rows of `table`
/// aside, as a lock timeout would, and accept every later one. Returns the
/// sequence that counts the tries: a refused statement does not roll it
/// back.
fn refuse_first_set_aside(
  env: kit.Env,
  table: String,
  point: String,
) -> String {
  let name = "refuse_aside_" <> int.to_string(kit.unique())
  let run = fn(sql) {
    let assert Ok(_) = pog.query(sql) |> pog.execute(env.db)
    Nil
  }
  run("CREATE SEQUENCE " <> name)
  run("CREATE FUNCTION " <> name <> "_check() RETURNS trigger
         LANGUAGE plpgsql AS $$ BEGIN
         IF nextval('" <> name <> "') = 1 THEN
           RAISE EXCEPTION USING ERRCODE = 'lock_not_available',
             MESSAGE = 'canceling statement due to lock timeout';
         END IF;
         RETURN NEW; END $$")
  run("CREATE TRIGGER " <> name <> " BEFORE UPDATE ON " <> table <> "
         FOR EACH ROW WHEN (NEW.point = '" <> point <> "'
           AND OLD.set_aside_at IS NULL AND NEW.set_aside_at IS NOT NULL)
         EXECUTE FUNCTION " <> name <> "_check()")
  name
}

/// Whether the refusal happened, the row was set aside in the end, and the
/// event for it was emitted.
fn outcome(
  env: kit.Env,
  sequence: String,
  table: String,
  point: String,
  told: Result(telemetry.SetAside, Nil),
) -> #(Bool, Bool, Bool) {
  #(
    kit.scalar(env.db, "SELECT is_called FROM " <> sequence, [], decode.bool),
    kit.scalar(
      env.db,
      "SELECT count(*) = 1 FROM "
        <> table
        <> " WHERE point = $1 AND set_aside_at IS NOT NULL",
      [pog.text(point)],
      decode.bool,
    ),
    result.is_ok(told),
  )
}

fn watching(
  point: String,
  body: fn(process.Subject(telemetry.SetAside)) -> a,
) -> a {
  let aside = process.new_subject()
  let watch =
    sinal.observe(telemetry.set_aside(), fn(_, record) {
      case record.point == point {
        True -> process.send(aside, record)
        False -> Nil
      }
    })
  let done = body(aside)
  let _ = sinal.detach(watch)
  done
}

pub fn a_wake_up_whose_set_aside_is_refused_once_is_not_dropped_silently_test() {
  let #(name, store) = kit.store()
  let spec =
    kit.Spec(
      ..kit.spec("refused_wake"),
      policy: kit.proceed(),
      hold: Some(duration.milliseconds(200)),
    )
  let desk = kit.desk(store, spec)
  use aside <- watching(spec.name)
  // No waker for the point: the worker sets its wake-up aside at once.
  use env <- kit.run(name, store, kit.delivering(), [], [])
  let sequence = refuse_first_set_aside(env, "decisions_wakes", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let told = process.receive(aside, 8000)
  assert outcome(env, sequence, "decisions_wakes", spec.name, told)
    == #(True, True, True)
}

pub fn a_notice_whose_set_aside_is_refused_once_is_not_dropped_silently_test() {
  let #(name, store) = kit.store()
  let spec = kit.Spec(..kit.spec("refused_notice"), policy: kit.proceed())
  let store = decisions_postgres.following(store, spec.name)
  let desk = kit.desk(store, spec)
  let follower = #(spec.name, fn(_tx, _id) {
    Error(decisions.DeskRefused(decisions.Unreadable("downstream is broken")))
  })
  use aside <- watching(spec.name)
  use env <- kit.run(name, store, kit.delivering(), [], [follower])
  let sequence = refuse_first_set_aside(env, "decisions_settled", spec.name)
  let assert Ok(_) =
    kit.tx(env, kit.recommend(desk, _, kit.proposal(spec.name, kit.ana)))
  let told = process.receive(aside, 8000)
  assert outcome(env, sequence, "decisions_settled", spec.name, told)
    == #(True, True, True)
}
