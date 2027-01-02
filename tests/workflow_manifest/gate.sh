#!/bin/sh
# Gate of verify:workflow-manifest. Run through `.raven/raven builds run`.
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
tests=tests/workflow_manifest
python -B "$deps" odin/pkgcli --require odin/pkgview --forbid tests --forbid odin/cmd --forbid odin/runhost --forbid odin/runstore --forbid odin/flowrun --forbid vendor/hako
python -B "$deps" odin/cmd/noko --require odin/pkgcli
python -B "$deps" "$tests/replay" --require odin/pkgcli --require vendor/raven/quint-odin --forbid odin/cmd

# Production sources must not carry fixture answers.
if grep -rnE --include='*.odin' --exclude='*_test.odin' '@owner/example|900150983cd24fb0|aaaaaaaaaaaaaaaa' odin/pkgcli; then
  echo "fixture answer in production source"; exit 1
fi

python -B scripts/migration/formal.py .raven/raven lean prove "$tests/WorkflowManifest.lean"
python -B scripts/migration/formal.py .raven/raven quint check "$tests/model.qnt"
python -B scripts/migration/formal.py quint run "$tests/model.qnt" --main=model --invariant=inv --max-samples=1000 --max-steps=12 --seed=12345 --backend rust --verbosity=1
python -B scripts/migration/formal.py quint test "$tests/model.qnt" --main=model --match='Test$' --backend rust --seed=12345 --out-itf "$work/{test}.itf.json"

odin build "$tests/replay" $check_plain -vet -vet-packages:main,pkgcli -out:"$work/replay"
if [ -n "$check_controls" ]; then
  for mutant in basename precedence pin switch output; do
    odin build "$tests/replay" $check_plain -vet -vet-packages:pkgcli -define:MANIFEST_MUTANT="$mutant" -out:"$work/replay-$mutant"
  done
fi
python -B "$tests/replay.py" "$work"

for mode in $check_modes; do
  out=$(odin test "$tests/unit" -vet -vet-packages:workflow_manifest_unit,pkgcli -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/unit-$mode" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 6 tests"
  mkdir "$work/$mode"
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,pkgview,pkgcli -o:"$mode" -out:"$work/$mode/noko"
done

if odin check "$tests/probe_private" -vet -max-error-count:20 > "$work/probe-private.log" 2>&1; then
  echo "private probe compiled"; exit 1
fi
for name in parse_workflow_args workflow_decode unsupported_key semantic_problem read_manifest_file lacks_algorithm; do
  grep -q "'$name' is not exported by 'pkgcli'" "$work/probe-private.log"
done

python -B "$tests/cli.py" "$work/none/noko" ${check_release:+"$work/speed/noko"}
