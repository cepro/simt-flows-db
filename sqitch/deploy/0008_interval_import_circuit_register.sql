-- Deploy flows:0008_interval_import_circuit_register to pg
-- requires: 0007_interval_import_role_and_progress
--
-- Follow-up to 0007 for the scheduled interval import (pythonutils
-- IntervalsImportProcess/design-scheduled-import-fly.md):
--
--   1. interval_import may read flows.circuit_register. Melt picks a replaced
--      meter's register by its circuit range (pythonutils #16, #17), and the
--      runner checks that every staged row's register is mapped to a circuit
--      at that timestamp. circuit_register has no row-level security, so a
--      plain grant is enough.
--   2. Column comments: requests are ordered by detail.requested_at (the box's
--      request.json created_at), not by the row's created_at, which the abandon
--      command can write later than the request was made. image_digest is
--      always an image digest now (laptop production runs use the pinned image),
--      and is NULL only on a request row written before any attempt.

BEGIN;

GRANT SELECT ON TABLE flows.circuit_register TO interval_import;

COMMENT ON COLUMN flows.interval_import_progress.created_at IS
    'When the row was inserted. Not the request time: order requests for the same month by detail->>''requested_at'' on the request row (the box''s request.json created_at).';
COMMENT ON COLUMN flows.interval_import_progress.image_digest IS
    'Digest of the image that ran the attempt (scheduled worker or a laptop running the pinned image). NULL only on a request row written before any attempt, e.g. by the abandon command.';

COMMIT;
