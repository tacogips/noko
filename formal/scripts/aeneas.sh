#!/usr/bin/env bash
set -euo pipefail
if [[ ${NOKO_FORMAL_AENEAS:-} != 1 ]]; then
  echo 'formal:aeneas skipped (opt-in)'
  exit 0
fi
cd "$(dirname "$0")/../.."
eval "$(mise exec python@3.13 -- python3 - <<'PINS'
import shlex, tomllib
with open('formal/aeneas/pins.toml', 'rb') as f:
    pins = tomllib.load(f)
for name in ('aeneas', 'rust', 'lean', 'mathlib'):
    print(f'{name}_pin={shlex.quote(pins[name])}')
PINS
)"
aeneas_dir=$(mise where "github:AeneasVerif/aeneas@$aeneas_pin")
rust_dir=$(mise where "rust@$rust_pin")
lean_dir=$(mise where "github:leanprover/lean4@$lean_pin")
[[ $("$aeneas_dir/aeneas" -version) == "aeneas $aeneas_pin" ]]
rust_version=$(mise exec "rust@$rust_pin" -- rustc --version --verbose)
[[ $rust_version == *"commit-date: ${rust_pin#nightly-}"* ]]
[[ $("$lean_dir/bin/lean" --version) == *"version $lean_pin"* ]]
[[ -x "$aeneas_dir/charon" && -d "$aeneas_dir/backends/lean/.lake/packages/mathlib" ]]
mise exec python@3.13 -- python3 - "$aeneas_dir" "$rust_pin" "$lean_dir" "$mathlib_pin" <<'PY'
import json, pathlib, re, shutil, subprocess, sys, tomllib
root = pathlib.Path.cwd()
aeneas = pathlib.Path(sys.argv[1])
rust_pin, lean_dir, mathlib_pin = sys.argv[2:]
manifest = tomllib.loads((root / 'formal/aeneas/kernels.toml').read_text())
out = root / 'target/formal-aeneas'
for generated in ('llbc', 'lean'):
    shutil.rmtree(out / generated, ignore_errors=True)
for group in dict.fromkeys(k['group'] for k in manifest['kernel']):
    kernels = [k for k in manifest['kernel'] if k['group'] == group]
    for crate in dict.fromkeys(k['item'].split('::')[0] for k in kernels):
        items = [k for k in kernels if k['item'].split('::')[0] == crate]
        source = root / items[0]['source']
        crate_dir = next(p for p in source.parents if (p / 'Cargo.toml').exists())
        llbc = out / 'llbc' / group / (crate + '.llbc')
        llbc.parent.mkdir(parents=True, exist_ok=True)
        args = [str(aeneas / 'charon'), 'cargo', '--preset=aeneas', '--dest-file', str(llbc)]
        for item in items:
            args += ['--start-from', item['item']]
        subprocess.run(['mise', 'exec', f'rust@{rust_pin}', '--', *args, '--', '--manifest-path', str(crate_dir / 'Cargo.toml'), '--locked', '--offline'], check=True)
        # Separate groups can contain several crates; their generated module names must not collide.
        dest = out / 'lean' / group
        dest.mkdir(parents=True, exist_ok=True)
        subprocess.run([str(aeneas / 'aeneas'), '-backend', 'lean', '-dest', str(dest), str(llbc)], check=True)
pkg = out / 'pkg'
pkg.mkdir(parents=True, exist_ok=True)
template = (root / 'formal/aeneas/lakefile.toml.in').read_text()
template = template.replace('@AENEAS_LEAN@', str(aeneas / 'backends/lean'))
template = template.replace('@NOKOSPEC@', str(root / 'formal'))
(pkg / 'lakefile.toml').write_text(template)
shutil.rmtree(pkg / 'Equiv', ignore_errors=True)
shutil.copytree(root / 'formal/aeneas/Equiv', pkg / 'Equiv')
# Resolve every transitive dependency to the pre-fetched local checkout. Lake
# can therefore load the workspace without updating or fetching dependencies.
aeneas_lean = aeneas / 'backends/lean'
upstream = json.loads((aeneas_lean / 'lake-manifest.json').read_text())
mathlib = next(p for p in upstream['packages'] if p['name'] == 'mathlib')
if mathlib.get('inputRev') != f'v{mathlib_pin}':
    raise SystemExit('Aeneas mathlib version does not match pins.toml')
def path_entry(name, path, config, inherited):
    return dict(name=name, scope='', type='path', dir=str(path), copy=False,
                inherited=inherited, configFile=config, manifestFile='lake-manifest.json')
entries = [path_entry('Aeneas', aeneas_lean, 'lakefile.lean', False),
           path_entry('NokoSpec', root / 'formal', 'lakefile.toml', False)]
for dep in upstream['packages']:
    local = aeneas_lean / '.lake/packages' / dep['name']
    if not local.is_dir():
        raise SystemExit(f'missing pre-fetched Lake dependency: {dep["name"]}')
    entries.append(path_entry(dep['name'], local, dep['configFile'], True))
(pkg / 'lake-manifest.json').write_text(json.dumps(dict(version='1.3.0',
    packagesDir='.lake/packages', packages=entries, name='NokoAeneas',
    lakeDir='.lake', fixedToolchain=False), indent=2) + '\n')
# Each group has its own source directory. Declare generated modules as globs
# so Lake can build them and Equiv can import them.
seen = set()
with (pkg / 'lakefile.toml').open('a') as lakefile:
    for group in dict.fromkeys(k['group'] for k in manifest['kernel']):
        source_dir = out / 'lean' / group
        modules = sorted({'.'.join(p.relative_to(source_dir).with_suffix('').parts)
                          for p in source_dir.rglob('*.lean')})
        if not modules:
            raise SystemExit(f'no Lean modules generated for {group}')
        overlap = seen.intersection(modules)
        if overlap:
            raise SystemExit(f'generated Lean module collision: {sorted(overlap)}')
        seen.update(modules)
        globs = modules
        lakefile.write('\n[[lean_lib]]\nname = ' + json.dumps('Generated_' + group)
                       + '\nsrcDir = ' + json.dumps(str(source_dir))
                       + '\nglobs = ' + json.dumps(globs) + '\n')
subprocess.run([str(pathlib.Path(lean_dir) / 'bin/lake'), '--no-cache', 'build',
                *('Generated_' + group for group in dict.fromkeys(k['group'] for k in manifest['kernel'])),
                'Equiv'], cwd=pkg, check=True)
# A comment-only pilot cannot certify equivalence even if Lake accepts it.
fsafe = (pkg / 'Equiv/Fsafe.lean').read_text()
if not re.search(r'^\s*(?:theorem|lemma|example|#eval)\b', fsafe, re.MULTILINE):
    raise SystemExit('Fsafe equivalence checks have not been implemented')
PY
