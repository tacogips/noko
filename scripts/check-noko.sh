#!/bin/sh
# Run from the Noko checkout with mise. Keep per-run outputs for diagnosis.
set -eu
case "${1-}" in
  adapter|cliargs|aicli|pdfcli|flowgraph) ;;
  *) echo "expected adapter, cliargs, aicli, pdfcli or flowgraph" >&2; exit 2 ;;
esac
if test -z "${RAVEN_RUN_DIR-}"; then
  exec .raven/raven builds run -- sh scripts/check-noko.sh "$@"
fi
run=$(mise exec -- python -B scripts/noko_simulation.py run)
pkg=odin/$1
sh scripts/verify-design.sh "$1"
spec=$pkg/$1.qnt
work=$(mktemp -d "$run/noko-$1.XXXXXXXX")
echo "Noko $1 artifacts $work"
odin check "$pkg" -no-entry-point -vet -vet-packages:"$1"
odin build "$pkg/replay" -vet -vet-packages:"main,$1" -out:"$work/replay"
.raven/raven quint check "$spec"
quint test "$spec" --match '_run$' --backend rust --seed=12345 --out-itf "$work/{test}.itf.json"
set -- "$work"/*_run.itf.json
test -s "$1"
"$work/replay" "$@"
python scripts/check-replay-mutation.py "$pkg" "$work"
for trace in "$pkg"/tests/*.itf.json; do
  if test -f "$trace"; then
    "$work/replay" "$trace"
  fi
done

# Accelerate reproduction of the deadline-before-return counterexample.
# The minimized ITF above checks the native machine even if sampling changes.
if test "$pkg" = odin/adapter; then
  quint run "$spec" --invariant=safe --max-samples=1 --max-steps=60 \
    --seed=0x99306 --backend rust --verbosity=1 --out-itf "$work/deadline-{seq}.itf.json"
fi

# The pinned Raven can compile two packages named replay into the same
# runner_replay path. Use each run's own binary for the generated traces.
if .raven/raven quint simulate "$spec" safe 100 60 12345 > "$work/simulation.log" 2>&1; then
  cat "$work/simulation.log"
else
  status=$?
  cat "$work/simulation.log"
  echo "simulation log: $work/simulation.log" >&2
  exit "$status"
fi
traces=$(mise exec -- python -B scripts/noko_simulation.py simulation "$work/simulation.log") || {
  echo "simulation log: $work/simulation.log" >&2
  exit 1
}
set -- "$traces"/*.itf.json
test "$#" -eq 100
"$work/replay" "$@"
quint run "$spec" --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend rust --verbosity=1

# Exercise the real Miko driver with an offline executable, never a live account.
set --
if test "$pkg" = odin/adapter; then
  mkdir "$work/ok"
  odin build vendor/miko/claude/tests/fixture -vet -out:"$work/fixture"
  set -- "-define:NOKO_ADAPTER_FIXTURE=$work/fixture"
fi
for mode in -debug -o:speed; do
  odin test "$pkg" -vet "$mode" "$@" -define:ODIN_TEST_THREADS=1 \
    -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/tests"
  if test "$pkg" = odin/aicli; then
    odin build "$pkg/cmd" -vet -vet-packages:main,aicli "$mode" -out:"$work/noko"
    python "$pkg/tests/check.py" "$work/noko"
  elif test "$pkg" = odin/pdfcli; then
    odin build odin/cmd/noko -vet -vet-packages:main,pdfcli,aicli "$mode" -out:"$work/noko"
    python "$pkg/tests/check.py" "$work/noko"
    python odin/aicli/tests/check.py "$work/noko"
  elif test "$pkg" = odin/flowgraph; then
    odin build odin/cmd/noko -vet -vet-packages:main,flowgraph "$mode" -out:"$work/noko"
    python "$pkg/tests/check.py" "$work/noko"
  fi
done
