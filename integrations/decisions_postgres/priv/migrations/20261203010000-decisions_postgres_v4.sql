--- migration:up

SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l;

ALTER TABLE decisions_entries DROP CONSTRAINT decisions_entries_kind;

ALTER TABLE decisions_entries ADD CONSTRAINT decisions_entries_kind CHECK (kind IN ('attempt_failed', 'expected', 'recommended', 'informed', 'policy_applied', 'opened', 'expanded', 'noted', 'decided', 'verdict_refused', 'reviewed', 'held', 'withdrawn', 'released', 'effected', 'refused', 'expired', 'assessed', 'handed_over', 'returned')) NOT VALID;

INSERT INTO decisions_schema_migrations (version) VALUES (4);

--- migration:down

SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l;

ALTER TABLE decisions_entries DROP CONSTRAINT decisions_entries_kind;

ALTER TABLE decisions_entries ADD CONSTRAINT decisions_entries_kind CHECK (kind IN ('attempt_failed', 'expected', 'recommended', 'informed', 'policy_applied', 'opened', 'expanded', 'noted', 'decided', 'verdict_refused', 'reviewed', 'held', 'withdrawn', 'released', 'effected', 'refused', 'expired', 'assessed')) NOT VALID;

DELETE FROM decisions_schema_migrations WHERE version = 4;

--- migration:end
