\set ON_ERROR_STOP on
-- Requires a fresh disposable PostgreSQL 18 cluster, a directly authenticated
-- superuser/owner, and database surveyx_offline_lease_lab. No production URL.
DO $$BEGIN
  IF current_database() <> 'surveyx_offline_lease_lab'
     OR current_setting('server_version_num')::int < 180000
     OR to_regnamespace('sync') IS NOT NULL
     OR to_regclass('public.lease_probe') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname='surveyx_lease_lab_app')
  THEN RAISE EXCEPTION 'Not a clean PostgreSQL 18 lease lab'; END IF;
END$$;
CREATE ROLE surveyx_lease_lab_app NOLOGIN;
CREATE SCHEMA sync;
REVOKE ALL ON SCHEMA sync FROM PUBLIC;
CREATE TABLE sync.meta(key text PRIMARY KEY,value text);
INSERT INTO sync.meta VALUES ('node','lab-node'),('mode','writer'),('epoch','1');
CREATE TABLE public.lease_probe(id int PRIMARY KEY, note text NOT NULL);
GRANT USAGE ON SCHEMA public TO surveyx_lease_lab_app;
GRANT SELECT,INSERT,UPDATE,DELETE ON public.lease_probe TO surveyx_lease_lab_app;
\ir writer-lease.lab.sql

CREATE TRIGGER lease_admission BEFORE INSERT OR UPDATE OR DELETE ON public.lease_probe
FOR EACH STATEMENT EXECUTE FUNCTION sync.writer_lease_trigger_lab();
CREATE CONSTRAINT TRIGGER lease_commit_guard AFTER INSERT OR UPDATE OR DELETE ON public.lease_probe
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION sync.writer_lease_trigger_lab();

-- 1. No lease means no writes; a caller-controlled GUC cannot impersonate the sync owner.
SET SESSION AUTHORIZATION surveyx_lease_lab_app;
DO $$BEGIN
  BEGIN
    PERFORM set_config('surveyx.applying','on',true);
    INSERT INTO public.lease_probe VALUES(1,'must reject');
    RAISE EXCEPTION 'missing lease was accepted';
  EXCEPTION WHEN SQLSTATE 'SX002' THEN NULL;
  END;
END$$;
RESET SESSION AUTHORIZATION;
-- 2. Grant validation, replay, wrong identity, wrong epoch, excessive TTL and stale grant.
DO $$
DECLARE t timestamptz := clock_timestamp();
BEGIN
  IF NOT sync.accept_writer_lease_lab('lab-node',1,1,t,t+interval '60 seconds') THEN RAISE EXCEPTION 'valid grant rejected'; END IF;
  IF sync.accept_writer_lease_lab('lab-node',1,1,t,t+interval '60 seconds') THEN RAISE EXCEPTION 'replay accepted'; END IF;
  IF sync.accept_writer_lease_lab('wrong-node',1,2,t,t+interval '60 seconds') THEN RAISE EXCEPTION 'wrong node accepted'; END IF;
  IF sync.accept_writer_lease_lab('lab-node',2,2,t,t+interval '60 seconds') THEN RAISE EXCEPTION 'wrong epoch accepted'; END IF;
  IF sync.accept_writer_lease_lab('lab-node',1,2,t,t+interval '61 seconds') THEN RAISE EXCEPTION 'excessive TTL accepted'; END IF;
  IF sync.accept_writer_lease_lab('lab-node',1,2,t-interval '70 seconds',t-interval '10 seconds') THEN RAISE EXCEPTION 'expired grant accepted'; END IF;
  IF sync.accept_writer_lease_lab('lab-node',1,2,t+interval '20 seconds',t+interval '50 seconds') THEN RAISE EXCEPTION 'future grant accepted'; END IF;
  IF NOT sync.accept_writer_lease_lab('lab-node',1,2,t+interval '1 second',t+interval '61 seconds') THEN RAISE EXCEPTION 'renewal rejected'; END IF;
  IF sync.accept_writer_lease_lab('lab-node',1,3,t,t+interval '60 seconds') THEN RAISE EXCEPTION 'older deadline accepted'; END IF;
END$$;
-- 3. Valid application writes and denied privileged renewal.
SET SESSION AUTHORIZATION surveyx_lease_lab_app;
INSERT INTO public.lease_probe VALUES(2,'valid lease');
UPDATE public.lease_probe SET note='updated' WHERE id=2;
DO $$BEGIN
  BEGIN
    PERFORM sync.accept_writer_lease_lab('lab-node',1,100,clock_timestamp(),clock_timestamp()+interval '10 seconds');
    RAISE EXCEPTION 'application accessed lease renewal';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END$$;
RESET SESSION AUTHORIZATION;
-- 4. Replica refuses application DML even with a lease; trusted sync owner still applies.
UPDATE sync.meta SET value='replica' WHERE key='mode';
SET SESSION AUTHORIZATION surveyx_lease_lab_app;
DO $$BEGIN
  BEGIN
    DELETE FROM public.lease_probe WHERE id=2;
    RAISE EXCEPTION 'replica accepted application DML';
  EXCEPTION WHEN SQLSTATE 'SX002' THEN NULL;
  END;
END$$;
RESET SESSION AUTHORIZATION;
BEGIN;
SET LOCAL surveyx.applying='on';
INSERT INTO public.lease_probe VALUES(3,'trusted replication');
COMMIT;
-- 5. An epoch change invalidates the previous grant.
UPDATE sync.meta SET value='writer' WHERE key='mode';
UPDATE sync.meta SET value='2' WHERE key='epoch';
SET SESSION AUTHORIZATION surveyx_lease_lab_app;
DO $$BEGIN
  BEGIN
    INSERT INTO public.lease_probe VALUES(4,'old epoch');
    RAISE EXCEPTION 'old epoch was accepted';
  EXCEPTION WHEN SQLSTATE 'SX002' THEN NULL;
  END;
END$$;
RESET SESSION AUTHORIZATION;
-- 6. A transaction admitted while a short lease is valid must fail at the
-- default deferred trigger check after the conservative deadline.
DO $$DECLARE t timestamptz:=clock_timestamp(); BEGIN
  IF NOT sync.accept_writer_lease_lab('lab-node',2,1,t,t+interval '12 seconds') THEN RAISE EXCEPTION 'short grant rejected'; END IF;
END$$;
SET SESSION AUTHORIZATION surveyx_lease_lab_app;
BEGIN;
INSERT INTO public.lease_probe VALUES(5,'must not commit');
SELECT pg_sleep(8);
\set ON_ERROR_STOP off
COMMIT;
\set commit_state :SQLSTATE
\set ON_ERROR_STOP on
RESET SESSION AUTHORIZATION;
SELECT :'commit_state' = 'SX002' AS expected_expiry \gset
\if :expected_expiry
  \echo 'PASS: expired transaction rejected by deferred check'
\else
  DO $$BEGIN RAISE EXCEPTION 'Expected deferred lease rejection at COMMIT'; END$$;
\endif
-- 7. New writes after expiry are refused; failed transaction did not persist.
SET SESSION AUTHORIZATION surveyx_lease_lab_app;
DO $$BEGIN
  BEGIN
    INSERT INTO public.lease_probe VALUES(6,'expired lease');
    RAISE EXCEPTION 'expired lease accepted';
  EXCEPTION WHEN SQLSTATE 'SX002' THEN NULL;
  END;
END$$;
RESET SESSION AUTHORIZATION;
DO $$BEGIN
  IF (SELECT array_agg(id ORDER BY id) FROM public.lease_probe) IS DISTINCT FROM ARRAY[2,3] THEN
    RAISE EXCEPTION 'Unexpected persisted rows';
  END IF;
END$$;
\echo 'PASS: lease lab assertions; NOT certification of an absolute commit bound'
