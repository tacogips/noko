#!/bin/sh
# Gate of verify:package-lifecycle. Run through `.raven/raven builds run`.
# Covers `registry remove`, archive `validate` and the two package routes.
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
tests=tests/package_lifecycle
python -B "$deps" tests/pkg_registry/replay --require odin/pkgregistry --require vendor/raven/quint-odin --forbid odin/pkgcli --forbid odin/cmd

python -B scripts/migration/formal.py .raven/raven lean prove odin/pkgregistry/proofs/Removal.lean
python -B scripts/migration/formal.py .raven/raven quint check odin/pkgregistry/removal.qnt
python -B scripts/migration/formal.py quint run odin/pkgregistry/removal.qnt --main=removal --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
mkdir "$work/removal"
python -B scripts/migration/formal.py quint test odin/pkgregistry/removal.qnt --main=removal --match='Test$' --backend rust --seed=12345 --out-itf "$work/removal/{test}.itf.json"
odin build tests/pkg_registry/replay $check_plain -vet -vet-packages:main,pkgregistry -out:"$work/removal/replay"
python -B scripts/fault_controls.py verify:package-lifecycle define REMOVAL_MUTANT tests/pkg_registry/replay url
if [ -n "$check_controls" ]; then
  odin build tests/pkg_registry/replay $check_plain -vet -vet-packages:pkgregistry -define:REMOVAL_MUTANT=url -out:"$work/removal/replay-url"
fi
for name in middle check missing last; do
  test -s "$work/removal/${name}Test.itf.json"
  "$work/removal/replay" "$work/removal/${name}Test.itf.json"
done
if [ -n "$check_controls" ]; then
  code=0
  "$work/removal/replay-url" "$work/removal/missingTest.itf.json" > "$work/removal/url.log" 2>&1 || code=$?
  cat "$work/removal/url.log"
  test "$code" -eq 1
  grep -q STATE_MISMATCH "$work/removal/url.log"
  grep -q outcome "$work/removal/url.log"
fi

vetted=pkgview,pkgcli,pkgarchive,pkgindex,pkgregistry
for mode in $check_modes; do
  mkdir "$work/$mode"
  for spec in pkgcli:9 pkgregistry:4; do
    package=${spec%:*}
    out=$(odin test "odin/$package" -vet -vet-packages:"$vetted" -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode/$package-test" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished ${spec#*:} tests?"
  done
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,"$vetted" -o:"$mode" -out:"$work/$mode/noko"
done
python -B "$tests/cli.py" "$work/none/noko" ${check_release:+"$work/speed/noko"}
