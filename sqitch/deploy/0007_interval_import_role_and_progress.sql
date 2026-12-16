-- Deploy flows:0007_interval_import_role_and_progress to pg
--
-- DB side of the scheduled monthly interval import (cepro/pythonutils
-- IntervalsImportProcess/design-scheduled-import-fly.md, "Locking, progress
-- and retries" and open item 2; cepro/pythonutils#10):
--
--   1. interval_import: a dedicated login role for the import job, holding only
--      what the job needs. No password here: it is set outside the migrations
--      (ALTER ROLE interval_import PASSWORD ...) and kept in the job's secrets.
--   2. flows.interval_import_progress: one row per request and stage, so a
--      retry can carry on from the stage where the last attempt stopped.
--   3. CALL flows.refresh_interval_aggregates(): the refresh that
--      IntervalsImportProcess/refresh-timescale.sh runs today (the
--      missing-rows view, then circuit_interval_hh, _daily, _monthly), callable
--      by interval_import, which does not own the aggregates.
--
-- Why the refresh is a procedure that hands off to a Timescale job:
-- refresh_continuous_aggregate() needs the aggregate's owner, and it can't run
-- in a function, a SECURITY DEFINER procedure or a procedure with a SET clause
-- ("cannot be executed from a function"; checked on timescaledb 2.32 / pg17).
-- So no SECURITY DEFINER wrapper can refresh on the caller's behalf, and giving
-- interval_import ownership of the aggregates would also give it DDL on them.
-- Instead:
--   * flows.interval_aggregates_refresh_job(job_id, config) is a Timescale job
--     owned by the admin role, unscheduled (paused) until asked for. The
--     scheduler runs it as its owner, in a context where the refresh is allowed;
--   * flows.interval_aggregates_refresh_poll(since) is SECURITY DEFINER: it
--     asks for a run (starts the paused job now) and reports on the first run
--     that started at or after `since`. It can only start that one job;
--   * flows.refresh_interval_aggregates(timeout) is a plain (invoker)
--     procedure: it polls, commits so the scheduler sees the request, and
--     returns once a run that started after the call has finished. It raises
--     if that run failed or the timeout passes.
-- So for the caller it is synchronous. Call it outside a transaction block
-- (autocommit), as refresh_continuous_aggregate() itself must be.
--
-- Under the native-Postgres change request (docs/CR-2026-08), the three
-- aggregates become plain materialized views, which a SECURITY DEFINER function
-- can refresh directly. Then the job and the poll function go, and the
-- procedure's body becomes one call to such a function; callers keep
-- CALL flows.refresh_interval_aggregates().

BEGIN;

--
-- 1. The role
--

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'interval_import') THEN
        -- LOGIN only: no SUPERUSER, CREATEDB, CREATEROLE, REPLICATION or
        -- BYPASSRLS (all default to off). verify checks them.
        CREATE ROLE interval_import LOGIN;
    END IF;
END
$$;

COMMENT ON ROLE interval_import IS
    'Scheduled monthly interval import (pythonutils IntervalsImportProcess): writes flows.register_interval_hh and flows.interval_import_progress, refreshes the interval aggregates and prices the month only through owner-defined functions. Password set outside the migrations.';

--
-- 2. The progress table
--

CREATE TABLE flows.interval_import_progress (
    request_id      text        NOT NULL,
    month           date        NOT NULL,
    site            text        NOT NULL DEFAULT '-',
    stage           text        NOT NULL,
    status          text        NOT NULL,
    detail          jsonb,
    snapshot_digest text        NOT NULL,
    image_digest    text,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT interval_import_progress_pkey PRIMARY KEY (request_id, site, stage),
    CONSTRAINT interval_import_progress_request_id_check
        CHECK (request_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'),
    CONSTRAINT interval_import_progress_month_check
        CHECK (month = date_trunc('month', month)::date),
    CONSTRAINT interval_import_progress_site_check
        CHECK (site = '-' OR site ~ '^[a-z0-9_]{1,32}$'),
    CONSTRAINT interval_import_progress_stage_check
        CHECK (stage IN ('request',
                         'prepare', 'outputs_staged', 'import', 'verify',
                         'refresh', 'priced', 'receipt')),
    -- per-site stages name a site; per-request stages use '-'
    CONSTRAINT interval_import_progress_stage_site_check
        CHECK ((stage IN ('prepare', 'outputs_staged', 'import', 'verify')) = (site <> '-')),
    -- superseded / abandoned are outcomes of a whole request
    CONSTRAINT interval_import_progress_status_check
        CHECK (status IN ('started', 'done', 'failed')
               OR (stage = 'request' AND status IN ('superseded', 'abandoned'))),
    CONSTRAINT interval_import_progress_snapshot_digest_check
        CHECK (snapshot_digest <> ''),
    CONSTRAINT interval_import_progress_image_digest_check
        CHECK (image_digest IS NULL OR image_digest <> '')
);

ALTER TABLE flows.interval_import_progress OWNER TO :"adminrole";

CREATE INDEX interval_import_progress_month_idx
    ON flows.interval_import_progress USING btree (month, stage, status);

COMMENT ON TABLE flows.interval_import_progress IS
    'Scheduled interval import: one row per request and stage (per site for prepare, outputs_staged, import, verify; site ''-'' for request, refresh, priced, receipt). Written by the import runner under its advisory lock. See pythonutils IntervalsImportProcess/design-scheduled-import-fly.md, "Locking, progress and retries".';
COMMENT ON COLUMN flows.interval_import_progress.request_id IS
    'Immutable request id from the box (request.json id).';
COMMENT ON COLUMN flows.interval_import_progress.month IS
    'Target month, first of the month.';
COMMENT ON COLUMN flows.interval_import_progress.site IS
    'Site (sites.tsv site, e.g. wlce) for per-site stages; ''-'' for per-request stages.';
COMMENT ON COLUMN flows.interval_import_progress.stage IS
    'request: the request as a whole (first recorded on its first attempt; its status is the outcome: started, done, superseded, abandoned). Per site: prepare, outputs_staged, import, verify. Per request: refresh, priced, receipt.';
COMMENT ON COLUMN flows.interval_import_progress.status IS
    'started, done or failed; for the request stage also superseded or abandoned.';
COMMENT ON COLUMN flows.interval_import_progress.detail IS
    'Free-form JSON: e.g. trigger and requested_at on the request row, staged key and row counts, output sha256s, unpriced customers, error text.';
COMMENT ON COLUMN flows.interval_import_progress.snapshot_digest IS
    'request.json snapshot_digest. Every row of a request carries the same digest (enforced by trigger).';
COMMENT ON COLUMN flows.interval_import_progress.image_digest IS
    'Digest of the image that wrote the row; NULL for laptop runs.';
COMMENT ON COLUMN flows.interval_import_progress.created_at IS
    'When the row was first written. The request row''s created_at orders requests for the same month (which is newer).';

CREATE TRIGGER interval_import_progress_updated_at
    BEFORE UPDATE ON flows.interval_import_progress
    FOR EACH ROW EXECUTE FUNCTION flows.updated_at_now();

-- A request id is immutable: every row for it has the same month and snapshot
-- digest. Stops a retry with a different snapshot from carrying on another
-- request's progress.
--   * UPDATE (including INSERT ... ON CONFLICT DO UPDATE): a row's request_id,
--     month and snapshot_digest never change. Checked against the row itself,
--     so it also holds when the request row is the only row so far.
--   * INSERT: the new row must match the request's other rows.
CREATE FUNCTION flows.interval_import_progress_check_request() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    v_month  date;
    v_digest text;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (NEW.request_id, NEW.month, NEW.snapshot_digest)
           IS DISTINCT FROM (OLD.request_id, OLD.month, OLD.snapshot_digest) THEN
            RAISE EXCEPTION 'interval_import_progress: request % is recorded for month % with snapshot digest %; got request % month % and digest %',
                OLD.request_id, OLD.month, OLD.snapshot_digest,
                NEW.request_id, NEW.month, NEW.snapshot_digest
                USING ERRCODE = 'integrity_constraint_violation';
        END IF;
        RETURN NEW;
    END IF;

    SELECT p.month, p.snapshot_digest INTO v_month, v_digest
    FROM flows.interval_import_progress p
    WHERE p.request_id = NEW.request_id
      AND (p.site, p.stage) IS DISTINCT FROM (NEW.site, NEW.stage)
    LIMIT 1;

    IF FOUND AND (v_month <> NEW.month OR v_digest <> NEW.snapshot_digest) THEN
        RAISE EXCEPTION 'interval_import_progress: request % is recorded for month % with snapshot digest %; got month % and digest %',
            NEW.request_id, v_month, v_digest, NEW.month, NEW.snapshot_digest
            USING ERRCODE = 'integrity_constraint_violation';
    END IF;

    RETURN NEW;
END;
$$;

ALTER FUNCTION flows.interval_import_progress_check_request() OWNER TO :"adminrole";
REVOKE ALL ON FUNCTION flows.interval_import_progress_check_request() FROM PUBLIC;

CREATE TRIGGER interval_import_progress_check_request
    BEFORE INSERT OR UPDATE OF request_id, month, snapshot_digest
    ON flows.interval_import_progress
    FOR EACH ROW EXECUTE FUNCTION flows.interval_import_progress_check_request();

--
-- 3. The refresh
--

-- The Timescale job. Runs as its owner (the admin role), outside any
-- function, so refresh_continuous_aggregate() is allowed. Same steps and order
-- as refresh-timescale.sh. Pauses itself when it succeeds; with max_retries 0
-- Timescale pauses it when it fails.
CREATE PROCEDURE flows.interval_aggregates_refresh_job(job_id integer, config jsonb)
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM flows.refresh_register_interval_hh_missing();
    COMMIT;
    CALL public.refresh_continuous_aggregate('flows.circuit_interval_hh', NULL, NULL);
    CALL public.refresh_continuous_aggregate('flows.circuit_interval_daily', NULL, NULL);
    CALL public.refresh_continuous_aggregate('flows.circuit_interval_monthly', NULL, NULL);
    PERFORM public.alter_job(job_id, scheduled => false);
END;
$$;

ALTER PROCEDURE flows.interval_aggregates_refresh_job(integer, jsonb) OWNER TO :"adminrole";
REVOKE ALL ON PROCEDURE flows.interval_aggregates_refresh_job(integer, jsonb) FROM PUBLIC;

COMMENT ON PROCEDURE flows.interval_aggregates_refresh_job(integer, jsonb) IS
    'Timescale job body for flows.refresh_interval_aggregates(): refresh register_interval_hh_missing, then circuit_interval_hh, _daily, _monthly (full range). Paused until requested; do not schedule it.';

-- Paused until asked for. fixed_schedule false: a run is started by setting
-- next_start, not by a fixed grid. The interval only matters if someone
-- schedules it by hand.
SELECT public.add_job(
    'flows.interval_aggregates_refresh_job'::regproc,
    '1 day'::interval,
    scheduled => false,
    fixed_schedule => false
);

SELECT 1
FROM timescaledb_information.jobs j,
     LATERAL public.alter_job(j.job_id, max_retries => 0, max_runtime => '1 hour'::interval)
WHERE j.proc_schema = 'flows'
  AND j.proc_name = 'interval_aggregates_refresh_job';

-- Asks for a run and reports on the first run that started at or after
-- p_since:
--   requested - no such run yet; the job is started now (idempotent)
--   waiting   - an earlier run is still going; ask again when it ends
--   running   - the run is going
--   done      - the run succeeded
--   failed    - the run failed (detail: the error)
-- After done or failed it pauses the job again.
--
-- "failed" needs a recorded failure (a job_errors row for the run). The
-- scheduler commits last_run_started_at before the worker starts, so for a
-- moment a run has started, isn't Running, and has no result; that is
-- reported as running. A worker that dies without recording anything is caught
-- by refresh_interval_aggregates()'s timeout.
CREATE FUNCTION flows.interval_aggregates_refresh_poll(p_since timestamptz)
RETURNS TABLE (state text, job_id integer, run_started_at timestamptz,
               run_finished_at timestamptz, detail text)
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    v_job       integer;
    v_scheduled boolean;
    v_next      timestamptz;
    v_status    text;
    v_started   timestamptz;
    v_succeeded timestamptz;
    v_run       text;
BEGIN
    IF p_since IS NULL OR p_since > clock_timestamp() THEN
        RAISE EXCEPTION 'interval_aggregates_refresh_poll: since must be a time in the past, got %',
            coalesce(p_since::text, 'NULL')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- One poller at a time: two callers changing the job at once fail with
    -- "tuple concurrently updated". Held until the caller commits, which the
    -- procedure does straight after each poll. Two-key form, so it can't
    -- collide with the import runner's single-key session lock.
    PERFORM pg_advisory_xact_lock(20261216, 7);

    SELECT j.job_id, j.scheduled, j.next_start
    INTO v_job, v_scheduled, v_next
    FROM timescaledb_information.jobs j
    WHERE j.proc_schema = 'flows'
      AND j.proc_name = 'interval_aggregates_refresh_job'
    ORDER BY j.job_id
    LIMIT 1;

    IF v_job IS NULL THEN
        RAISE EXCEPTION 'interval_aggregates_refresh_poll: the flows.interval_aggregates_refresh_job job is missing';
    END IF;

    SELECT s.job_status, s.last_run_started_at, s.last_successful_finish, s.last_run_status
    INTO v_status, v_started, v_succeeded, v_run
    FROM timescaledb_information.job_stats s
    WHERE s.job_id = v_job;

    job_id := v_job;
    run_started_at := CASE WHEN v_started > '-infinity' THEN v_started END;

    IF v_status = 'Running' THEN
        state := CASE WHEN v_started >= p_since THEN 'running' ELSE 'waiting' END;
    ELSIF v_started >= p_since THEN
        IF v_run = 'Success' AND v_succeeded >= v_started THEN
            state := 'done';
            run_finished_at := v_succeeded;
        ELSE
            SELECT coalesce(e.err_message, '(no error message)') INTO detail
            FROM timescaledb_information.job_errors e
            WHERE e.job_id = v_job
              AND e.start_time >= v_started
            ORDER BY e.start_time DESC
            LIMIT 1;
            -- no recorded result yet: the worker hasn't started or finished
            state := CASE WHEN FOUND THEN 'failed' ELSE 'running' END;
        END IF;
        IF state IN ('done', 'failed') AND v_scheduled THEN
            PERFORM public.alter_job(v_job, scheduled => false);
        END IF;
    ELSE
        IF NOT v_scheduled OR v_next IS NULL OR v_next > now() THEN
            PERFORM public.alter_job(v_job, scheduled => true, next_start => now());
        END IF;
        state := 'requested';
    END IF;

    RETURN NEXT;
END;
$$;

ALTER FUNCTION flows.interval_aggregates_refresh_poll(timestamptz) OWNER TO :"adminrole";
REVOKE ALL ON FUNCTION flows.interval_aggregates_refresh_poll(timestamptz) FROM PUBLIC;

COMMENT ON FUNCTION flows.interval_aggregates_refresh_poll(timestamptz) IS
    'Used by flows.refresh_interval_aggregates(): starts the paused refresh job if no run has started since p_since, and reports that run (requested, waiting, running, done, failed). Call the procedure, not this.';

-- The stable interface. Invoker rights and no SET clause, so it can COMMIT
-- (it has to, for the scheduler to see the request). Must be CALLed outside a
-- transaction block.
--
-- A refresh can outlive its caller's import lock: after a timeout or a lost
-- connection the job keeps running, and the next importer can take the lock
-- and write while it does. That is safe by design. Timescale records the
-- writes as invalidations, and the next importer's own call sees the old run
-- (waiting), then starts a new run once it ends, so its rows are refreshed
-- before it prices.
CREATE PROCEDURE flows.refresh_interval_aggregates(p_timeout interval DEFAULT '30 minutes')
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_since timestamptz := clock_timestamp();
    r       record;
BEGIN
    IF p_timeout IS NULL OR p_timeout <= interval '0' THEN
        RAISE EXCEPTION 'refresh_interval_aggregates: timeout must be positive, got %',
            coalesce(p_timeout::text, 'NULL')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    LOOP
        SELECT * INTO r FROM flows.interval_aggregates_refresh_poll(v_since);
        COMMIT;

        IF r.state = 'done' THEN
            RAISE NOTICE 'refresh_interval_aggregates: job % ran % to %',
                r.job_id, r.run_started_at, r.run_finished_at;
            RETURN;
        ELSIF r.state = 'failed' THEN
            RAISE EXCEPTION 'refresh_interval_aggregates: refresh job % (started %) failed: %',
                r.job_id, r.run_started_at, coalesce(r.detail, '(no error recorded)');
        ELSIF pg_catalog.clock_timestamp() - v_since > p_timeout THEN
            RAISE EXCEPTION 'refresh_interval_aggregates: no finished refresh after % (job %, state %); the job may still be running',
                p_timeout, r.job_id, r.state
                USING ERRCODE = 'query_canceled';
        END IF;

        PERFORM pg_catalog.pg_sleep(1);
    END LOOP;
END;
$$;

ALTER PROCEDURE flows.refresh_interval_aggregates(interval) OWNER TO :"adminrole";
REVOKE ALL ON PROCEDURE flows.refresh_interval_aggregates(interval) FROM PUBLIC;

COMMENT ON PROCEDURE flows.refresh_interval_aggregates(interval) IS
    'Refresh what an interval import changes: register_interval_hh_missing, circuit_interval_hh, _daily, _monthly. Returns when a refresh that started after the call has finished; raises if it failed or p_timeout passed. CALL it outside a transaction block.';

--
-- 4. Grants: only what the import job needs. No DELETE, TRUNCATE or DDL.
--

GRANT USAGE ON SCHEMA flows TO interval_import;

-- the import (COPY into a temp table, then upsert)
GRANT SELECT, INSERT, UPDATE ON TABLE flows.register_interval_hh TO interval_import;

-- what melt, discover, verify and the staged-key check read
GRANT SELECT ON TABLE flows.meter_registers TO interval_import;
GRANT SELECT ON TABLE flows.meter_registry TO interval_import;
GRANT SELECT ON TABLE flows.escos TO interval_import;
GRANT SELECT ON TABLE flows.circuit_interval_monthly TO interval_import;

-- flows.escos has row-level security on and no policy (0006), so a non-owner
-- sees no rows. Let interval_import read them all; no one else is affected.
CREATE POLICY interval_import_select ON flows.escos
    FOR SELECT TO interval_import USING (true);

-- progress records
GRANT SELECT, INSERT, UPDATE ON TABLE flows.interval_import_progress TO interval_import;

-- the refresh
GRANT EXECUTE ON PROCEDURE flows.refresh_interval_aggregates(interval) TO interval_import;
GRANT EXECUTE ON FUNCTION flows.interval_aggregates_refresh_poll(timestamptz) TO interval_import;

COMMIT;
