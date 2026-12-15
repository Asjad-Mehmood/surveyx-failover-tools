#!/usr/bin/env bash
# Durable target receipt storage rehearsal only: no production connections or promotion.
set -Eeuo pipefail
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || exit 2
image=postgres:18
name=surveyx_checkpoint_store_lab
cid=
cleanup(){ [[ -z $cid ]] || docker rm -f -v "$cid" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
docker image inspect "$image" >/dev/null
cid=$(docker run -d --pull=never --network none --label surveyx.checkpoint-lab=true -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB="$name" "$image" -c listen_addresses=127.0.0.1)
[[ $cid =~ ^[a-f0-9]{64}$ && $(docker inspect --format '{{.HostConfig.NetworkMode}}' "$cid") == none ]]
ready=false
for ((i=0;i<60;i++)); do
  if docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres -d "$name" >/dev/null 2>&1; then ready=true; break; fi
  sleep 1
done
[[ $ready == true ]]
psql_lab(){ docker exec -i "$cid" psql -X -q -v ON_ERROR_STOP=1 -U postgres -d "$name" "$@"; }
psql_lab <<'SQL'
DO $$BEGIN
 IF current_database() <> 'surveyx_checkpoint_store_lab' OR to_regnamespace('sync') IS NOT NULL OR current_setting('server_version_num')::int < 180000 THEN
  RAISE EXCEPTION 'not a fresh disposable checkpoint database';
 END IF;
END$$;
CREATE SCHEMA sync;
CREATE TABLE sync.meta(key text PRIMARY KEY, value text);
INSERT INTO sync.meta VALUES ('node','lab-target'),('mode','replica'),('epoch','12');
CREATE TABLE sync.journal(id bigint PRIMARY KEY);
-- This stores a durable candidate receipt, not proof that the source is covered.
-- Until the source boundary, clocks and fence are independently proven, receipts
-- MUST NOT feed the promotion policy. The constraint enforces that distinction.
CREATE TABLE sync.checkpoint_receipt_lab(
 receipt_no bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 receipt_id uuid UNIQUE NOT NULL,
 previous_id uuid UNIQUE REFERENCES sync.checkpoint_receipt_lab(receipt_id),
 source_node text NOT NULL,
 target_node text NOT NULL,
 writer_epoch bigint NOT NULL CHECK(writer_epoch BETWEEN 1 AND 9007199254740991),
 target_epoch bigint NOT NULL CHECK(target_epoch BETWEEN 0 AND 9007199254740991),
 boundary_ms bigint NOT NULL CHECK(boundary_ms BETWEEN 1 AND 9007199254740991),
 report_sha256 text NOT NULL CHECK(report_sha256 ~ '^[a-f0-9]{64}$'),
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 promotion_certified boolean NOT NULL DEFAULT false CHECK(NOT promotion_certified)
);
CREATE UNIQUE INDEX checkpoint_lab_single_genesis ON sync.checkpoint_receipt_lab((1)) WHERE previous_id IS NULL;
REVOKE ALL ON sync.checkpoint_receipt_lab FROM PUBLIC;
CREATE FUNCTION sync.record_checkpoint_lab(p_id uuid,p_previous uuid,p_source text,p_target text,p_writer_epoch bigint,p_target_epoch bigint,p_boundary bigint,p_digest text)
RETURNS sync.checkpoint_receipt_lab LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $$
DECLARE prior sync.checkpoint_receipt_lab; saved sync.checkpoint_receipt_lab; actual_mode text;
BEGIN
 IF p_id IS NULL OR p_source IS NULL OR p_target IS NULL OR p_source !~ '^[A-Za-z0-9_-]{1,80}$' OR p_target !~ '^[A-Za-z0-9_-]{1,80}$' OR p_source=p_target OR p_writer_epoch IS NULL OR p_writer_epoch NOT BETWEEN 1 AND 9007199254740991 OR p_target_epoch IS NULL OR p_target_epoch NOT BETWEEN 0 AND 9007199254740991 OR p_boundary IS NULL OR p_boundary NOT BETWEEN 1 AND 9007199254740991 OR p_digest IS NULL OR p_digest !~ '^[a-f0-9]{64}$' THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid checkpoint receipt';
 END IF;
 IF current_database() <> 'surveyx_checkpoint_store_lab' THEN RAISE EXCEPTION 'lab only'; END IF;
 IF current_setting('transaction_isolation') <> 'read committed' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='receipt transaction must use read committed'; END IF;
 -- Serialize with the actual protocol's replica-apply and mode-switch row lock.
 SELECT value INTO actual_mode FROM sync.meta WHERE key='mode' FOR UPDATE;
 IF actual_mode IS DISTINCT FROM 'replica' OR (SELECT value FROM sync.meta WHERE key='node') IS DISTINCT FROM p_target OR (SELECT value FROM sync.meta WHERE key='epoch') IS DISTINCT FROM p_target_epoch::text OR EXISTS(SELECT 1 FROM sync.journal) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='target identity, epoch, mode or journal is unsafe';
 END IF;
 PERFORM set_config('synchronous_commit','on',true);
 SELECT * INTO prior FROM sync.checkpoint_receipt_lab ORDER BY receipt_no DESC LIMIT 1;
 IF prior.receipt_id=p_id THEN
  IF prior.previous_id IS NOT DISTINCT FROM p_previous AND prior.source_node=p_source AND prior.target_node=p_target AND prior.writer_epoch=p_writer_epoch AND prior.target_epoch=p_target_epoch AND prior.boundary_ms=p_boundary AND prior.report_sha256=p_digest THEN RETURN prior; END IF;
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt id reused with different data';
 END IF;
 IF prior.receipt_id IS DISTINCT FROM p_previous THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='checkpoint head changed'; END IF;
 IF prior.receipt_id IS NOT NULL AND (prior.source_node<>p_source OR prior.target_node<>p_target OR p_writer_epoch<prior.writer_epoch OR p_target_epoch<prior.target_epoch OR p_boundary<=prior.boundary_ms) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='checkpoint identity or boundary regressed';
 END IF;
 INSERT INTO sync.checkpoint_receipt_lab(receipt_id,previous_id,source_node,target_node,writer_epoch,target_epoch,boundary_ms,report_sha256)
 VALUES(p_id,p_previous,p_source,p_target,p_writer_epoch,p_target_epoch,p_boundary,p_digest) RETURNING * INTO saved;
 RETURN saved;
END$$;
REVOKE ALL ON FUNCTION sync.record_checkpoint_lab(uuid,uuid,text,text,bigint,bigint,bigint,text) FROM PUBLIC;
CREATE ROLE checkpoint_lab_app NOLOGIN;
GRANT USAGE ON SCHEMA sync TO checkpoint_lab_app;
-- Committed first receipt. No source-coverage assertion is made.
SELECT receipt_id,promotion_certified FROM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000001',NULL,'lab-source','lab-target',13,12,1000,repeat('a',64));
SQL
# A new connection tests durable readback and idempotence after a lost response.
psql_lab <<'SQL'
DO $$DECLARE r sync.checkpoint_receipt_lab; BEGIN
 SELECT * INTO r FROM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000001',NULL,'lab-source','lab-target',13,12,1000,repeat('a',64));
 IF r.promotion_certified OR r.boundary_ms<>1000 OR (SELECT count(*) FROM sync.checkpoint_receipt_lab)<>1 THEN RAISE EXCEPTION 'readback/idempotence failed'; END IF;
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000001',NULL,'lab-source','lab-target',13,12,1001,repeat('a',64)); RAISE EXCEPTION 'changed duplicate accepted';
 EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',NULL,'lab-source','lab-target',13,12,2000,repeat('b',64)); RAISE EXCEPTION 'stale CAS accepted';
 EXCEPTION WHEN SQLSTATE '40001' THEN NULL; END;
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',r.receipt_id,'lab-source','lab-target',13,12,999,repeat('b',64)); RAISE EXCEPTION 'regression accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',r.receipt_id,'replacement','lab-target',13,12,2000,repeat('b',64)); RAISE EXCEPTION 'source changed';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',r.receipt_id,'lab-source','lab-target',13,11,2000,repeat('b',64)); RAISE EXCEPTION 'wrong epoch accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',r.receipt_id,'lab-source','lab-target',13,12,2000,'bad'); RAISE EXCEPTION 'bad digest accepted';
 EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
 UPDATE sync.meta SET value='writer' WHERE key='mode';
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',r.receipt_id,'lab-source','lab-target',13,12,2000,repeat('b',64)); RAISE EXCEPTION 'writer target accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 UPDATE sync.meta SET value='replica' WHERE key='mode';
 INSERT INTO sync.journal VALUES(1);
 BEGIN
  PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002',r.receipt_id,'lab-source','lab-target',13,12,2000,repeat('b',64)); RAISE EXCEPTION 'divergent journal accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 DELETE FROM sync.journal;
 BEGIN UPDATE sync.checkpoint_receipt_lab SET promotion_certified=true; RAISE EXCEPTION 'certification allowed'; EXCEPTION WHEN check_violation THEN NULL; END;
END$$;
BEGIN;
SELECT receipt_id FROM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000001','lab-source','lab-target',13,12,2000,repeat('b',64));
ROLLBACK;
SQL
psql_lab <<'SQL'
DO $$BEGIN IF (SELECT count(*) FROM sync.checkpoint_receipt_lab)<>1 THEN RAISE EXCEPTION 'rollback persisted a receipt'; END IF; END$$;
SELECT receipt_id FROM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000001','lab-source','lab-target',13,12,2000,repeat('b',64));
SET ROLE checkpoint_lab_app;
DO $$BEGIN
 BEGIN PERFORM sync.record_checkpoint_lab('00000000-0000-0000-0000-000000000003','00000000-0000-0000-0000-000000000002','lab-source','lab-target',13,12,3000,repeat('c',64)); RAISE EXCEPTION 'unprivileged write allowed'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END$$;
RESET ROLE;
DO $$BEGIN IF (SELECT count(*) FROM sync.checkpoint_receipt_lab)<>2 OR EXISTS(SELECT 1 FROM sync.checkpoint_receipt_lab WHERE promotion_certified) THEN RAISE EXCEPTION 'final receipt history invalid'; END IF; END$$;
SQL
# Restart ONLY the disposable database to verify committed receipt history survives.
docker restart --time 15 "$cid" >/dev/null
ready=false
for ((i=0;i<60;i++)); do
  if docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres -d "$name" >/dev/null 2>&1; then ready=true; break; fi
  sleep 1
done
[[ $ready == true ]]
psql_lab <<'SQL'
DO $$BEGIN IF (SELECT count(*) FROM sync.checkpoint_receipt_lab)<>2 OR (SELECT boundary_ms FROM sync.checkpoint_receipt_lab ORDER BY receipt_no DESC LIMIT 1)<>2000 THEN RAISE EXCEPTION 'restart lost receipt history'; END IF; END$$;
SQL
printf '\nPASS: checkpoint receipt storage, CAS, replay, rollback, role checks and restart readback in disposable PostgreSQL.\n'
printf 'HOLD: source coverage, independent clock bound, hard fencing and production integration remain unproven.\n'
