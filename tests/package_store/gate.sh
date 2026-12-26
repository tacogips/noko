#!/bin/sh
# Gate of verify:package-store-sync. Run through `.raven/raven builds run`.
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
tests=tests/package_store
python -B "$deps" odin/pkgstore --forbid odin/cmd --forbid odin/pkgcli --forbid odin/runhost --forbid odin/runstore --forbid odin/flowrun --forbid odin/catalog --forbid vendor/hako --forbid vendor/miko
python -B "$deps" odin/pkgstore/local --require odin/pkgstore --require odin/pkgview --require odin/pkgarchive --require odin/pkgregistry --require odin/runhost --forbid odin/pkgcli --forbid odin/cmd
python -B "$deps" odin/pkgcli --forbid odin/pkgstore --forbid odin/runhost --forbid odin/runstore --forbid odin/flowrun --forbid vendor/hako
python -B "$deps" odin/cmd/noko --require odin/pkgstore --require odin/pkgstore/local --require odin/pkgcli
python -B "$deps" odin/pkgstore/replay --require odin/pkgstore --require vendor/raven/quint-odin --forbid odin/cmd --forbid odin/pkgcli --forbid odin/pkgstore/local

.raven/raven lean prove odin/pkgstore/proofs/Pkgstore.lean
.raven/raven quint check odin/pkgstore/model.qnt
quint run odin/pkgstore/model.qnt --main=model --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
mkdir "$work/traces"
quint test odin/pkgstore/model.qnt --main=model --match='Test$' --backend rust --seed=12345 --out-itf "$work/traces/{test}.itf.json"
odin build odin/pkgstore/replay $check_plain -vet -vet-packages:main,pkgstore -out:"$work/traces/replay"
for name in install overwrite missingDependency ci stalePin corrupted update remove checkout sync unsynced syncedRun tempRun; do
  test -s "$work/traces/${name}Test.itf.json"
  "$work/traces/replay" "$work/traces/${name}Test.itf.json"
done
for mutant in stale_pin:stalePin unsynced_run:unsynced; do
  define=${mutant%:*}
  witness=${mutant#*:}
  odin build odin/pkgstore/replay $check_plain -vet -vet-packages:pkgstore -define:PKGSTORE_MUTANT="$define" -out:"$work/traces/replay-$define"
  code=0
  "$work/traces/replay-$define" "$work/traces/${witness}Test.itf.json" > "$work/traces/$define.log" 2>&1 || code=$?
  cat "$work/traces/$define.log"
  test "$code" -eq 1
  grep -q STATE_MISMATCH "$work/traces/$define.log"
  grep -q outcome "$work/traces/$define.log"
done

vetted=pkgstore,pkgstore_local,pkgview,pkgcli,pkgarchive,pkgindex,pkgregistry
command_tests=main.package_store_claims_exactly_the_eight_verbs,main.package_store_parsing_refuses_before_any_effect,main.package_store_parsing_keeps_selectors_and_grants
for mode in $check_modes; do
  mkdir "$work/$mode"
  for spec in pkgstore:5 pkgstore/local:5; do
    package=${spec%:*}
    out=$(odin test "odin/$package" -vet -vet-packages:"$vetted" -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode/package-test" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished ${spec#*:} tests?"
  done
  out=$(odin test odin/cmd/noko -vet -vet-packages:main,"$vetted" -o:"$mode" -define:ODIN_TEST_NAMES="$command_tests" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode/command-test" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 3 tests"
  odin build odin/cmd/noko -vet -vet-packages:main,"$vetted" -o:"$mode" -out:"$work/$mode/noko"
done
python -B "$tests/cli.py" "$work/none/noko" ${check_release:+"$work/speed/noko"}
