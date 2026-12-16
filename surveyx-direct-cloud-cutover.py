#!/usr/bin/env python3
"""Owner-local, one-way Vercel/Neon cutover with Vercel DNS left unchanged.

Uses the already provisioned authenticated writer-authority Durable Object via
its authorized temporary workers.dev URL. Never edits the installed MCP helper,
owner grant, DNS, environment variables, or persistent authority configuration.
Requires the same Neon database used by production sync and existing recent
backups. No force promotion, divergent-row overwrite, or automatic rollback.
Default is read-only --check; --execute fences the old writer and promotes
Neon only after complete schema and row-digest equality.
"""
import argparse, fcntl, hashlib, json, os, subprocess as sp, time
from pathlib import Path
from urllib.parse import urlsplit, unquote

D = Path('/root/surveyx-cutover')
C = Path('/etc/surveyx-mcp/production-sync.json')
APP_FINGERPRINT = 'c6a428d0ca10989f62fe311a79babd65320055cdb89b8435f3dee8f9444fe68d'
LOCAL_TARGET_FINGERPRINT = 'f9d26b6f120541d8d35955be1d45daa5c4cad4a9c407a686df1862289e4ad650'
HOSTS = ['surveyxdigital.com'] + [x+'.surveyxdigital.com' for x in ('www','admin','auth','dashboard','community','blog','support','ai','cloud-origin')]
AUTHORITY_FINGERPRINT = '6d0c29cd961dc42ca9e7bc673e42c549b11cef88ffd233803f7539798788ec74'
GRANT = Path('/etc/surveyx-mcp/temporary-admin.json')
STEP = 'initial checks'

def fingerprint(*parts):
    return hashlib.sha256(json.dumps(list(parts),separators=(',',':')).encode()).hexdigest()

def need(ok, message):
    if not ok:
        raise RuntimeError(message)

def run(args, data=None, env=None, timeout=60):
    p = sp.run(args, input=data, text=True, env=env, capture_output=True, timeout=timeout)
    need(p.returncode == 0, 'Command failed: ' + args[0])
    return p.stdout.strip()

def say(msg):
    print(msg, flush=True)

def app_service():
    names = set(run(['docker','ps','--format','{{.Label "com.docker.swarm.service.name"}}']).splitlines())
    matches = [name for name in names if fingerprint(name)==APP_FINGERPRINT]
    need(len(matches)==1,'Expected application service not found')
    return matches[0]

def cid(service):
    ids = run(['docker','ps','-q','--filter','label=com.docker.swarm.service.name='+service]).splitlines()
    need(len(ids)==1, 'Expected exactly one running task for verified service')
    return ids[0]

def curl(url, token=None, body=None, timeout=20):
    cfg = ['url = '+json.dumps(url)]
    if token:
        cfg += ['header = '+json.dumps('Authorization: Bearer '+token)]
    if body is not None:
        cfg += ['request = "POST"','header = "Content-Type: application/json"','data = '+json.dumps(json.dumps(body))]
    return json.loads(run(['curl','-fsS','--max-time',str(timeout),'--config','-'], '\n'.join(cfg)+'\n',timeout=timeout+5))

def authority():
    return curl(AUTHORITY_ENDPOINT+'/state',admin)

def transition(old, target, writer):
    a=curl(AUTHORITY_ENDPOINT+'/transition', admin, {'to':target,'expectEpoch':old['epoch'],'reason':'Owner approved one-way direct Vercel and Neon cutover'})
    need(a.get('state')==target and a.get('epoch')==old['epoch']+1 and a.get('writer')==writer,'Unexpected authority transition response')
    say('Authority: '+target+' epoch '+str(a['epoch']))
    return a

def local(sql):
    return run(['docker','exec','-i',pg,'sh','-ec','export PGPASSWORD="${POSTGRES_PASSWORD:-}"; exec psql -X -Atq -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d surveyx_primary'],sql,timeout=180)

def cloud(sql):
    return run(['psql','-X','-Atq','-v','ON_ERROR_STOP=1'],sql,cloudenv,timeout=180)

def dbstate(db):
    q="""SELECT json_build_object('mode',(SELECT value FROM sync.meta WHERE key='mode'),'epoch',(SELECT value FROM sync.meta WHERE key='epoch'),'node',(SELECT value FROM sync.meta WHERE key='node'),'version',(SELECT value FROM sync.meta WHERE key='schema_version'),'role_policy',(SELECT value FROM sync.meta WHERE key='role_policy'),'runtime',(SELECT value FROM sync.meta WHERE key='runtime_schema_version'),'pending',(SELECT count(*) FROM sync.journal),'uncaptured',(SELECT count(*) FROM sync.uncaptured()),'excluded',(SELECT count(*) FROM sync.excluded),'tables',(SELECT count(*) FROM sync.schema_fingerprint()),'inflight',sync.inflight());"""
    return json.loads(db(q))

def pair(writer,epoch):
    l,n=dbstate(local),dbstate(cloud)
    for s in (l,n):
        need(s['version']=='4' and s['role_policy']=='owner-only-v1' and s['runtime']=='hybrid-runtime-v1' and s['tables']==69 and s['uncaptured']==0 and s['excluded']==0 and s['node'],'Capture/schema checks failed')
    need(l['node']!=n['node'],'Database node identities match unexpectedly')
    source,target=(l,n) if writer=='local' else (n,l)
    need(source['mode']=='writer' and int(source['epoch'])==epoch and target['mode']=='replica' and target['pending']==0,'Writer, epoch or replica check failed')
    return l,n

def mode(db, old, new, epoch):
    need(db("SELECT sync.set_mode('%s',ARRAY['%s'],%d,'Planned writer switch');"%(new,old,epoch))=='t','Database mode CAS failed')
    need(dbstate(db)['mode']==new,'Database mode verification failed')

def drain(db):
    until=time.monotonic()+90
    while True:
        if dbstate(db)['inflight']==0:
            return
        need(time.monotonic()<until,'Old writer did not drain; keep it fenced')
        time.sleep(2)

def sync(direction):
    src,dst=('local_url','neon_url') if direction=='local' else ('neon_url','local_url')
    js="""import {readFileSync} from 'node:fs';import {spawnSync} from 'node:child_process';const c=JSON.parse(readFileSync(0,'utf8'));const r=spawnSync(process.execPath,['--conditions=react-server','--import','tsx','scripts/sync-run.ts'],{env:{PATH:process.env.PATH,HOME:'/tmp',LANG:'C.UTF-8',NODE_ENV:'production',DATABASE_URL:c.src,SYNC_ENABLED:'true',SYNC_SOURCE_DATABASE_URL:c.src,SYNC_TARGET_DATABASE_URL:c.dst},stdio:['ignore','ignore','ignore'],timeout:900000});process.exit(r.status===0?0:1);"""
    run(['docker','exec','-i',app,'node','--input-type=module','-e',js],json.dumps({'src':c[src],'dst':c[dst]}),timeout=920)
    say('PASS: final journal synchronization')

def compare():
    for db in (local,cloud):
        s=dbstate(db)
        need(s['pending']==0 and s['inflight']==0 and s['uncaptured']==0 and s['excluded']==0,'Journal or capture verification failed')
    ca,cb=[json.loads(db(sqls['CATALOG'])) for db in (local,cloud)]
    # Sequence last values may legitimately diverge; compare their definitions here.
    for x in (ca,cb):
        x['sequences']=[v[:-1] for v in x['sequences']]
    need(ca==cb and len(ca['tables'])==69,'Full catalog mismatch')
    a,b=[db(sqls['DIGEST']) for db in (local,cloud)]
    need(sorted(a.splitlines())==sorted(b.splitlines()) and len(a.splitlines())==69,'Full row digest mismatch')
    say('PASS: all 69 schemas and row digests match; journals empty')

def health(url,writer,primary=True):
    try:
        from urllib.request import build_opener, HTTPRedirectHandler, Request
        from urllib.error import HTTPError
        class NoRedirect(HTTPRedirectHandler):
            def redirect_request(self, *args, **kwargs): return None
        opener=build_opener(NoRedirect())
        def get(u):
            with opener.open(Request(u, headers={'Cache-Control':'no-cache','Accept':'application/json'}), timeout=18) as r:
                need(r.status==200,'Unexpected health response')
                return json.loads(r.read(16384))
        try:
            h=get(url)
        except HTTPError as ex:
            if url=='https://surveyxdigital.com/api/health/ready' and ex.code in (301,302,307,308) and ex.headers.get('Location')=='https://www.surveyxdigital.com/api/health/ready':
                h=get('https://www.surveyxdigital.com/api/health/ready')
            else:
                return False
        return h.get('status')=='ready' and h.get('deployment')==writer and h.get('role')==('primary' if primary else 'standby') and h.get('writeReady') is primary and all(h.get('checks',{}).get(k) is True for k in ('config','database','schema'))
    except Exception:
        return False

def gateways(writer, primary=True):
    for host in HOSTS:
        url='https://'+host+'/api/health/ready'
        ok=False
        for _ in range(4):
            if health(url,writer,primary): ok=True;break
            time.sleep(3)
        need(ok,'Gateway health failed: '+host)
        say('PASS: '+host+' -> '+writer+(' primary' if primary else ' standby'))

def backups():
    for unit in ('surveyx-local-primary-backup.service','surveyx-mcp-backup.service'):
        v=dict(x.split('=',1) for x in run(['systemctl','show',unit,'-p','LoadState','-p','ActiveState','-p','Result','-p','ExecMainStatus']).splitlines())
        need(v.get('LoadState')=='loaded' and v.get('ActiveState')=='inactive' and v.get('Result')=='success' and v.get('ExecMainStatus')=='0','Backup incomplete or failed: '+unit)
    cloud_backups = [p for p in Path('/home').glob('*/surveyx-backups') if fingerprint(str(p))=='e940dc06c9c9508419bfd2433e3e2a811150b809db38c5fed6d63aa6e14b23e1']
    need(len(cloud_backups)==1,'Expected owner backup directory not found')
    for folder,pattern in [('/var/backups/surveyx-local','local-primary-*.dump'),(str(cloud_backups[0]),'auto-*.dump')]:
        files=[p for p in Path(folder).glob(pattern) if p.is_file() and not p.is_symlink() and p.stat().st_size>0]
        need(bool(files),'No completed backup in '+folder)
        latest=max(files,key=lambda p:p.stat().st_mtime)
        need(0<=time.time()-latest.stat().st_mtime<86400,'Backup older than 24 hours: '+folder)
        # Use catalog check in addition to the already configured local isolated restore job.
        run(['pg_restore','--list',str(latest)],timeout=60)
        say('PASS: recent readable archive '+latest.name)


def verify_stable_authority(expected):
    current=authority()
    need(all(current.get(k)==expected.get(k) for k in ('state','writer','epoch')),'Writer authority changed; stop')


def direct_cutover(execute):
    global STEP
    STEP='read-only cloud and database preflight'
    s=authority();e=s.get('epoch')
    need(s.get('state')=='LOCAL_ACTIVE' and s.get('writer')=='local' and type(e) is int,'Expected LOCAL_ACTIVE; do not rerun after a partial change')
    l,n=pair('local',e)
    say('Authority: LOCAL_ACTIVE epoch '+str(e))
    say('Local journal: '+str(l['pending'])+'; Neon journal: '+str(n['pending']))
    backups()
    gateways('cloud',False)
    verify_stable_authority(s)
    if not execute:
        say('SUCCESS: DIRECT CLOUD PREFLIGHT PASSED; NO CHANGES')
        return
    STEP='fence Ubuntu writer'
    s=transition(s,'LOCAL_SUSPECT','none')
    mode(local,'writer','fenced',s['epoch'])
    drain(local)
    STEP='drain and verify equality'
    pending=dbstate(local)['pending']
    if pending:
        say('Final drain: '+str(pending)+' pending journal rows; preserving those writes')
        sync('local')
    else:
        say('No pending local journal rows; no replication run needed')
    compare()
    verify_stable_authority(s)
    need(dbstate(local)['mode']=='fenced' and dbstate(cloud)['mode']=='replica','Expected fenced source and replica target; stop')
    STEP='promote verified Neon target'
    cloud('SELECT sync.fix_sequences();')
    mode(local,'fenced','replica',s['epoch']+1)
    mode(cloud,'replica','writer',s['epoch']+1)
    s=transition(s,'CLOUD_ACTIVE','cloud')
    l,n=pair('cloud',s['epoch'])
    need(l['mode']=='replica' and n['mode']=='writer' and int(l['epoch'])==int(n['epoch'])==s['epoch'],'Promotion role/epoch verification failed')
    verify_stable_authority(s)
    say('SUCCESS: NEON SOLE DATABASE WRITER VERIFIED; UBUNTU IS REPLICA')
    say('Cloud authority epoch '+str(s['epoch']))
    say('Vercel application still requires a fresh deployment with its obsolete gate removed.')
    say('Keep temporary authority endpoint enabled until Vercel is verified writable.')


def main():
    global c,admin,cloudenv,pg,app,sqls,STEP
    p=argparse.ArgumentParser(description=__doc__)
    opts=p.add_mutually_exclusive_group()
    opts.add_argument('--check',action='store_true',help='Read-only preflight (default)')
    opts.add_argument('--execute',action='store_true',help='Explicit owner command: fence Ubuntu and promote the already-synced Neon target')
    p.add_argument('--authority-url',required=True,help='Exact owner-authorized authenticated HTTPS authority endpoint')
    p.add_argument('--confirm-existing-neon',action='store_true',help='Confirm Vercel DATABASE_URL points to the same existing synced Neon database, not another project or branch')
    args=p.parse_args()
    if args.execute and not args.confirm_existing_neon:
        p.error('--execute requires --confirm-existing-neon')
    STEP='initial checks'
    try:
        initialize_and_execute(args)
    except Exception as exc:
        say('STOP at '+STEP+': '+(str(exc) if isinstance(exc,RuntimeError) else type(exc).__name__))
        say('No automatic rollback. Do not rerun if any writer role was changed. Inspect current authority and DB modes.')
        return 1
    return 0


def initialize_and_execute(args):
    global c,admin,cloudenv,pg,app,sqls,AUTHORITY_ENDPOINT
    need(os.geteuid()==0,'Run as root')
    need(fingerprint(args.authority_url)==AUTHORITY_FINGERPRINT,'Unexpected authority endpoint')
    AUTHORITY_ENDPOINT=args.authority_url
    os.umask(0o077)
    lock=open('/run/lock/surveyx-production-operation.lock','a')
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    for path in (C, GRANT, D/'writer-admin.token'):
        attrs=path.lstat()
        need(not path.is_symlink() and path.is_file() and attrs.st_uid==0 and not attrs.st_mode & 0o077,'Expected root-private owner configuration: '+path.name)
    grant=json.loads(GRANT.read_text())
    need(grant.get('planned_switch') is True and type(grant.get('expires')) is int and grant['expires']>time.time(),'Owner planned-switch grant missing or expired')
    c=json.loads(C.read_text());admin=(D/'writer-admin.token').read_text().strip()
    need(bool(admin),'Owner authority credential absent')
    need(fingerprint(c['authority_url'])=='fd1a52b11a989c40738b0abf63468785acf470397839a4a7556148a9a997dce4','Unexpected authority URL')
    need(c.get('operator_lock_confirmed') is True,'Operator lock not configured')
    u=urlsplit(c['neon_url']);l=urlsplit(c['local_url'])
    need(u.hostname and u.username and u.password and fingerprint(u.hostname,u.path,unquote(u.username))=='9ceb270220fdcd46c359c4b598ea8f1a85461d4a9de9791aa0a6ba6924e11f8e','Unexpected cloud target')
    need(l.hostname and fingerprint(l.hostname,l.path)==LOCAL_TARGET_FINGERPRINT,'Unexpected local target')
    cloudenv={k:v for k,v in os.environ.items() if not k.startswith('PG')}
    cloudenv.update(PGHOST=u.hostname,PGPORT=str(u.port or 5432),PGUSER=unquote(u.username),PGPASSWORD=unquote(u.password),PGDATABASE=u.path.lstrip('/'),PGSSLMODE='verify-full',PGSSLROOTCERT='/etc/ssl/certs/ca-certificates.crt',PGCONNECT_TIMEOUT='15')
    pg,app=cid(l.hostname),cid(app_service())
    sqls = {'DIGEST': "SET timezone='UTC'; SET datestyle='ISO, YMD'; SET extra_float_digits=3; SET bytea_output='hex'; SET search_path=pg_catalog,public;\nSELECT format('SELECT %L,count(*)::text,encode(sha256(convert_to(coalesce(string_agg(h,%L ORDER BY h),%L),%L)),%L) FROM (SELECT encode(sha256(convert_to(to_jsonb(t)::text,%L)),%L) h FROM public.%I t) q;',c.relname,'','','UTF8','hex','UTF8','hex',c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p') ORDER BY c.relname \\gexec\n", 'CATALOG': "SET search_path=pg_catalog,public;\nWITH t AS (SELECT c.oid,c.relname name,c.relkind,c.relpersistence,c.relrowsecurity,c.relforcerowsecurity,c.relreplident FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p')),\ns AS (SELECT name,jsonb_build_object(\n 'table',jsonb_build_array(relkind,relpersistence,relrowsecurity,relforcerowsecurity,relreplident),\n 'columns',COALESCE((SELECT jsonb_agg(jsonb_build_array(a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,pg_get_expr(d.adbin,d.adrelid),a.attidentity,a.attgenerated,CASE WHEN a.attcollation=0 THEN NULL ELSE a.attcollation::regcollation::text END) ORDER BY a.attnum) FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum WHERE a.attrelid=t.oid AND a.attnum>0 AND NOT a.attisdropped),'[]'::jsonb),\n 'constraints',COALESCE((SELECT jsonb_agg(jsonb_build_array(c.conname,pg_get_constraintdef(c.oid,false),c.convalidated,c.condeferrable,c.condeferred) ORDER BY c.conname) FROM pg_constraint c WHERE c.conrelid=t.oid),'[]'::jsonb),\n 'indexes',COALESCE((SELECT jsonb_agg(jsonb_build_array(ic.relname,pg_get_indexdef(ic.oid),i.indisvalid,i.indisready) ORDER BY ic.relname) FROM pg_index i JOIN pg_class ic ON ic.oid=i.indexrelid WHERE i.indrelid=t.oid),'[]'::jsonb),\n 'triggers',COALESCE((SELECT jsonb_agg(jsonb_build_array(g.tgname,pg_get_triggerdef(g.oid,false),g.tgenabled) ORDER BY g.tgname) FROM pg_trigger g WHERE g.tgrelid=t.oid AND NOT g.tgisinternal),'[]'::jsonb),\n 'policies',COALESCE((SELECT jsonb_agg(jsonb_build_array(p.policyname,p.roles,p.permissive,p.cmd,p.qual,p.with_check) ORDER BY p.policyname) FROM pg_policies p WHERE p.schemaname='public' AND p.tablename=t.name),'[]'::jsonb)\n ) sig FROM t)\nSELECT jsonb_build_object('tables',COALESCE((SELECT jsonb_object_agg(name,sig) FROM s),'{}'::jsonb),'sequences',COALESCE((SELECT jsonb_agg(jsonb_build_array(sequencename,data_type::text,start_value,min_value,max_value,increment_by,cycle,cache_size,last_value) ORDER BY sequencename) FROM pg_sequences WHERE schemaname='public'),'[]'::jsonb));\n"}
    direct_cutover(args.execute)


if __name__=='__main__':
    raise SystemExit(main())
