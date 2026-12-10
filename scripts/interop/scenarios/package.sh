#!/usr/bin/env bash
set -euo pipefail
source_dir="$work/package-source"
cp -R "$riela_checkout/examples/worker-only-single-step" "$source_dir"
"$riela_bin" package init "$source_dir" --package-name interop-single --working-dir "$work/workspace" --output json > "$work/init.json"
mkdir -p "$work/output/e-package/single" "$work/output/e-package/archive" "$work/package-single" "$work/package-archive"
"$riela_bin" package install "$source_dir" --working-dir "$work/package-single" --output json > "$work/single.json"
"$riela_bin" package pack "$source_dir" --destination "$work/single.rielapkg" --working-dir "$work/workspace" --output json > "$work/pack.json"
"$riela_bin" package install "$work/single.rielapkg" --working-dir "$work/package-archive" --output json > "$work/archive.json"
cp -R "$source_dir" "$work/output/e-package/source"
cp "$work/single.rielapkg" "$work/output/e-package/archive/source.rielapkg"
for kind in single archive; do
  cp "$work/package-$kind/riela-lock.json" "$work/output/e-package/$kind/riela-lock.json"
  cp -R "$work/package-$kind/.riela/packages" "$work/output/e-package/$kind/installed"
done
mkdir -p "$work/local-registry/packages" "$work/package-parent" "$work/output/e-package/dependency"
cp -R "$riela_checkout/examples/worker-only-single-step" "$work/local-registry/packages/interop-dep"
cp -R "$riela_checkout/examples/worker-only-single-step" "$work/parent-source"
"$riela_bin" package init "$work/local-registry/packages/interop-dep" --package-name interop-dep --working-dir "$work/workspace" --output json > "$work/dep-init.json"
"$riela_bin" package init "$work/parent-source" --package-name interop-parent --working-dir "$work/workspace" --output json > "$work/parent-init.json"
python3 - "$work/parent-source/riela-package.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); manifest = json.loads(p.read_text()); manifest['dependencies'] = ['interop-dep']; p.write_text(json.dumps(manifest, sort_keys=True, indent=2) + '\n')
PY
"$riela_bin" package install "$work/parent-source" --local-path "$work/local-registry" --working-dir "$work/package-parent" --output json > "$work/parent.json"
cp "$work/package-parent/riela-lock.json" "$work/output/e-package/dependency/riela-lock.json"
cp -R "$work/package-parent/.riela/packages" "$work/output/e-package/dependency/installed"
cp -R "$work/parent-source" "$work/output/e-package/dependency/parent-source"
cp -R "$work/local-registry/packages/interop-dep" "$work/output/e-package/dependency/dep-source"
python3 - "$work" "$work/output/e-package" <<'PY'
import json, os, pathlib, sys
raw_work, output = sys.argv[1], pathlib.Path(sys.argv[2])
roots = sorted({raw_work, os.path.normpath(raw_work), os.path.realpath(raw_work)}, key=len, reverse=True)
def normalize(value):
    if isinstance(value, str):
        for root in roots: value = value.replace(root, '<TEMP>')
        return value
    if isinstance(value, list): return [normalize(x) for x in value]
    if isinstance(value, dict): return {k: normalize(v) for k, v in value.items()}
    return value
for path in output.glob('*/riela-lock.json'):
    path.write_text(json.dumps(normalize(json.loads(path.read_text())), sort_keys=True, indent=2) + '\n')
(output / 'directions.json').write_text(json.dumps({'noko_to_riela': 'unobservable: riela reads riela-lock.json, not noko-lock.json'}, sort_keys=True, indent=2) + '\n')
PY
