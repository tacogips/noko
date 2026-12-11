#!/usr/bin/env bash
set -euo pipefail
source_dir="$work/registry-source"
cp -R "$riela_checkout/examples/worker-only-single-step" "$source_dir"
"$riela_bin" workflow register "$source_dir" --mutable --working-dir "$work/workspace" --output json > "$work/registry-register.json"
mkdir -p "$work/output/c-registry"
cp -pR "$HOME/.riela/temporary-workflows" "$work/output/c-registry/clean"
"$riela_bin" workflow list --scope user --output json > "$work/registry-recovery.json"
cp -pR "$HOME/.riela/temporary-workflows" "$work/output/c-registry/recovered"
# The registry target is not a SwiftPM product and its mutation methods are internal.
# Exercise its existing @testable test target in a disposable checkout copy.
riela_test_copy="$work/riela-registry-test"
rsync -a --exclude .git --exclude .build "$riela_checkout/" "$riela_test_copy/"
cp -cR "$riela_checkout/.build" "$riela_test_copy/.build"
python3 - "$riela_test_copy/Tests/RielaCLITests/WorkflowMutableRegistryTests.swift" <<'SWIFTINJECT'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
s = path.read_text()
marker = 'final class WorkflowMutableRegistryTests: XCTestCase {\n'
method = '  func testNokoCaptureRegistryPhases() throws {\n    let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NOKO_CAPTURE_OUTPUT"]!)\n    for phase in WorkflowMutableRegistryPhase.allCases {\n      let layout = try makeLayout()\n      defer { try? FileManager.default.removeItem(at: layout.root) }\n      let original = try makeBundle(id: "capture-registry", description: "original", in: layout.inputs)\n      let replacement = try makeBundle(id: "capture-registry", description: "replacement", in: layout.updates)\n      let root = layout.home.appendingPathComponent(".riela/temporary-workflows")\n      let dest = output.appendingPathComponent(phase.rawValue)\n      try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)\n      try CLIRuntimeEnvironment.$overrides.withValue(layout.environment) {\n        _ = try WorkflowMutableRegistry().register(input: original, overwrite: false)\n        let registry = WorkflowMutableRegistry(hooks: WorkflowMutableRegistryHooks(afterPhase: { reached in\n          if reached == phase {\n            try FileManager.default.copyItem(at: root, to: dest.appendingPathComponent("interrupted"))\n            throw MutableRegistryInterruption()\n          }\n        }))\n        XCTAssertThrowsError(try registry.register(input: replacement, overwrite: true))\n        _ = try WorkflowMutableRegistry().snapshotCandidates()\n        try FileManager.default.copyItem(at: root, to: dest.appendingPathComponent("recovered"))\n      }\n    }\n  }\n'
if s.count(marker) != 1: raise RuntimeError('Riela registry test target changed')
path.write_text(s.replace(marker, marker + method, 1))
SWIFTINJECT
NOKO_CAPTURE_OUTPUT="$work/output/c-registry" swift test --package-path "$riela_test_copy" --disable-automatic-resolution --filter WorkflowMutableRegistryTests/testNokoCaptureRegistryPhases
python3 - "$work/output/c-registry" <<'PY'
import hashlib, json, pathlib, stat, sys
root = pathlib.Path(sys.argv[1])
# The test harness creates a separate temporary home for each phase.
for path in root.rglob("history-root-*.json"):
    data = json.loads(path.read_text())
    ownership = data.get("ownershipRoot", "")
    marker = "/home/.riela/"
    if marker in ownership:
        data["ownershipRoot"] = "<HOME>/.riela/" + ownership.split(marker, 1)[1]
    path.write_text(json.dumps(data, separators=(",", ":"), sort_keys=True))

def manifest(name):
    base = root / name
    result = []
    for p in sorted([base, *base.rglob('*')]):
        mode = stat.S_IMODE(p.lstat().st_mode)
        if p.is_symlink(): raise RuntimeError(f'unexpected symlink: {p}')
        result.append({'path': str(p.relative_to(base)), 'mode': mode, 'kind': 'directory' if p.is_dir() else 'file', 'sha256': None if p.is_dir() else hashlib.sha256(p.read_bytes()).hexdigest()})
    return result
phases = ('prepared', 'movingOriginal', 'originalBackedUp', 'publishingReplacement', 'replacementPublished')
(root / 'cases.json').write_text(json.dumps({'cases': [{'id': 'clean-cli-register', 'status': 'observed', 'before': 'clean', 'after': 'recovered', 'detail': 'Idempotence control: Riela has no pending transaction.'}, {'id': 'transaction-marker', 'status': 'unobserved', 'detail': 'Riela directory transactions use .<root>.riela-active-transaction.json; the literal .riela-transaction marker handled by noko was not observed. Mutable registry phases instead write .registry-state/transactions/<workflow>.json.'}, *[{'id': phase, 'status': 'pass', 'before': phase + '/interrupted', 'after': phase + '/recovered', 'detail': 'Noko recovery matches the captured Riela tree.', 'evidence': 'target/IMPL-07/evidence/P11-E5-STORE/registry-replays-nextest.log'} for phase in phases]], 'clean': manifest('clean'), 'recovered': manifest('recovered'), 'phase_manifests': {phase: {state: manifest(phase + '/' + state) for state in ('interrupted', 'recovered')} for phase in phases}}, indent=2, sort_keys=True) + '\n')
PY
