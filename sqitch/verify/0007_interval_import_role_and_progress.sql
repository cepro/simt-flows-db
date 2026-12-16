-- Verify flows:0007_interval_import_role_and_progress on pg

BEGIN;

SELECT request_id, month, site, stage, status, detail, snapshot_digest,
       image_digest, created_at, updated_at
FROM flows.interval_import_progress
WHERE FALSE;

DO $$
DECLARE
    r record;
BEGIN
    -- the role: login, nothing else, member of nothing
    SELECT * INTO r FROM pg_catalog.pg_roles WHERE rolname = 'interval_import';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'role interval_import is missing';
    END IF;
    IF NOT r.rolcanlogin OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole
       OR r.rolreplication OR r.rolbypassrls THEN
        RAISE EXCEPTION 'role interval_import must be LOGIN with no other attributes';
    END IF;
    IF EXISTS (SELECT FROM pg_catalog.pg_auth_members m
               JOIN pg_catalog.pg_roles g ON g.oid = m.roleid
               WHERE m.member = r.oid) THEN
        RAISE EXCEPTION 'role interval_import must not be a member of any role';
    END IF;

    -- the refresh: procedure, poll function and a paused job
    IF to_regprocedure('flows.refresh_interval_aggregates(interval)') IS NULL
       OR to_regprocedure('flows.interval_aggregates_refresh_poll(timestamptz)') IS NULL
       OR to_regprocedure('flows.interval_aggregates_refresh_job(integer, jsonb)') IS NULL THEN
        RAISE EXCEPTION 'refresh procedure, poll function or job procedure missing';
    END IF;
    IF (SELECT count(*) FROM timescaledb_information.jobs j
        WHERE j.proc_schema = 'flows'
          AND j.proc_name = 'interval_aggregates_refresh_job') <> 1 THEN
        RAISE EXCEPTION 'expected exactly one flows.interval_aggregates_refresh_job job';
    END IF;

    -- grants: exactly what the job needs. Each required privilege is checked
    -- on its own: a comma-separated list is true if ANY of them is held.
    IF NOT has_table_privilege('interval_import', 'flows.register_interval_hh', 'SELECT')
       OR NOT has_table_privilege('interval_import', 'flows.register_interval_hh', 'INSERT')
       OR NOT has_table_privilege('interval_import', 'flows.register_interval_hh', 'UPDATE')
       OR has_table_privilege('interval_import', 'flows.register_interval_hh', 'DELETE')
       OR has_table_privilege('interval_import', 'flows.register_interval_hh', 'TRUNCATE') THEN
        RAISE EXCEPTION 'interval_import: wrong privileges on flows.register_interval_hh';
    END IF;
    IF NOT has_table_privilege('interval_import', 'flows.interval_import_progress', 'SELECT')
       OR NOT has_table_privilege('interval_import', 'flows.interval_import_progress', 'INSERT')
       OR NOT has_table_privilege('interval_import', 'flows.interval_import_progress', 'UPDATE')
       OR has_table_privilege('interval_import', 'flows.interval_import_progress', 'DELETE')
       OR has_table_privilege('interval_import', 'flows.interval_import_progress', 'TRUNCATE') THEN
        RAISE EXCEPTION 'interval_import: wrong privileges on flows.interval_import_progress';
    END IF;
    IF NOT has_table_privilege('interval_import', 'flows.meter_registers', 'SELECT')
       OR NOT has_table_privilege('interval_import', 'flows.meter_registry', 'SELECT')
       OR NOT has_table_privilege('interval_import', 'flows.escos', 'SELECT')
       OR NOT has_table_privilege('interval_import', 'flows.circuit_interval_monthly', 'SELECT') THEN
        RAISE EXCEPTION 'interval_import: missing SELECT on a table it reads';
    END IF;
    IF has_table_privilege('interval_import', 'flows.meter_registers', 'INSERT, UPDATE, DELETE')
       OR has_table_privilege('interval_import', 'flows.meter_registry', 'INSERT, UPDATE, DELETE')
       OR has_table_privilege('interval_import', 'flows.escos', 'INSERT, UPDATE, DELETE') THEN
        RAISE EXCEPTION 'interval_import: must only read the registry tables';
    END IF;
    IF has_schema_privilege('interval_import', 'flows', 'CREATE') THEN
        RAISE EXCEPTION 'interval_import must not have CREATE on schema flows';
    END IF;
    IF NOT has_function_privilege('interval_import', 'flows.refresh_interval_aggregates(interval)', 'EXECUTE')
       OR NOT has_function_privilege('interval_import', 'flows.interval_aggregates_refresh_poll(timestamptz)', 'EXECUTE') THEN
        RAISE EXCEPTION 'interval_import: missing EXECUTE on the refresh';
    END IF;
    IF has_function_privilege('flows', 'flows.interval_aggregates_refresh_poll(timestamptz)', 'EXECUTE')
       OR has_function_privilege('grafanareader', 'flows.interval_aggregates_refresh_poll(timestamptz)', 'EXECUTE')
       OR has_function_privilege('interval_import', 'flows.interval_aggregates_refresh_job(integer, jsonb)', 'EXECUTE') THEN
        RAISE EXCEPTION 'refresh poll / job must not be executable by other roles';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_policies p
                   WHERE p.schemaname = 'flows' AND p.tablename = 'escos'
                     AND p.policyname = 'interval_import_select') THEN
        RAISE EXCEPTION 'policy interval_import_select on flows.escos is missing';
    END IF;
END
$$;

ROLLBACK;
