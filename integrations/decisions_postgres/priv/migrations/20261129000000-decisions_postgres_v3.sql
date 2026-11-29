--- migration:up

SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l;

ALTER TABLE decisions_entries DROP CONSTRAINT decisions_entries_kind;

ALTER TABLE decisions_entries ADD CONSTRAINT decisions_entries_kind CHECK (kind IN ('attempt_failed', 'expected', 'recommended', 'informed', 'policy_applied', 'opened', 'expanded', 'noted', 'decided', 'revised', 'verdict_refused', 'reviewed', 'held', 'withdrawn', 'released', 'effected', 'refused', 'expired', 'assessed')) NOT VALID;

ALTER TABLE decisions_occurrences DROP CONSTRAINT decisions_occurrences_bundle;

ALTER TABLE decisions_occurrences ADD CONSTRAINT decisions_occurrences_bundle CHECK ((bundle_size IS NULL OR bundle_key IS NOT NULL) AND (bundle_size IS NULL OR bundle_size >= 1) AND (bundle_key IS NULL OR octet_length(bundle_key) <= 255)) NOT VALID;

INSERT INTO decisions_schema_migrations (version) VALUES (3);

--- migration:down

SELECT true FROM (SELECT pg_advisory_xact_lock(hashtextextended('decisions-postgres-migrate', 0))) AS l;

ALTER TABLE decisions_occurrences DROP CONSTRAINT decisions_occurrences_bundle;

ALTER TABLE decisions_occurrences ADD CONSTRAINT decisions_occurrences_bundle CHECK ((bundle_key IS NULL) = (bundle_size IS NULL) AND (bundle_size IS NULL OR bundle_size >= 1) AND (bundle_key IS NULL OR octet_length(bundle_key) <= 255)) NOT VALID;

ALTER TABLE decisions_entries DROP CONSTRAINT decisions_entries_kind;

ALTER TABLE decisions_entries ADD CONSTRAINT decisions_entries_kind CHECK (kind IN ('attempt_failed', 'expected', 'recommended', 'informed', 'policy_applied', 'opened', 'expanded', 'noted', 'decided', 'verdict_refused', 'reviewed', 'held', 'withdrawn', 'released', 'effected', 'refused', 'expired', 'assessed')) NOT VALID;

DELETE FROM decisions_schema_migrations WHERE version = 3;

--- migration:end
