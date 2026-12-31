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
. scripts/check-modes.sh
run=$(mise exec -- python -B scripts/noko_simulation.py run)
pkg=odin/$1
sh scripts/verify-design.sh "$1"
spec=$pkg/$1.qnt
work=$(mktemp -d "$run/noko-$1.XXXXXXXX")
echo "Noko $1 artifacts $work"
odin check "$pkg" -no-entry-point -vet -vet-packages:"$1"
odin build "$pkg/replay" $check_plain -vet -vet-packages:"main,$1" -out:"$work/replay"
python -B scripts/migration/formal.py .raven/raven quint check "$spec"
python -B scripts/migration/formal.py quint test "$spec" --match '_run$' --backend rust --seed=12345 --out-itf "$work/{test}.itf.json"
set -- "$work"/*_run.itf.json
test -s "$1"
"$work/replay" "$@"
python -B scripts/check-replay-mutation.py "$pkg" "$work"
# The ACP worker model is replayed against the same production transitions in
# its own runner and output directory, so its traces never reach the legacy one.
if test "$pkg" = odin/adapter; then
  odin build odin/adapter/acpreplay $check_plain -vet -vet-packages:main -out:"$work/acpreplay"
  python -B scripts/migration/formal.py .raven/raven quint check odin/adapter/acp.qnt
  mkdir "$work/acp-traces"
  python -B scripts/migration/formal.py quint test odin/adapter/acp.qnt --match '_run$' --backend rust --seed=12345 \
    --out-itf "$work/acp-traces/{test}.itf.json"
  set -- "$work"/acp-traces/*_run.itf.json
  test "$#" -eq 7
  "$work/acpreplay" "$@"
  python scripts/check-acp-mutation.py "$work"
  python -B scripts/migration/formal.py quint run odin/adapter/acp.qnt --invariant=safe --max-samples=1000 --max-steps=40 --seed=12345 \
    --backend rust --verbosity=1
fi
for trace in "$pkg"/tests/*.itf.json; do
  if test -f "$trace"; then
    "$work/replay" "$trace"
  fi
done

# Accelerate reproduction of the deadline-before-return counterexample.
# The minimized ITF above checks the native machine even if sampling changes.
if test "$pkg" = odin/adapter; then
  python -B scripts/migration/formal.py quint run "$spec" --invariant=safe --max-samples=1 --max-steps=60 \
    --seed=0x99306 --backend rust --verbosity=1 --out-itf "$work/deadline-{seq}.itf.json"
fi

# The pinned Raven can compile two packages named replay into the same
# runner_replay path. Use each run's own binary for the generated traces.
if python -B scripts/migration/formal.py .raven/raven quint simulate "$spec" safe 100 60 12345 > "$work/simulation.log" 2>&1; then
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
python -B scripts/migration/formal.py quint run "$spec" --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend rust --verbosity=1

# Exercise the real Miko driver with an offline executable, never a live account.
set --
if test "$pkg" = odin/adapter; then
  mkdir "$work/ok"
  odin build vendor/miko/claude/tests/fixture $check_plain -vet -out:"$work/fixture"
  # Offline ACP peers, both named agy: Miko's own fixture and the local fake that
  # observes argv, environment and selection order. cases/ holds one working
  # directory per scenario and scratch/ is the host's private scratch root.
  mkdir -p "$work/acp/miko" "$work/acp/local" "$work/acp/cases" "$work/acp/scratch"
  odin build vendor/miko/acp/tests/fixture $check_plain -out:"$work/acp/miko/agy"
  odin build odin/adapter/tests/agy $check_plain -out:"$work/acp/local/agy"
  # The pinned offline Pi peer, and the witnesses of entry authority and client
  # deadlines that entry_test.odin replays through the production decisions.
  mkdir -p "$work/pi/cases" "$work/pi/scratch" "$work/entry-traces"
  odin build vendor/miko/pi_rpc/tests/fixture $check_plain -out:"$work/pi/fixture"
  # The offline Cursor launcher and the three directories of its grant.
  mkdir -p "$work/cursor/bin" "$work/cursor/work" "$work/cursor/home" "$work/cursor/tmp"
  odin build tests/local_cursor/child $check_plain -vet -vet-packages:main -out:"$work/cursor/bin/launcher"
  python -B scripts/migration/formal.py .raven/raven quint check odin/adapter/entry.qnt
  python -B scripts/migration/formal.py quint test odin/adapter/entry.qnt --match '_run$' --backend rust --seed=12345 \
    --out-itf "$work/entry-traces/{test}.itf.json"
  set -- "$work"/entry-traces/*_run.itf.json
  test "$#" -eq 17
  set -- "-define:NOKO_ADAPTER_FIXTURE=$work/fixture" "-define:NOKO_ACP_ROOT=$work/acp" \
    "-define:NOKO_PI_ROOT=$work/pi" "-define:NOKO_CURSOR_ROOT=$work/cursor" \
    "-define:NOKO_ENTRY_TRACES=$work/entry-traces"
fi
for mode in $check_flags; do
  odin test "$pkg" -vet "$mode" "$@" -define:ODIN_TEST_THREADS=1 \
    -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$work/tests"
  if test "$pkg" = odin/aicli; then
    odin build "$pkg/cmd" -vet -vet-packages:main,aicli "$mode" -out:"$work/noko"
    python "$pkg/tests/check.py" "$work/noko" --package-command
  elif test "$pkg" = odin/pdfcli; then
    odin build odin/cmd/noko -vet -vet-packages:main,pdfcli,aicli "$mode" -out:"$work/noko"
    python "$pkg/tests/check.py" "$work/noko"
    python odin/aicli/tests/check.py "$work/noko"
  elif test "$pkg" = odin/flowgraph; then
    odin build odin/cmd/noko -vet -vet-packages:main,flowgraph "$mode" -out:"$work/noko"
    python "$pkg/tests/check.py" "$work/noko"
  fi
done
