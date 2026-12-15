-- Phase 2 laboratory candidate, PostgreSQL 18. Never run on the production pair.
-- The heartbeat must verify the authority grant outside PostgreSQL before calling
-- accept_writer_lease_lab; this owner-only entry point does not authenticate a remote grant.
-- No automatic schema migration, promotion or changes to sync.capture().
BEGIN;
DO $$
BEGIN
  IF current_database() <> 'surveyx_offline_lease_lab' THEN
    RAISE EXCEPTION 'This candidate is restricted to the disposable lease lab';
  END IF;
  IF to_regclass('sync.meta') IS NULL THEN
    RAISE EXCEPTION 'Missing sync metadata fixture';
  END IF;
END $$;

CREATE TABLE sync.writer_lease_lab (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  node_id text NOT NULL CHECK (length(node_id) > 0),
  epoch bigint NOT NULL CHECK (epoch > 0),
  grant_seq bigint NOT NULL CHECK (grant_seq > 0),
  issued_at timestamptz NOT NULL CHECK (isfinite(issued_at)),
  expires_at timestamptz NOT NULL CHECK (isfinite(expires_at)),
  CHECK (expires_at > issued_at AND expires_at <= issued_at + interval '60 seconds')
);
REVOKE ALL ON sync.writer_lease_lab FROM PUBLIC;

CREATE FUNCTION sync.accept_writer_lease_lab(
  p_node text, p_epoch bigint, p_seq bigint,
  p_issued timestamptz, p_expires timestamptz
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  v_now timestamptz;
  v_mode text;
  v_epoch text;
  v_node text;
BEGIN
  IF session_user <> current_user THEN
    RAISE EXCEPTION 'Lease installation requires the directly authenticated owner' USING ERRCODE='42501';
  END IF;
  SELECT value INTO v_mode FROM sync.meta WHERE key='mode' FOR SHARE;
  SELECT value INTO v_epoch FROM sync.meta WHERE key='epoch';
  SELECT value INTO v_node FROM sync.meta WHERE key='node';
  v_now := clock_timestamp();
  IF v_mode IS DISTINCT FROM 'writer'
     OR p_epoch IS NULL OR p_epoch <= 0 OR v_epoch IS DISTINCT FROM p_epoch::text
     OR p_node IS NULL OR length(p_node) = 0 OR v_node IS DISTINCT FROM p_node
     OR p_seq IS NULL OR p_seq <= 0
     OR p_issued IS NULL OR p_expires IS NULL
     OR NOT isfinite(p_issued) OR NOT isfinite(p_expires)
     OR p_issued > v_now + interval '5 seconds'
     OR p_expires <= p_issued
     OR p_expires > p_issued + interval '60 seconds'
     OR p_expires <= v_now + interval '5 seconds'
  THEN RETURN false; END IF;

  -- The absolute expiry is never calculated from receipt time. Delayed or
  -- duplicated responses cannot create a fresh lease. Only a newer grant
  -- for the current node/epoch can extend an existing lease.
  INSERT INTO sync.writer_lease_lab AS old
    (singleton,node_id,epoch,grant_seq,issued_at,expires_at)
    VALUES (true,p_node,p_epoch,p_seq,p_issued,p_expires)
    ON CONFLICT (singleton) DO UPDATE
       SET node_id=EXCLUDED.node_id, epoch=EXCLUDED.epoch,
           grant_seq=EXCLUDED.grant_seq, issued_at=EXCLUDED.issued_at,
           expires_at=EXCLUDED.expires_at
       WHERE old.node_id=EXCLUDED.node_id
         AND (EXCLUDED.epoch > old.epoch OR
           (EXCLUDED.epoch=old.epoch AND EXCLUDED.grant_seq>old.grant_seq
              AND EXCLUDED.issued_at>=old.issued_at
              AND EXCLUDED.expires_at>=old.expires_at));
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION sync.accept_writer_lease_lab(text,bigint,bigint,timestamptz,timestamptz) FROM PUBLIC;

CREATE FUNCTION sync.assert_writer_lease_lab() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  v_mode text;
  v_epoch text;
  v_node text;
  v_now timestamptz;
  v_lease sync.writer_lease_lab%ROWTYPE;
BEGIN
  SELECT value INTO v_mode FROM sync.meta WHERE key='mode' FOR SHARE;
  SELECT value INTO v_epoch FROM sync.meta WHERE key='epoch';
  SELECT value INTO v_node FROM sync.meta WHERE key='node';
  -- Do not lock the lease row for the application transaction: renewal must
  -- remain possible while writes are running. An older MVCC snapshot can
  -- see a shorter grant and deny a write, but cannot lengthen its expiry.
  SELECT * INTO v_lease FROM sync.writer_lease_lab WHERE singleton;
  v_now := clock_timestamp(); -- NOT transaction_timestamp()/now()
  IF v_mode IS DISTINCT FROM 'writer'
     OR v_lease.epoch IS NULL
     OR v_epoch IS DISTINCT FROM v_lease.epoch::text
     OR v_node IS DISTINCT FROM v_lease.node_id
     OR v_now < v_lease.issued_at - interval '5 seconds'
     OR v_now >= v_lease.expires_at - interval '5 seconds'
  THEN
    RAISE EXCEPTION 'SURVEYX_LEASE_FENCED: missing, expired or invalid writer lease'
      USING ERRCODE='SX002';
  END IF;
END $$;
REVOKE ALL ON FUNCTION sync.assert_writer_lease_lab() FROM PUBLIC;

CREATE FUNCTION sync.writer_lease_trigger_lab() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  -- Same narrow owner-only bypass as sync.capture for trusted replication.
  -- The application role must not own tables/functions, inherit owner rights,
  -- or be able to turn off triggers.
  IF current_setting('surveyx.applying',true)='on' AND session_user=current_user THEN
    RETURN NULL;
  END IF;
  PERFORM sync.assert_writer_lease_lab();
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION sync.writer_lease_trigger_lab() FROM PUBLIC;
COMMIT;

-- Deliberately no automatic attachment to existing tables.
-- The lab runner attaches BEFORE STATEMENT and deferred AFTER ROW triggers to a fixture.
-- Deferred checks are defense in depth, not a certified commit fence:
-- SET CONSTRAINTS IMMEDIATE, final WAL flush, suspend and clock changes must
-- be handled by the separate fencing/drain mechanism before automatic promotion.
