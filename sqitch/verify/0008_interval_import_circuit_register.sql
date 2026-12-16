-- Verify flows:0008_interval_import_circuit_register on pg

BEGIN;

DO $$
BEGIN
    IF NOT has_table_privilege('interval_import', 'flows.circuit_register', 'SELECT')
       OR has_table_privilege('interval_import', 'flows.circuit_register', 'INSERT')
       OR has_table_privilege('interval_import', 'flows.circuit_register', 'UPDATE')
       OR has_table_privilege('interval_import', 'flows.circuit_register', 'DELETE')
       OR has_table_privilege('interval_import', 'flows.circuit_register', 'TRUNCATE') THEN
        RAISE EXCEPTION 'interval_import: expected SELECT only on flows.circuit_register';
    END IF;
    IF col_description('flows.interval_import_progress'::regclass,
                       (SELECT attnum FROM pg_catalog.pg_attribute
                        WHERE attrelid = 'flows.interval_import_progress'::regclass
                          AND attname = 'created_at')) NOT LIKE '%requested_at%' THEN
        RAISE EXCEPTION 'interval_import_progress.created_at comment not updated';
    END IF;
END
$$;

ROLLBACK;
