--- migration:up

SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l;

SET LOCAL lock_timeout = '5s';

ALTER TABLE decisions_occurrences ADD COLUMN ended text, ADD COLUMN attempts integer, ADD COLUMN last_failure text, ADD COLUMN trigger_kind text, ADD COLUMN trigger_id text;

CREATE INDEX decisions_occurrences_expectations ON decisions_occurrences (point, (coalesce(due, 'infinity'::timestamptz)), id) WHERE status = 'pending';

CREATE FUNCTION decisions_append_v5(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[], p_ended text, p_attempts integer, p_last_failure text) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ DECLARE v_last integer := p_seqs[array_upper(p_seqs, 1)]; v_found boolean; v_set_aside boolean := false; p_due timestamptz := decisions_at(p_due_ms); p_arrived timestamptz := decisions_at(p_arrived_ms); BEGIN IF coalesce(p_seqs[1] = 1, false) THEN INSERT INTO decisions_occurrences (id, point, subject_kind, subject_id, status, awaiting, approved, may_not_decide, due, arrived, review_pending, last_seq, ended, attempts, last_failure, trigger_kind, trigger_id) VALUES (p_id, p_point, p_subject_kind, p_subject_id, p_status, p_awaiting, p_approved, p_may_not_decide, p_due, p_arrived, p_review, v_last, p_ended, p_attempts, p_last_failure, p_events[1]::json -> 'trigger' ->> 'kind', p_events[1]::json -> 'trigger' ->> 'id'); ELSE UPDATE decisions_occurrences SET point = p_point, subject_kind = p_subject_kind, subject_id = p_subject_id, status = p_status, awaiting = p_awaiting, approved = p_approved, may_not_decide = p_may_not_decide, due = p_due, arrived = p_arrived, review_pending = p_review, ended = p_ended, attempts = p_attempts, last_failure = p_last_failure, last_seq = coalesce(v_last, last_seq), updated_at = clock_timestamp() WHERE id = p_id RETURNING set_aside_at IS NOT NULL, last_seq INTO v_set_aside, v_last; v_found := FOUND; IF NOT v_found AND array_length(p_seqs, 1) IS NULL THEN RETURN NULL; END IF; END IF; INSERT INTO decisions_entries (occurrence_id, seq, at, kind, event) SELECT p_id, u.seq, decisions_at(u.at_ms), u.kind, u.event FROM unnest(p_seqs, p_ats_ms, p_kinds, p_events) AS u (seq, at_ms, kind, event); DELETE FROM decisions_awaiting a WHERE a.occurrence_id = p_id AND (v_set_aside OR NOT (a.set_name = ANY (p_awaiting))); IF NOT coalesce(v_set_aside, false) THEN INSERT INTO decisions_awaiting (occurrence_id, set_name, point, due_order, arrived, may_not_decide) SELECT DISTINCT p_id, s, p_point, coalesce(p_due, 'infinity'::timestamptz), p_arrived, p_may_not_decide FROM unnest(p_awaiting) AS s ON CONFLICT (occurrence_id, set_name) DO UPDATE SET due_order = EXCLUDED.due_order, arrived = EXCLUDED.arrived, may_not_decide = EXCLUDED.may_not_decide; END IF; PERFORM pg_notify('decisions_changed', json_build_object('id', p_id, 'point', p_point, 'status', p_status, 'seq', v_last)::text); RETURN v_last; END $$;

ALTER FUNCTION decisions_load(text, text) RENAME TO decisions_load_v5;

CREATE FUNCTION decisions_load(p_id text, p_lock_timeout text) RETURNS TABLE (seq integer, at_ms bigint, kind text, event text) LANGUAGE plpgsql VOLATILE AS $$ BEGIN RAISE EXCEPTION USING ERRCODE = 'object_not_in_prerequisite_state', MESSAGE = 'decisions_postgres schema version 5 serves decisions 0.6: upgrade this node to decisions 0.6 and decisions_postgres 0.6'; END $$;

CREATE OR REPLACE FUNCTION decisions_append(p_id text, p_point text, p_subject_kind text, p_subject_id text, p_status text, p_awaiting text[], p_approved text[], p_may_not_decide text[], p_due_ms bigint, p_arrived_ms bigint, p_review boolean, p_seqs integer[], p_ats_ms bigint[], p_kinds text[], p_events text[]) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$ BEGIN RAISE EXCEPTION USING ERRCODE = 'object_not_in_prerequisite_state', MESSAGE = 'decisions_postgres schema version 5 serves decisions 0.6: upgrade this node to decisions 0.6 and decisions_postgres 0.6'; END $$;

INSERT INTO decisions_schema_migrations (version) VALUES (5);

--- migration:down

SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l;

DO $$ BEGIN RAISE EXCEPTION USING ERRCODE = 'object_not_in_prerequisite_state', MESSAGE = 'decisions_postgres schema version 5 cannot be undone: decisions 0.6 has no rollback to 0.5'; END $$;

--- migration:end
