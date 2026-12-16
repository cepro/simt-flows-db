-- Revert flows:0008_interval_import_circuit_register from pg

BEGIN;

REVOKE SELECT ON TABLE flows.circuit_register FROM interval_import;

COMMENT ON COLUMN flows.interval_import_progress.created_at IS
    'When the row was first written. The request row''s created_at orders requests for the same month (which is newer).';
COMMENT ON COLUMN flows.interval_import_progress.image_digest IS
    'Digest of the image that wrote the row; NULL for laptop runs.';

COMMIT;
