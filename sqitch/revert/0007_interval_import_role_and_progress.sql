-- Revert flows:0007_interval_import_role_and_progress from pg
--
-- Revert myenergy-db's 0035 (sync_and_price_month and its grant) first:
-- DROP ROLE fails while interval_import still holds privileges there.
-- Drops the progress table and its history.

BEGIN;

DROP POLICY IF EXISTS interval_import_select ON flows.escos;

DROP PROCEDURE IF EXISTS flows.refresh_interval_aggregates(interval);
DROP FUNCTION IF EXISTS flows.interval_aggregates_refresh_poll(timestamptz);

SELECT public.delete_job(j.job_id)
FROM timescaledb_information.jobs j
WHERE j.proc_schema = 'flows'
  AND j.proc_name = 'interval_aggregates_refresh_job';

DROP PROCEDURE IF EXISTS flows.interval_aggregates_refresh_job(integer, jsonb);

DROP TABLE IF EXISTS flows.interval_import_progress;
DROP FUNCTION IF EXISTS flows.interval_import_progress_check_request();

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'interval_import') THEN
        REVOKE ALL ON TABLE flows.register_interval_hh FROM interval_import;
        REVOKE ALL ON TABLE flows.meter_registers FROM interval_import;
        REVOKE ALL ON TABLE flows.meter_registry FROM interval_import;
        REVOKE ALL ON TABLE flows.escos FROM interval_import;
        REVOKE ALL ON TABLE flows.circuit_interval_monthly FROM interval_import;
        REVOKE ALL ON SCHEMA flows FROM interval_import;
        DROP ROLE interval_import;
    END IF;
END
$$;

COMMIT;
