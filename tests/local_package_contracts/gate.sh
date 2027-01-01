#!/bin/sh
# Gate of verify:local-package-contracts. Run through `.raven/raven builds run`.
set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
tests=tests/local_package_contracts
python -B "$deps" odin/pkgview --forbid odin/pkgcli --forbid odin/cmd --forbid odin/runhost --forbid odin/runstore --forbid odin/flowrun --forbid vendor/hako
python -B "$deps" odin/pkgcli --require odin/pkgview --require odin/pkgarchive --require odin/pkgindex --require odin/pkgregistry --forbid odin/cmd --forbid odin/runhost --forbid odin/runstore --forbid odin/flowrun --forbid vendor/hako
python -B "$deps" odin/pkgarchive --forbid odin/pkgcli --forbid odin/pkgindex --forbid odin/pkgregistry --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pkgindex --forbid odin/pkgcli --forbid odin/pkgarchive --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pkgregistry --require odin/pkgview --forbid odin/pkgcli --forbid odin/pkgarchive --forbid odin/cmd --forbid vendor
python -B "$deps" tests/package_archive/replay --require odin/pkgview --require vendor/raven/quint-odin --forbid odin/pkgcli --forbid odin/cmd
python -B "$deps" odin/cmd/noko --require odin/pkgcli --require odin/pkgview
python -B "$deps" odin/pkgview/replay --require odin/pkgview --require vendor/raven/quint-odin --forbid odin/pkgcli --forbid odin/cmd

# Production sources must not carry fixture answers.
if grep -rnE --include='*.odin' --exclude='*_test.odin' 'typed-package|@team/tool|49a7cf87|@example/analysis|%40example' odin/pkgcli odin/pkgview odin/pkgarchive odin/pkgindex odin/pkgregistry; then
  echo "fixture answer in production source"; exit 1
fi

python -B scripts/migration/formal.py .raven/raven lean prove odin/pkgview/proofs/Pkgview.lean
python -B scripts/migration/formal.py .raven/raven quint check odin/pkgview/model.qnt
python -B scripts/migration/formal.py quint run odin/pkgview/model.qnt --main=model --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
python -B scripts/migration/formal.py quint test odin/pkgview/model.qnt --main=model --match='Test$' --backend rust --seed=12345 --out-itf "$work/{test}.itf.json"

odin build odin/pkgview/replay $check_plain -vet -vet-packages:main,pkgview -out:"$work/replay"
if [ -n "$check_controls" ]; then
  for mutant in alltags refresh receipt root digest dependency gate earlylimit overwrite lost; do
    odin build odin/pkgview/replay $check_plain -vet -vet-packages:pkgview -define:PKG_MUTANT="$mutant" -out:"$work/replay-$mutant"
  done
fi
python -B "$tests/replay.py" "$work"

# The publish decision: proof, model, witnesses, production replay and a
# compiled stale-generation bypass that the replay must reject.
python -B scripts/migration/formal.py .raven/raven lean prove odin/pkgview/proofs/Publish.lean
python -B scripts/migration/formal.py .raven/raven quint check odin/pkgview/publish.qnt
python -B scripts/migration/formal.py quint run odin/pkgview/publish.qnt --main=publish --invariant=inv --max-samples=1000 --max-steps=16 --seed=12345 --backend rust --verbosity=1
mkdir "$work/publish"
python -B scripts/migration/formal.py quint test odin/pkgview/publish.qnt --main=publish --match='Test$' --backend rust --seed=12345 --out-itf "$work/publish/{test}.itf.json"
odin build tests/package_archive/replay $check_plain -vet -vet-packages:main,pkgview -out:"$work/publish/replay"
if [ -n "$check_controls" ]; then
  odin build tests/package_archive/replay $check_plain -vet -vet-packages:pkgview -define:PUB_MUTANT=stale -out:"$work/publish/replay-stale"
fi
for name in success stale destination cancel check unchanged exists interrupted; do
  test -s "$work/publish/${name}Test.itf.json"
  "$work/publish/replay" "$work/publish/${name}Test.itf.json"
done
if [ -n "$check_controls" ]; then
  code=0
  "$work/publish/replay-stale" "$work/publish/staleTest.itf.json" > "$work/publish/stale.log" 2>&1 || code=$?
  cat "$work/publish/stale.log"
  test "$code" -eq 1
  grep -q STATE_MISMATCH "$work/publish/stale.log"
  grep -q reason "$work/publish/stale.log"
fi

vetted=pkgview,pkgcli,pkgarchive,pkgindex,pkgregistry
for mode in $check_modes; do
  for spec in pkgview:9 pkgcli:9 pkgarchive:9 pkgindex:2 pkgregistry:4; do
    package=${spec%:*}
    out=$(odin test "odin/$package" -vet -vet-packages:"$vetted" -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$package-$mode" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished ${spec#*:} tests?"
  done
  mkdir "$work/$mode"
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,"$vetted" -o:"$mode" -out:"$work/$mode/noko"
  odin build "$tests/consumer" -vet -o:"$mode" -out:"$work/consumer-$mode"
  "$work/consumer-$mode"
done

if odin check "$tests/probe_private" -vet -max-error-count:20 > "$work/probe-private.log" 2>&1; then
  echo "private probe compiled"; exit 1
fi
for name in parse_command parse_json decode_manifest validate_package capture_scope run_init; do
  grep -q "'$name' is not exported by 'pkgcli'" "$work/probe-private.log"
done

mkdir "$work/fault"
odin build odin/cmd/noko $check_plain -vet -vet-packages:main,"$vetted" -define:PKGCLI_FAULTS=true -out:"$work/fault/noko"
python -B "$tests/cli.py" "$work/none/noko" "${check_release:+$work/speed/noko}" "$work/fault/noko"
python -B tests/package_archive/cli.py "$work/none/noko" "${check_release:+$work/speed/noko}" "$work/fault/noko"
