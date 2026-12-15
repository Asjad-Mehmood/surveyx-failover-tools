#!/usr/bin/env bash
# SurveyX Digital - public launcher for the reviewed private release.
# Contains no credentials or private application source. Preparation only.
set -Eeuo pipefail
umask 077
readonly COMMIT=203e296e34ebdb3c12bde74f34fc735e42dfaf40
verify_only=false
if [[ ${1:-} == --verify-only ]]; then verify_only=true; shift; fi
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  printf '%s\n' 'Usage: sudo bash surveyx-failover-all.sh [source.zip | source-directory]' 'Optional: --verify-only [source.zip | source-directory]' 'Default source: /root/surveyx-source.zip, or surveyx-source.zip beside the launcher.' 'Use the private source archive for the reviewed release. No production promotion or failback is enabled.'
  exit 0
fi
[[ $# -le 1 ]] || { echo 'Provide at most one source ZIP or directory.' >&2; exit 2; }
if [[ $verify_only != true && $EUID != 0 ]]; then
  echo 'Run with sudo.' >&2; exit 2
fi
for cmd in python3 git mktemp; do command -v "$cmd" >/dev/null || { echo "Missing dependency: $cmd" >&2; exit 2; }; done
work=$(mktemp -d /tmp/surveyx-failover.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'rc=$?; echo "STOP: launcher or preparation failed (exit $rc). Automatic promotion not enabled." >&2' ERR
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source=${1:-}
if [[ -z $source ]]; then
  for file in "$script_dir/surveyx-source.zip" /root/surveyx-source.zip; do
    if [[ -f $file ]]; then source=$file; break; fi
  done
fi
if [[ -z $source ]]; then
  echo "Provide the private source ZIP or extracted directory for reviewed commit $COMMIT." >&2
  echo 'Upload the ZIP as /root/surveyx-source.zip. Public launcher contains no private application source.' >&2
  exit 2
fi
[[ -d $source || -f $source ]] || { echo 'Source ZIP or directory not found.' >&2; exit 2; }
mkdir -m 0700 "$work/source"
python3 - "$source" "$work/source" <<'PY'
import hashlib
import pathlib
import stat
import sys
import zipfile

manifest = '''
a8c1929385c22879014cf32b364cd4ecac1abae5 infra/offline-failover/cloud-lease-lab.mjs
cd23073715df0b16468e96ee4cefd4fcc7de4f84 infra/offline-failover/coupled-lease-authority.mjs
4fadbe41ad8648d314d62f3c0136573e503a1652 infra/offline-failover/coupled-lease-authority.test.mjs
67a42aea7b22f949e3f920c0a4ebc31183b34c09 infra/offline-failover/lab-integration.mjs
29b9a0efcd2e5a9a6fc4dd1acc4dffd96b520d35 infra/offline-failover/lab-integration.test.mjs
053837a17443192efbfe1f9109b65cec1c99d6ea infra/offline-failover/lease-protocol.mjs
aac23cb401a4a6af09901a4615f74ab4f0ed4501 infra/offline-failover/lease-protocol.test.mjs
8ed8b342e9570925e3b187a97b6203a03ebfd533 infra/offline-failover/policy.mjs
9e71d7cb718dcb4ce5f666e9343f9867a60f62d3 infra/offline-failover/policy.test.mjs
903d0c1e4e2f3f2fcfc5dae1b96c7f3363a4fdbb infra/offline-failover/promotion-controller.mjs
4a28f6041166bc09887100cc53a90a8d832a0be2 infra/offline-failover/promotion-controller.test.mjs
dececd6654fbe4e6e65a226fbb43bc7a0901f9c6 infra/offline-failover/recovery-controller.mjs
2b008bf2cbd2d0c5f3589e29055a704f1b83b8a5 infra/offline-failover/recovery-controller.test.mjs
192e840a1e9f157cf88df9a2f05759da3ebf9b1d infra/offline-failover/replication-checkpoint.mjs
c3275f31a075ca537e69b76aec4389275845cea0 infra/offline-failover/replication-checkpoint.test.mjs
c541ba73406861c8f7410b352dcffd3abb2b30ab infra/offline-failover/replication-cycle.mjs
db9597881e08758830f5d5044f74d7cee1870595 infra/offline-failover/replication-cycle.test.mjs
1177ce532c24333f1088727e7a0c3578f15a6457 infra/offline-failover/writer-lease.lab.sql
f4da6f198107b640076f7f7a16c3b083fc4805c2 infra/offline-failover/writer-lease.test.sql
014ecf2d0021859dd721d35f67d3d1d6e055b5ba infra/offline-failover/run-postgres-lab.sh
172b9fbe66e83ffa528ff4449bd327d2dcd8d487 infra/offline-failover/run-replication-integration.sh
2204715a14d04248b2bbb3f6539ca94103b8b9f0 infra/offline-failover/prepare-failover.sh
7312817a93674da170db5abe09946e98c701380c infra/offline-failover/stage-replication-worker.sh
f1103d6a0ed227e818ac5259eaed59755ab1c570 infra/offline-failover/run-checkpoint-store-lab.sh
7209a1c68f2f2684a9e0288b7e82757d6edb9757 infra/offline-failover/run-all-remaining.sh
b3cd58b4bd3f06ca4ff8997798b71030edee970e infra/writer-authority/src/authority.ts
52c4addb43fc0f0e49fc376f6b16ed06060e6a64 infra/writer-authority/src/index.ts
a047e17e7df75eae11b70c084830dcd019e3f28d lib/deploy/writerState.ts
031060a20594a53b3eba6bb6d83bdb9af5158095 lib/sync/worker.ts
74dc60342934f64218562a7a80a7e2ccd51954e4 lib/sync/install.ts
48eb0ff7ea1e73dd6cd6c27ad785b54f12cd252b scripts/sync-run.ts
17adc12102076ef3a8d01ea9ed789e837553f4ce tests/sync.db.test.ts
62a62e6d5a2dbba8c85fe6bf36581dbbde77a957 tests/sync-worker-guards.test.ts
26736bde7003e5ea0f92bde85be19895ea425329 tests/writerAuthorityAtomic.test.ts
a2e406d1c4896b53d60ac26aff507c08b8e1c784 tests/writerAuthorityHeartbeat.test.ts
d795e25d7cde002d8f5b30ddeabbfed6a3f83a47 tsconfig.json
'''.strip()
expected = dict((p, h) for h, p in (line.split() for line in manifest.splitlines()))
src, dest = map(pathlib.Path, sys.argv[1:])
master = 'infra/offline-failover/run-all-remaining.sh'
max_size = 2 * 1024 * 1024

def save(rel, data):
    digest = hashlib.sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()
    if digest != expected[rel]:
        raise ValueError(f'Reviewed file hash mismatch: {rel}')
    out = dest / rel
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open('xb') as f:
        f.write(data)

try:
    if src.is_dir():
        src = src.resolve(strict=True)
        if not (src / master).is_file():
            matches = [p for p in src.iterdir() if p.is_dir() and not p.is_symlink() and (p / master).is_file()]
            if len(matches) != 1:
                raise ValueError('Cannot identify a single source directory')
            src = matches[0]
        for rel in expected:
            p = src / rel
            if p.is_symlink() or not p.is_file() or not p.resolve().is_relative_to(src) or p.stat().st_size > max_size:
                raise ValueError(f'Missing or unsafe source file: {rel}')
            save(rel, p.read_bytes())
    else:
        with zipfile.ZipFile(src) as z:
            candidates = [i.filename for i in z.infolist() if i.filename == master or (i.filename.endswith('/' + master) and len(i.filename.split('/')) == len(master.split('/')) + 1)]
            if len(candidates) != 1:
                raise ValueError('ZIP must contain exactly one reviewed repository root')
            prefix = candidates[0][:-len(master)]
            names = {}
            wanted = {prefix + rel for rel in expected}
            for i in z.infolist():
                if i.filename in wanted:
                    if i.filename in names:
                        raise ValueError(f'Duplicate archive member: {i.filename}')
                    names[i.filename] = i
            for rel in expected:
                i = names.get(prefix + rel)
                if i is None or i.is_dir() or stat.S_ISLNK(i.external_attr >> 16) or i.file_size > max_size:
                    raise ValueError(f'Missing or unsafe ZIP file: {rel}')
                with z.open(i) as f:
                    data = f.read(max_size + 1)
                if len(data) > max_size:
                    raise ValueError(f'File size exceeded: {rel}')
                save(rel, data)
    print(f'PASS: verified {len(expected)} reviewed source files; unrelated files ignored.')
except Exception as exc:
    print(f'STOP: source verification failed: {exc}', file=sys.stderr)
    sys.exit(2)
PY
for file in "$work/source/infra/offline-failover/"*.sh; do bash -n "$file"; done
printf 'PASS: reviewed shell scripts passed bash syntax checks.\n'
if [[ $verify_only == true ]]; then echo 'Verification only; no production operation performed.'; exit 0; fi
cd "$work/source"
printf '\nStarting guarded preparation. Automatic promotion and failback remain OFF.\n'
bash infra/offline-failover/run-all-remaining.sh
