#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
if [ "$#" -eq 0 ]; then printf 'Specify history, package, session, registry and/or filecompat\n' >&2; exit 2; fi
riela_checkout=${RIELA_CHECKOUT:-$(dirname "$root")/riela}
riela_bin=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$(command -v riela)")
work=$(mktemp -d "${TMPDIR:-/tmp}/noko-interop.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
export CARGO_TERM_QUIET=true
mkdir -p "$work/home" "$work/noko-state" "$work/output" "$work/workspace"
export root work riela_checkout riela_bin
cd "$root"
mise exec -- cargo build --locked --offline
export HOME="$work/home" NOKO_STATE_DIR="$work/noko-state"
"$root/target/debug/noko" version > "$work/noko-version.txt"
for scenario in "$@"; do
  case "$scenario" in
    history|package|session|registry|filecompat) bash "$root/scripts/interop/scenarios/$scenario.sh" ;;
    *) printf 'Unknown scenario: %s\n' "$scenario" >&2; exit 2 ;;
  esac
done
python3 - "$root" "$work" "$riela_bin" "$riela_checkout" <<'PY'
import hashlib, json, pathlib, subprocess, sys
root, work, binary, checkout = map(pathlib.Path, sys.argv[1:])
def digest(path): return hashlib.sha256(path.read_bytes()).hexdigest()
inputs = ['crates/tooling/noko-formal-harness/src/interop/normalize.rs', 'scripts/interop/capture.sh', 'scripts/interop/scenarios/history.sh', 'scripts/interop/scenarios/package.sh', 'scripts/interop/scenarios/session.sh']
inputs += [f'crates/tooling/noko-formal-harness/{kind}/interop{prefix}{name}.rs' for name in ('registry', 'filecompat') for kind, prefix in (('src', '/'), ('tests', '_')) if (work / 'output' / ('c-registry' if name == 'registry' else 'f-filecompat')).is_dir()]
inputs += [f'scripts/interop/scenarios/{name}.sh' for name in ('registry', 'filecompat') if (work / 'output' / ('c-registry' if name == 'registry' else 'f-filecompat')).is_dir()]
commit = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
metadata = {'riela_version': subprocess.check_output([str(binary), '--version'], text=True).strip(), 'riela_binary': str(binary), 'riela_binary_sha256': digest(binary), 'riela_commit': commit, 'design_baseline': '53f3a229', 'baseline_matches': commit.startswith('53f3a229'), 'digests': {p: digest(root / p) for p in inputs}, 'noko_version': (work / 'noko-version.txt').read_text().strip()}
for directory in ('c-registry', 'f-filecompat'):
    if (work / 'output' / directory).is_dir():
        (work / 'output' / directory / 'provenance.json').write_text(json.dumps(metadata, indent=2, sort_keys=True) + '\n')
if any((work / 'output' / directory).is_dir() for directory in ('d-history', 'e-package', 'a-session', 'b-resume')):
    (work / 'output/provenance.json').write_text(json.dumps(metadata, indent=2, sort_keys=True) + '\n')
PY
mkdir -p "$root/testdata/golden/interop"
for item in "$work"/output/*; do
  name=$(basename "$item")
  if [ -e "$root/testdata/golden/interop/$name" ]; then chmod -R u+w "$root/testdata/golden/interop/$name"; fi
  rm -rf "$root/testdata/golden/interop/$name"
  cp -R "$item" "$root/testdata/golden/interop/$name"
done
