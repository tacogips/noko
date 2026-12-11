#!/usr/bin/env bash
set -euo pipefail
out="$work/output/f-filecompat"
mkdir -p "$out" "$work/filecompat-registry/packages"
cp -R "$riela_checkout/examples/worker-only-single-step" "$out/workflow"
cp -R "$riela_checkout/examples/telegram-agent-trio-time-signal" "$out/addon-workflow"
"$riela_bin" workflow register "$out/workflow" --mutable --overwrite --working-dir "$work/workspace" --output json > "$work/filecompat-register.json"
"$riela_bin" workflow validate worker-only-single-step --scope user --output json > "$out/workflow-validation.json"
cp -R "$out/workflow" "$work/filecompat-registry/packages/interop-filecompat"
"$riela_bin" package init "$work/filecompat-registry/packages/interop-filecompat" --package-name interop-filecompat --working-dir "$work/workspace" --output json > "$work/filecompat-init.json"
"$riela_bin" package registry index "$work/filecompat-registry" --working-dir "$work/workspace" --output json > "$work/filecompat-index.json"
cp -R "$work/filecompat-registry" "$out/registry"
python3 - "$out" "$work" <<'PY'
import json, os, pathlib, sys
out = pathlib.Path(sys.argv[1])
validation = json.loads((out / 'workflow-validation.json').read_text())
for temp in (sys.argv[2], os.path.realpath(sys.argv[2])):
    validation['workflowDirectory'] = validation['workflowDirectory'].replace(temp, '<TEMP>')
validation['workflowDirectory'] = validation['workflowDirectory'].replace('<TEMP>/home/', '<HOME>/')
(out / 'workflow-validation.json').write_text(json.dumps(validation, indent=2, sort_keys=True) + '\n')
cases = [
 {'id':'workflow-definition', 'status':'observed', 'path':'workflow/workflow.json', 'decision':'D25; P9-O3 decision 10'},
 {'id':'workflow-node-definition', 'status':'observed', 'path':'workflow/nodes/node-main-worker.json', 'decision':'D25; P9-O3 decision 10'},
 {'id':'registry-index', 'status':'observed', 'path':'registry/registry-index.json', 'decision':'D25; P9-O3 decision 10'},
 {'id':'package-catalog', 'status':'observed', 'path':'registry/packages/interop-filecompat/riela-package.json', 'decision':'D25; P9-O3 decision 10'},
 {'id':'workflow-schema', 'status':'observed', 'path':'workflow-validation.json', 'decision':'D25; P9-O3 decision 10', 'detail':'Riela validates workflow/workflow.json and its node definitions; no separately published JSON Schema was found.'},
 {'id':'catalog-riela-name', 'status':'observed', 'path':'addon-workflow/workflow.json', 'decision':'D25; P9-O3 decision 10', 'detail':'Riela example contains riela/time-signal and riela/chat-reply-worker add-on identifiers.'},
 {'id':'recording-mechanism-mode-path', 'status':'unobservable', 'decision':'D25; P9-O3 decision 10', 'detail':'RielaHook/HookContracts.swift exposes auto/off/required recording and redacted/metadata-only/full capture controls, but Sources/RielaCLI/ScopedParityCommands.swift:97-113 hook CLI only parses the event and does not invoke the recorder or write a recording path. The library API requires a Swift capture harness.'},
 {'id':'session-lock-exclusion', 'status':'superseded', 'decision':'D25; P9-O3 decision 10'},
 {'id':'distributed-worker-files', 'status':'superseded', 'decision':'D25; P9-O3 decision 10'},
]
(out / 'cases.json').write_text(json.dumps({'cases':cases}, indent=2, sort_keys=True) + '\n')
PY
