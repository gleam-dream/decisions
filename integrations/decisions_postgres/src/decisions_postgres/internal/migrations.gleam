//// The schema's forward-only migrations, numbered from 1. `migrate` runs
//// these statements; `priv/migrations/*.sql` holds the same statements for
//// an application that applies its migrations with its own tool
//// (`--- migration:up` ... `--- migration:down` ... `--- migration:end`,
//// cigogne's format). `migrations_test` checks that the two agree
//// statement for statement.
////
//// The statements name no schema: they create the tables in the first
//// schema of the `search_path` the migrating transaction runs with. The
//// first statement of every step takes the migration lock; the last
//// records the step in `decisions_schema_migrations`.
////
//// Adding a step: append a `Migration` with the next version, add its SQL
//// file, and never change a released step.
////
//// | Version | What it adds |
//// | --- | --- |
//// | 1 | The record, the queues, wake-ups, notices, `decisions_load` and `decisions_append` |
//// | 2 | The bundle columns of a head, their check and index, and a `decisions_append` that writes them |
//// | 3 | Removes what version 2 added: since core 0.4 a bundle is one occurrence, and no head has one |
//// | 4 | The entry kinds of the bundle's hand-over: `decisions_entries_kind` admits `handed_over` and `returned` |
//// | 5 | The head's `ended`, `attempts` and `last_failure`, a `decisions_append` of eighteen arguments that writes them, and version 1's append made to leave them unknown |

import gleam/list
import gleam/string

pub type Migration {
  Migration(version: Int, file: String, up: List(String), down: List(String))
}

/// The advisory lock every migration step takes first, so two nodes that
/// migrate at once apply each step once.
pub const lock =
  "SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l"

/// Every head status the version 1 schema accepts. `migrations_test`
/// checks it against `decisions/store.statuses`.
pub const statuses_v1 = [
  "pending", "recommended", "awaiting", "accepted", "held", "released",
  "rejected", "expired", "withdrawn", "refused",
]

/// Every entry kind the version 1 schema accepts. `migrations_test` checks
/// it against `decisions/entry.kinds`.
pub const kinds_v1 = [
  "attempt_failed", "expected", "recommended", "informed", "policy_applied",
  "opened", "expanded", "noted", "decided", "verdict_refused", "reviewed",
  "held", "withdrawn", "released", "effected", "refused", "expired", "assessed",
]

/// Every entry kind the version 4 schema accepts: version 1's and the
/// bundle's hand-over and return (ADR 0078). `migrations_test` checks it
/// against `decisions/entry.kinds`.
pub const kinds_v4 = [
  "attempt_failed", "expected", "recommended", "informed", "policy_applied",
  "opened", "expanded", "noted", "decided", "verdict_refused", "reviewed",
  "held", "withdrawn", "released", "effected", "refused", "expired", "assessed",
  "handed_over", "returned",
]

/// The entry-kind check over `kinds`, added `NOT VALID`, and left so on
/// purpose (see version 4): every row already written holds a kind the
/// narrower check admitted, so nothing is read or rewritten, and every new
/// row is checked.
fn kind_check(kinds: List(String)) -> String {
  "ALTER TABLE decisions_entries ADD CONSTRAINT decisions_entries_kind CHECK (kind IN ("
  <> string.join(list.map(kinds, fn(kind) { "'" <> kind <> "'" }), ", ")
  <> ")) NOT VALID"
}

// The statements of version 2, which version 3 undoes: each is run once
// going up in one of them and once coming down in the other.

/// The bundle columns of a head.
const add_bundle_columns =
  "ALTER TABLE decisions_occurrences ADD COLUMN bundle_key text COLLATE \"C\", ADD COLUMN bundle_size integer"

/// Both columns or neither, a size of at least one, and a key no longer
/// than an id. `NOT VALID`: it holds for every row written from then on,
/// and every row before has neither column.
const add_bundle_check =
  "ALTER TABLE decisions_occurrences ADD CONSTRAINT decisions_occurrences_bundle CHECK ((bundle_key IS NULL) = (bundle_size IS NULL) AND (bundle_size IS NULL OR bundle_size >= 1) AND (bundle_key IS NULL OR octet_length(bundle_key) <= 255)) NOT VALID"

const add_bundle_index =
  "CREATE INDEX decisions_occurrences_bundle ON decisions_occurrences (bundle_key, id) WHERE bundle_key IS NOT NULL"

/// The append of seventeen arguments, which writes the bundle columns.
const add_bundle_append =
  "CREATE FUNCTION decisions_append(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[], p_bundle_key text, p_bundle_size integer) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ DECLARE v_last integer := p_seqs[array_upper(p_seqs, 1)]; v_found boolean; v_set_aside boolean := false; p_due timestamptz := decisions_at(p_due_ms); p_arrived timestamptz := decisions_at(p_arrived_ms); BEGIN IF coalesce(p_seqs[1] = 1, false) THEN INSERT INTO decisions_occurrences (id, point, subject_kind, subject_id, status, awaiting, approved, may_not_decide, due, arrived, review_pending, last_seq, bundle_key, bundle_size) VALUES (p_id, p_point, p_subject_kind, p_subject_id, p_status, p_awaiting, p_approved, p_may_not_decide, p_due, p_arrived, p_review, v_last, p_bundle_key, p_bundle_size); ELSE UPDATE decisions_occurrences SET point = p_point, subject_kind = p_subject_kind, subject_id = p_subject_id, status = p_status, awaiting = p_awaiting, approved = p_approved, may_not_decide = p_may_not_decide, due = p_due, arrived = p_arrived, review_pending = p_review, bundle_key = p_bundle_key, bundle_size = p_bundle_size, last_seq = coalesce(v_last, last_seq), updated_at = clock_timestamp() WHERE id = p_id RETURNING set_aside_at IS NOT NULL, last_seq INTO v_set_aside, v_last; v_found := FOUND; IF NOT v_found AND array_length(p_seqs, 1) IS NULL THEN RETURN NULL; END IF; END IF; INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event) SELECT p_id, u.seq, decisions_at(u.at_ms), u.kind, u.event FROM unnest(p_seqs, p_ats_ms, p_kinds, p_events) AS u (seq, at_ms, kind, event); DELETE FROM decisions_awaiting a WHERE a.occurrence_id = p_id AND (v_set_aside OR NOT (a.set_name = ANY (p_awaiting))); IF NOT coalesce(v_set_aside, false) THEN INSERT INTO decisions_awaiting (occurrence_id, set_name, point, due_order, arrived, may_not_decide) SELECT DISTINCT p_id, s, p_point, coalesce(p_due, 'infinity'::timestamptz), p_arrived, p_may_not_decide FROM unnest(p_awaiting) AS s ON CONFLICT (occurrence_id, set_name) DO UPDATE SET due_order = EXCLUDED.due_order, arrived = EXCLUDED.arrived, may_not_decide = EXCLUDED.may_not_decide; END IF; PERFORM pg_notify('decisions_changed', json_build_object('id', p_id, 'point', p_point, 'status', p_status, 'seq', v_last)::text); RETURN v_last; END $$"

const drop_bundle_append =
  "DROP FUNCTION decisions_append(text, text, text, text, text, text[], text[], text[], bigint, bigint, boolean, integer[], bigint[], text[], text[], text, integer)"

const drop_bundle_index = "DROP INDEX decisions_occurrences_bundle"

const drop_bundle_check =
  "ALTER TABLE decisions_occurrences DROP CONSTRAINT decisions_occurrences_bundle"

const drop_bundle_columns =
  "ALTER TABLE decisions_occurrences DROP COLUMN bundle_size, DROP COLUMN bundle_key"

// The statements of version 5: how a record ended, and its failed
// attempts, on the head.

/// Three columns: a catalog change only. `ended` and `last_failure` hold
/// JSON text, as `decisions_entries.event` does, not `jsonb`: `jsonb`
/// refuses U+0000, which a failure's reason may hold, and nothing queries
/// inside them. They are nullable with no default, and `attempts` has a constant default, which
/// PostgreSQL 11 and later keep in the catalog instead of writing it into
/// every row. No row is read or rewritten.
const add_ending_columns =
  "ALTER TABLE decisions_occurrences ADD COLUMN ended text, ADD COLUMN attempts integer NOT NULL DEFAULT 0, ADD COLUMN last_failure text"

/// The append of eighteen arguments: version 1's, writing the three
/// columns too.
const add_ending_append =
  "CREATE FUNCTION decisions_append(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[], p_ended text, p_attempts integer, p_last_failure text) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ DECLARE v_last integer := p_seqs[array_upper(p_seqs, 1)]; v_found boolean; v_set_aside boolean := false; p_due timestamptz := decisions_at(p_due_ms); p_arrived timestamptz := decisions_at(p_arrived_ms); BEGIN IF coalesce(p_seqs[1] = 1, false) THEN INSERT INTO decisions_occurrences (id, point, subject_kind, subject_id, status, awaiting, approved, may_not_decide, due, arrived, review_pending, last_seq, ended, attempts, last_failure) VALUES (p_id, p_point, p_subject_kind, p_subject_id, p_status, p_awaiting, p_approved, p_may_not_decide, p_due, p_arrived, p_review, v_last, p_ended, p_attempts, p_last_failure); ELSE UPDATE decisions_occurrences SET point = p_point, subject_kind = p_subject_kind, subject_id = p_subject_id, status = p_status, awaiting = p_awaiting, approved = p_approved, may_not_decide = p_may_not_decide, due = p_due, arrived = p_arrived, review_pending = p_review, ended = p_ended, attempts = p_attempts, last_failure = p_last_failure, last_seq = coalesce(v_last, last_seq), updated_at = clock_timestamp() WHERE id = p_id RETURNING set_aside_at IS NOT NULL, last_seq INTO v_set_aside, v_last; v_found := FOUND; IF NOT v_found AND array_length(p_seqs, 1) IS NULL THEN RETURN NULL; END IF; END IF; INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event) SELECT p_id, u.seq, decisions_at(u.at_ms), u.kind, u.event FROM unnest(p_seqs, p_ats_ms, p_kinds, p_events) AS u (seq, at_ms, kind, event); DELETE FROM decisions_awaiting a WHERE a.occurrence_id = p_id AND (v_set_aside OR NOT (a.set_name = ANY (p_awaiting))); IF NOT coalesce(v_set_aside, false) THEN INSERT INTO decisions_awaiting (occurrence_id, set_name, point, due_order, arrived, may_not_decide) SELECT DISTINCT p_id, s, p_point, coalesce(p_due, 'infinity'::timestamptz), p_arrived, p_may_not_decide FROM unnest(p_awaiting) AS s ON CONFLICT (occurrence_id, set_name) DO UPDATE SET due_order = EXCLUDED.due_order, arrived = EXCLUDED.arrived, may_not_decide = EXCLUDED.may_not_decide; END IF; PERFORM pg_notify('decisions_changed', json_build_object('id', p_id, 'point', p_point, 'status', p_status, 'seq', v_last)::text); RETURN v_last; END $$"

/// Version 1's append of fifteen arguments, which a node of the previous
/// release calls, replaced so that it leaves the three columns unknown
/// (`NULL`, 0, `NULL`): a head it writes reads as one written before
/// version 5, never as a stale ending beside its new status.
const reset_old_append =
  "CREATE OR REPLACE FUNCTION decisions_append(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[]) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ DECLARE v_last integer := p_seqs[array_upper(p_seqs, 1)]; v_found boolean; v_set_aside boolean := false; p_due timestamptz := decisions_at(p_due_ms); p_arrived timestamptz := decisions_at(p_arrived_ms); BEGIN IF coalesce(p_seqs[1] = 1, false) THEN INSERT INTO decisions_occurrences (id, point, subject_kind, subject_id, status, awaiting, approved, may_not_decide, due, arrived, review_pending, last_seq, ended, attempts, last_failure) VALUES (p_id, p_point, p_subject_kind, p_subject_id, p_status, p_awaiting, p_approved, p_may_not_decide, p_due, p_arrived, p_review, v_last, NULL, 0, NULL); ELSE UPDATE decisions_occurrences SET point = p_point, subject_kind = p_subject_kind, subject_id = p_subject_id, status = p_status, awaiting = p_awaiting, approved = p_approved, may_not_decide = p_may_not_decide, due = p_due, arrived = p_arrived, review_pending = p_review, ended = NULL, attempts = 0, last_failure = NULL, last_seq = coalesce(v_last, last_seq), updated_at = clock_timestamp() WHERE id = p_id RETURNING set_aside_at IS NOT NULL, last_seq INTO v_set_aside, v_last; v_found := FOUND; IF NOT v_found AND array_length(p_seqs, 1) IS NULL THEN RETURN NULL; END IF; END IF; INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event) SELECT p_id, u.seq, decisions_at(u.at_ms), u.kind, u.event FROM unnest(p_seqs, p_ats_ms, p_kinds, p_events) AS u (seq, at_ms, kind, event); DELETE FROM decisions_awaiting a WHERE a.occurrence_id = p_id AND (v_set_aside OR NOT (a.set_name = ANY (p_awaiting))); IF NOT coalesce(v_set_aside, false) THEN INSERT INTO decisions_awaiting (occurrence_id, set_name, point, due_order, arrived, may_not_decide) SELECT DISTINCT p_id, s, p_point, coalesce(p_due, 'infinity'::timestamptz), p_arrived, p_may_not_decide FROM unnest(p_awaiting) AS s ON CONFLICT (occurrence_id, set_name) DO UPDATE SET due_order = EXCLUDED.due_order, arrived = EXCLUDED.arrived, may_not_decide = EXCLUDED.may_not_decide; END IF; PERFORM pg_notify('decisions_changed', json_build_object('id', p_id, 'point', p_point, 'status', p_status, 'seq', v_last)::text); RETURN v_last; END $$"

/// Version 1's append as version 1 created it, for the way down.
const restore_old_append =
  "CREATE OR REPLACE FUNCTION decisions_append(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[]) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ DECLARE v_last integer := p_seqs[array_upper(p_seqs, 1)]; v_found boolean; v_set_aside boolean := false; p_due timestamptz := decisions_at(p_due_ms); p_arrived timestamptz := decisions_at(p_arrived_ms); BEGIN IF coalesce(p_seqs[1] = 1, false) THEN INSERT INTO decisions_occurrences (id, point, subject_kind, subject_id, status, awaiting, approved, may_not_decide, due, arrived, review_pending, last_seq) VALUES (p_id, p_point, p_subject_kind, p_subject_id, p_status, p_awaiting, p_approved, p_may_not_decide, p_due, p_arrived, p_review, v_last); ELSE UPDATE decisions_occurrences SET point = p_point, subject_kind = p_subject_kind, subject_id = p_subject_id, status = p_status, awaiting = p_awaiting, approved = p_approved, may_not_decide = p_may_not_decide, due = p_due, arrived = p_arrived, review_pending = p_review, last_seq = coalesce(v_last, last_seq), updated_at = clock_timestamp() WHERE id = p_id RETURNING set_aside_at IS NOT NULL, last_seq INTO v_set_aside, v_last; v_found := FOUND; IF NOT v_found AND array_length(p_seqs, 1) IS NULL THEN RETURN NULL; END IF; END IF; INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event) SELECT p_id, u.seq, decisions_at(u.at_ms), u.kind, u.event FROM unnest(p_seqs, p_ats_ms, p_kinds, p_events) AS u (seq, at_ms, kind, event); DELETE FROM decisions_awaiting a WHERE a.occurrence_id = p_id AND (v_set_aside OR NOT (a.set_name = ANY (p_awaiting))); IF NOT coalesce(v_set_aside, false) THEN INSERT INTO decisions_awaiting (occurrence_id, set_name, point, due_order, arrived, may_not_decide) SELECT DISTINCT p_id, s, p_point, coalesce(p_due, 'infinity'::timestamptz), p_arrived, p_may_not_decide FROM unnest(p_awaiting) AS s ON CONFLICT (occurrence_id, set_name) DO UPDATE SET due_order = EXCLUDED.due_order, arrived = EXCLUDED.arrived, may_not_decide = EXCLUDED.may_not_decide; END IF; PERFORM pg_notify('decisions_changed', json_build_object('id', p_id, 'point', p_point, 'status', p_status, 'seq', v_last)::text); RETURN v_last; END $$"

/// A migration step waits at most this long for a lock, so it cannot queue
/// every query behind a long transaction; it fails instead, and `migrate`
/// is run again.
const step_lock_timeout = "SET LOCAL lock_timeout = '5s'"

const drop_ending_append =
  "DROP FUNCTION decisions_append(text, text, text, text, text, text[], text[], text[], bigint, bigint, boolean, integer[], bigint[], text[], text[], text, integer, text)"

const drop_ending_columns =
  "ALTER TABLE decisions_occurrences DROP COLUMN last_failure, DROP COLUMN attempts, DROP COLUMN ended"

pub fn all() -> List(Migration) {
  [
    Migration(
      version: 1,
      file: "20261115000000-decisions_postgres_v1.sql",
      up: [
        lock,
        "CREATE TABLE decisions_schema_migrations (version integer PRIMARY KEY, installed_at timestamptz NOT NULL DEFAULT clock_timestamp())",
        "CREATE FUNCTION decisions_at(ms bigint) RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE RETURN 'epoch'::timestamptz + ms * interval '1 millisecond'",
        "CREATE FUNCTION decisions_ms(at timestamptz) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE RETURN floor(extract(epoch FROM at) * 1000)::bigint",
        "CREATE TABLE decisions_occurrences (id text COLLATE \"C\" PRIMARY KEY, point text NOT NULL, subject_kind text NOT NULL, subject_id text NOT NULL, status text NOT NULL, awaiting text[] NOT NULL, approved text[] NOT NULL, may_not_decide text[] NOT NULL, due timestamptz, arrived timestamptz NOT NULL, review_pending boolean NOT NULL, last_seq integer NOT NULL CHECK (last_seq >= 1), updated_at timestamptz NOT NULL DEFAULT clock_timestamp(), set_aside_at timestamptz, set_aside_reason text, CONSTRAINT decisions_occurrences_id_length CHECK (octet_length(id) <= 255), CONSTRAINT decisions_occurrences_point_length CHECK (octet_length(point) <= 255), CONSTRAINT decisions_occurrences_status CHECK (status IN ('pending', 'recommended', 'awaiting', 'accepted', 'held', 'released', 'rejected', 'expired', 'withdrawn', 'refused')), CONSTRAINT decisions_occurrences_set_aside CHECK ((set_aside_at IS NULL) = (set_aside_reason IS NULL)))",
        "CREATE INDEX decisions_occurrences_waiting ON decisions_occurrences (point, subject_kind, subject_id, id) WHERE status IN ('pending', 'recommended', 'awaiting', 'held')",
        "CREATE INDEX decisions_occurrences_subject ON decisions_occurrences (subject_kind, subject_id, arrived DESC, id DESC)",
        "CREATE INDEX decisions_occurrences_status ON decisions_occurrences (point, status)",
        "CREATE INDEX decisions_occurrences_review ON decisions_occurrences (point, arrived, id) WHERE review_pending",
        "CREATE INDEX decisions_occurrences_review_all ON decisions_occurrences (arrived, id) WHERE review_pending",
        "CREATE INDEX decisions_occurrences_point ON decisions_occurrences (point, id)",
        "CREATE INDEX decisions_occurrences_pending ON decisions_occurrences (point, arrived, id) WHERE status = 'pending'",
        "CREATE INDEX decisions_occurrences_set_aside ON decisions_occurrences (set_aside_at, id) WHERE set_aside_at IS NOT NULL",
        "CREATE TABLE decisions_entries (occurrence_id text COLLATE \"C\" NOT NULL REFERENCES decisions_occurrences (id), seq integer NOT NULL CHECK (seq >= 1), previous integer GENERATED ALWAYS AS (NULLIF(seq - 1, 0)) STORED, at timestamptz NOT NULL, kind text NOT NULL, event text NOT NULL, CONSTRAINT decisions_entries_pkey PRIMARY KEY (occurrence_id, seq), CONSTRAINT decisions_entries_no_gap FOREIGN KEY (occurrence_id, previous) REFERENCES decisions_entries (occurrence_id, seq), CONSTRAINT decisions_entries_kind CHECK (kind IN ('attempt_failed', 'expected', 'recommended', 'informed', 'policy_applied', 'opened', 'expanded', 'noted', 'decided', 'verdict_refused', 'reviewed', 'held', 'withdrawn', 'released', 'effected', 'refused', 'expired', 'assessed')))",
        "CREATE UNIQUE INDEX decisions_entries_one_release ON decisions_entries (occurrence_id) WHERE kind = 'released'",
        "CREATE FUNCTION decisions_entries_append_only() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION USING ERRCODE = 'restrict_violation', MESSAGE = 'decisions_entries is append-only', CONSTRAINT = 'decisions_entries_append_only'; END $$",
        "CREATE TRIGGER decisions_entries_append_only BEFORE UPDATE OR DELETE OR TRUNCATE ON decisions_entries FOR EACH STATEMENT EXECUTE FUNCTION decisions_entries_append_only()",
        "CREATE TABLE decisions_awaiting (occurrence_id text COLLATE \"C\" NOT NULL REFERENCES decisions_occurrences (id), set_name text NOT NULL, point text NOT NULL, due_order timestamptz NOT NULL, arrived timestamptz NOT NULL, may_not_decide text[] NOT NULL, PRIMARY KEY (occurrence_id, set_name))",
        "CREATE INDEX decisions_awaiting_queue ON decisions_awaiting (set_name, due_order, arrived, occurrence_id)",
        "CREATE INDEX decisions_awaiting_point_queue ON decisions_awaiting (set_name, point, due_order, arrived, occurrence_id)",
        "CREATE TABLE decisions_wakes (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, point text NOT NULL, occurrence_id text NOT NULL, at timestamptz NOT NULL, job_id bigint, set_aside_at timestamptz, set_aside_reason text, CONSTRAINT decisions_wakes_set_aside CHECK ((set_aside_at IS NULL) = (set_aside_reason IS NULL)))",
        "CREATE UNIQUE INDEX decisions_wakes_pending ON decisions_wakes (point, occurrence_id, at) WHERE set_aside_at IS NULL",
        "CREATE TABLE decisions_settled (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, point text NOT NULL, occurrence_id text COLLATE \"C\" NOT NULL, admitted_at timestamptz NOT NULL DEFAULT date_trunc('milliseconds', clock_timestamp()), admitted_xid xid8 NOT NULL DEFAULT pg_current_xact_id(), job_id bigint, delivered_at timestamptz, set_aside_at timestamptz, set_aside_reason text, CONSTRAINT decisions_settled_once UNIQUE (point, occurrence_id), CONSTRAINT decisions_settled_set_aside CHECK ((set_aside_at IS NULL) = (set_aside_reason IS NULL)))",
        "CREATE INDEX decisions_settled_point ON decisions_settled (point, admitted_xid, id)",
        "CREATE FUNCTION decisions_load(p_id text, p_lock_timeout text) RETURNS TABLE (seq integer, at_ms bigint, kind text, event text) LANGUAGE plpgsql VOLATILE AS $$ BEGIN IF current_setting('transaction_isolation') <> 'read committed' THEN RAISE EXCEPTION USING ERRCODE = 'invalid_transaction_state', MESSAGE = 'decisions requires READ COMMITTED; this transaction is ' || current_setting('transaction_isolation'); END IF; IF p_lock_timeout IS NOT NULL THEN PERFORM set_config('lock_timeout', p_lock_timeout, true); END IF; PERFORM 1 FROM decisions_occurrences o WHERE o.id = p_id FOR UPDATE; IF NOT FOUND THEN PERFORM pg_advisory_xact_lock(hashtextextended('decisions-occurrence:' || p_id, 0)); PERFORM 1 FROM decisions_occurrences o WHERE o.id = p_id FOR UPDATE; IF NOT FOUND THEN RETURN; END IF; END IF; RETURN QUERY SELECT e.seq, decisions_ms(e.at), e.kind, e.event FROM decisions_entries e WHERE e.occurrence_id = p_id ORDER BY e.seq; END $$",
        "CREATE FUNCTION decisions_append(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[]) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ DECLARE v_last integer := p_seqs[array_upper(p_seqs, 1)]; v_found boolean; v_set_aside boolean := false; p_due timestamptz := decisions_at(p_due_ms); p_arrived timestamptz := decisions_at(p_arrived_ms); BEGIN IF coalesce(p_seqs[1] = 1, false) THEN INSERT INTO decisions_occurrences (id, point, subject_kind, subject_id, status, awaiting, approved, may_not_decide, due, arrived, review_pending, last_seq) VALUES (p_id, p_point, p_subject_kind, p_subject_id, p_status, p_awaiting, p_approved, p_may_not_decide, p_due, p_arrived, p_review, v_last); ELSE UPDATE decisions_occurrences SET point = p_point, subject_kind = p_subject_kind, subject_id = p_subject_id, status = p_status, awaiting = p_awaiting, approved = p_approved, may_not_decide = p_may_not_decide, due = p_due, arrived = p_arrived, review_pending = p_review, last_seq = coalesce(v_last, last_seq), updated_at = clock_timestamp() WHERE id = p_id RETURNING set_aside_at IS NOT NULL, last_seq INTO v_set_aside, v_last; v_found := FOUND; IF NOT v_found AND array_length(p_seqs, 1) IS NULL THEN RETURN NULL; END IF; END IF; INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event) SELECT p_id, u.seq, decisions_at(u.at_ms), u.kind, u.event FROM unnest(p_seqs, p_ats_ms, p_kinds, p_events) AS u (seq, at_ms, kind, event); DELETE FROM decisions_awaiting a WHERE a.occurrence_id = p_id AND (v_set_aside OR NOT (a.set_name = ANY (p_awaiting))); IF NOT coalesce(v_set_aside, false) THEN INSERT INTO decisions_awaiting (occurrence_id, set_name, point, due_order, arrived, may_not_decide) SELECT DISTINCT p_id, s, p_point, coalesce(p_due, 'infinity'::timestamptz), p_arrived, p_may_not_decide FROM unnest(p_awaiting) AS s ON CONFLICT (occurrence_id, set_name) DO UPDATE SET due_order = EXCLUDED.due_order, arrived = EXCLUDED.arrived, may_not_decide = EXCLUDED.may_not_decide; END IF; PERFORM pg_notify('decisions_changed', json_build_object('id', p_id, 'point', p_point, 'status', p_status, 'seq', v_last)::text); RETURN v_last; END $$",
        "INSERT INTO decisions_schema_migrations (version) VALUES (1)",
      ],
      down: [
        lock,
        "DROP FUNCTION decisions_append(text, text, text, text, text, text[], text[], text[], bigint, bigint, boolean, integer[], bigint[], text[], text[])",
        "DROP FUNCTION decisions_load(text, text)",
        "DROP TABLE decisions_settled",
        "DROP TABLE decisions_wakes",
        "DROP TABLE decisions_awaiting",
        "DROP TABLE decisions_entries",
        "DROP FUNCTION decisions_entries_append_only()",
        "DROP TABLE decisions_occurrences",
        "DROP FUNCTION decisions_ms(timestamptz)",
        "DROP FUNCTION decisions_at(bigint)",
        "DROP TABLE decisions_schema_migrations",
      ],
    ),
    // Version 2: occurrences proposed together as a bundle. Two nullable
    // columns (a catalog change, no rewrite), their check `NOT VALID` (it
    // holds for every row written from now on, and every row before has
    // neither column), a partial index for `members`, and an append that
    // writes them. The version 1 append stays, so a node still on the
    // previous release keeps writing during a rolling deploy; it leaves
    // the columns as they are, and it never writes a bundle.
    Migration(
      version: 2,
      file: "20261127000000-decisions_postgres_v2.sql",
      up: [
        lock,
        add_bundle_columns,
        add_bundle_check,
        add_bundle_index,
        add_bundle_append,
        "INSERT INTO decisions_schema_migrations (version) VALUES (2)",
      ],
      down: [
        lock,
        drop_bundle_append,
        drop_bundle_index,
        drop_bundle_check,
        drop_bundle_columns,
        "DELETE FROM decisions_schema_migrations WHERE version = 2",
      ],
    ),
    // Version 3: no head has a bundle. Since core 0.4 a bundle is one
    // occurrence whose output is a list, so the columns, their check, their
    // index and the append that wrote them go. The append that remains is
    // version 1's, of fifteen arguments, which never named the columns and
    // is the one the store calls; it works at every schema version, so a
    // node of this release writes before and after this step. A node of an
    // earlier release calls the append this step drops: upgrade every node
    // before applying it. Dropping the columns is a catalog change and
    // rewrites nothing.
    Migration(
      version: 3,
      file: "20261203000000-decisions_postgres_v3.sql",
      up: [
        lock,
        drop_bundle_append,
        drop_bundle_index,
        drop_bundle_check,
        drop_bundle_columns,
        "INSERT INTO decisions_schema_migrations (version) VALUES (3)",
      ],
      down: [
        lock,
        add_bundle_columns,
        add_bundle_check,
        add_bundle_index,
        add_bundle_append,
        "DELETE FROM decisions_schema_migrations WHERE version = 3",
      ],
    ),
    // Version 4: the entry kinds of the bundle's hand-over and return (ADR
    // 0078). The check is replaced by one over the twenty kinds; no row is
    // read or rewritten.
    //
    // The new check is added `NOT VALID` and this step does not validate
    // it. That is safe: `NOT VALID` only says that PostgreSQL has not
    // scanned the rows already there, and every one of them passed the
    // check this step drops, which admitted a subset of the same kinds, so
    // none can fail the wider one. Every row written from now on is checked
    // as under a validated constraint. Validating here would scan the whole
    // of `decisions_entries`, the largest table, in this transaction, which
    // still holds the `ACCESS EXCLUSIVE` lock its `DROP CONSTRAINT` took:
    // no append could run until the scan ended. Nothing reads the
    // constraint's validity; an operator who wants it marked valid runs
    // `ALTER TABLE decisions_entries VALIDATE CONSTRAINT
    // decisions_entries_kind` in a transaction of its own, where it takes
    // only `SHARE UPDATE EXCLUSIVE` and blocks no write.
    // `the_widened_kind_check_holds_without_being_validated_test` shows
    // each of these.
    Migration(
      version: 4,
      file: "20261203010000-decisions_postgres_v4.sql",
      up: [
        lock,
        "ALTER TABLE decisions_entries DROP CONSTRAINT decisions_entries_kind",
        kind_check(kinds_v4),
        "INSERT INTO decisions_schema_migrations (version) VALUES (4)",
      ],
      down: [
        lock,
        "ALTER TABLE decisions_entries DROP CONSTRAINT decisions_entries_kind",
        kind_check(kinds_v1),
        "DELETE FROM decisions_schema_migrations WHERE version = 4",
      ],
    ),
    // Version 5: the head keeps how the record ended (`ended`, set exactly
    // when the status is `expired`), how many
    // attempts failed and the last one's cause, so that a store's reads
    // tell the endings apart without decoding an entry (ADR 0092). Three
    // columns added as a catalog change, and an append of eighteen
    // arguments that writes them, which this release calls: migrate before
    // a node of this release starts.
    //
    // A head written before this step reads its three columns as NULL, 0
    // and NULL until a node of this release writes its record again. Its
    // status column is
    // right whatever they say, so no record reads as open that has ended;
    // only `ended`, `attempts` and `last_failure` are missing on such a
    // head, and no verb reads them (the desk folds the entries). Version
    // 1's append stays, so a node of the previous release keeps running
    // until the release's fence; it is replaced so that a head such a node
    // writes reads the same way, unknown, and never keeps an ending its
    // new status contradicts. The step sets a lock timeout first: the
    // earlier steps took their locks without one.
    //
    // The release's backfill fills every head whose three columns are
    // unknown, those written before this step and those the old append
    // writes after it.
    Migration(
      version: 5,
      file: "20261206000000-decisions_postgres_v5.sql",
      up: [
        lock,
        step_lock_timeout,
        add_ending_columns,
        add_ending_append,
        reset_old_append,
        "INSERT INTO decisions_schema_migrations (version) VALUES (5)",
      ],
      down: [
        lock,
        step_lock_timeout,
        restore_old_append,
        drop_ending_append,
        drop_ending_columns,
        "DELETE FROM decisions_schema_migrations WHERE version = 5",
      ],
    ),
  ]
}
