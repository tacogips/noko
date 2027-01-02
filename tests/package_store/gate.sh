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

python -B scripts/migration/formal.py .raven/raven lean prove odin/pkgstore/proofs/Pkgstore.lean
python -B scripts/migration/formal.py .raven/raven lean prove odin/pkgregistry/proofs/Acquisition.lean
python -B scripts/migration/formal.py .raven/raven quint check odin/pkgregistry/acquisition.qnt
python -B scripts/migration/formal.py quint run odin/pkgregistry/acquisition.qnt --invariant=safe --max-samples=1000 --max-steps=12 --seed=12345 --backend rust --verbosity=1
python -B scripts/migration/formal.py quint test odin/pkgregistry/acquisition.qnt --match='Test$' --backend rust --seed=12345
python -B scripts/migration/formal.py .raven/raven quint check odin/pkgstore/model.qnt
python -B scripts/migration/formal.py quint run odin/pkgstore/model.qnt --main=model --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
mkdir "$work/traces"
python -B scripts/migration/formal.py quint test odin/pkgstore/model.qnt --main=model --match='Test$' --backend rust --seed=12345 --out-itf "$work/traces/{test}.itf.json"
odin build odin/pkgstore/replay $check_plain -vet -vet-packages:main,pkgstore -out:"$work/traces/replay"
for name in install overwrite missingDependency ci stalePin corrupted update remove checkout sync unsynced syncedRun tempRun; do
  test -s "$work/traces/${name}Test.itf.json"
  "$work/traces/replay" "$work/traces/${name}Test.itf.json"
done
python -B scripts/fault_controls.py verify:package-store-sync define PKGSTORE_MUTANT odin/pkgstore stale_pin unsynced_run
if [ -n "$check_controls" ]; then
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
fi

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

for mode in $check_modes; do
  odin build tests/package_github/registry_driver -vet -vet-packages:registry_driver -o:"$mode" -out:"$work/$mode/registry-driver"
  python -B tests/package_github/registry_checks.py "$work/$mode/registry-driver" "$work/$mode/noko" "$work/$mode/registry-fixture"
done

python -B scripts/fault_controls.py verify:package-store-sync define PKG_REGISTRY_MUTANT odin/pkgregistry grant stale_index raw_pin --also odin/pkgcli
if [ -n "$check_controls" ]; then
  for mutant in grant stale_index raw_pin; do
    driver="$work/registry-$mutant"
    odin build tests/package_github/registry_driver $check_plain -vet -vet-packages:registry_driver \
      -define:PKG_REGISTRY_MUTANT="$mutant" -out:"$driver"
    code=0
    python -B tests/package_github/registry_checks.py "$driver" "$work/none/noko" "$work/registry-cut-$mutant" "$mutant" \
      > "$work/registry-$mutant.log" 2>&1 || code=$?
    cat "$work/registry-$mutant.log"
    test "$code" -eq 1
    case "$mutant" in
      grant) grep -q "registry-index.json.*\[\]" "$work/registry-$mutant.log" ;;
      stale_index) grep -q "detached directory not written" "$work/registry-$mutant.log" ;;
      raw_pin) grep -q "package.*ci.*demo.*got (0, 1), want (1, 1)" "$work/registry-$mutant.log" ;;
    esac
    python -B tests/package_github/registry_checks.py "$work/none/registry-driver" "$work/none/noko" \
      "$work/registry-clean-$mutant" "$mutant"
  done
fi
