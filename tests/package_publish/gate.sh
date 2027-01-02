#!/bin/sh
# Gate of verify:package-publish. Run through `.raven/raven builds run`.
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
tests=tests/package_publish
python -B "$deps" odin/pkgpublish --require odin/pkgindex --require odin/pkgregistry --forbid odin/pkgpublish/local --forbid odin/pkgcli --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pkgpublish/local --require odin/pkgpublish --require odin/pkgview --forbid odin/pkgcli --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pkgpublish/replay --require odin/pkgpublish --require vendor/raven/quint-odin --forbid odin/pkgcli --forbid odin/cmd
python -B "$deps" odin/pkgcli --require odin/pkgpublish --require odin/pkgpublish/local --forbid odin/cmd

# Production sources must not carry fixture answers.
if grep -rnE --include='*.odin' --exclude='*_test.odin' 'sample-publish|@team/tool|owner/published' odin/pkgpublish odin/pkgcli; then
  echo "fixture answer in production source"; exit 1
fi

python -B scripts/migration/formal.py .raven/raven lean prove odin/pkgpublish/proofs/Publish.lean
python -B scripts/migration/formal.py .raven/raven quint check odin/pkgpublish/model.qnt
python -B scripts/migration/formal.py quint run odin/pkgpublish/model.qnt --main=model --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
mkdir "$work/traces"
python -B scripts/migration/formal.py quint test odin/pkgpublish/model.qnt --main=model --match='Test$' --backend rust --seed=12345 --out-itf "$work/traces/{test}.itf.json"
vetted=pkgview,pkgcli,pkgarchive,pkgindex,pkgregistry,pkgpublish,pkgpublish_local
odin build odin/pkgpublish/replay $check_plain -vet -vet-packages:main,pkgpublish -out:"$work/replay"
python -B scripts/fault_controls.py verify:package-publish define PUBLISH_MUTANT odin/pkgpublish dirty stale
if [ -n "$check_controls" ]; then
  for mutant in dirty stale; do
    odin build odin/pkgpublish/replay $check_plain -vet -vet-packages:pkgpublish -define:PUBLISH_MUTANT="$mutant" -out:"$work/replay-$mutant"
  done
fi
for name in success dryRun dryRunPr deferredPr prBaseOnly dirtyCheckout staleSource missingConfirm packageIdMismatch destinationExists interruptedStage; do
  test -s "$work/traces/${name}Test.itf.json"
  "$work/replay" "$work/traces/${name}Test.itf.json"
done
if [ -n "$check_controls" ]; then
  for pair in dirty:dirtyCheckout stale:staleSource; do
    mutant=${pair%:*}
    code=0
    "$work/replay-$mutant" "$work/traces/${pair#*:}Test.itf.json" > "$work/$mutant.log" 2>&1 || code=$?
    cat "$work/$mutant.log"
    test "$code" -eq 1
    grep -q STATE_MISMATCH "$work/$mutant.log"
    grep -q outcome "$work/$mutant.log"
  done
fi

for mode in $check_modes; do
  mkdir "$work/$mode"
  for spec in pkgpublish:4 pkgpublish/local:3; do
    package=${spec%:*}
    binary=$(basename "$package")
    out=$(odin test "odin/$package" -vet -vet-packages:"$vetted" -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode/$binary-test" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished ${spec#*:} tests?"
  done
  odin build "$tests/consumer" -vet -o:"$mode" -out:"$work/$mode/consumer"
  "$work/$mode/consumer"
  odin build odin/cmd/noko -vet -vet-packages:main,"$vetted" -o:"$mode" -out:"$work/$mode/noko"
done
python -B "$tests/cli.py" "$work/none/noko" ${check_release:+"$work/speed/noko"}
