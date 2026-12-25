set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
# Pinned to the source before durable plans so a later HEAD never replaces the legacy writer.
pre_change=e2d16fb06f3cf04b08085436fd4f5672f406fa23
deps=.agents/skills/odin-package-design/scripts/deps.py
package="$(pwd -P)/odin/runhost"
python -B "$deps" odin/runhost --require odin/flowplan --require odin/planhost --require odin/flowplan/local --forbid odin/flowapi --forbid odin/cmd
python -B "$deps" odin/planhost --forbid odin/runhost --forbid odin/flowplan/local
python -B "$deps" odin/flowplan/local --forbid odin/runhost --forbid odin/runstate --forbid odin/runstore
quint=$(command -v quint)
lean_root=$(mise where github:leanprover/lean4)
lean=""
for candidate in "$lean_root/.mise-bins/lean" "$lean_root/bin/lean"; do
  if [ -x "$candidate" ]; then
    lean="$candidate"
    break
  fi
done
if [ -z "$lean" ]; then
  echo "pinned lean from github:leanprover/lean4 is not installed or not executable under $lean_root" >&2
  exit 1
fi
.raven/raven quint check odin/runhost/durable_plan.qnt
RAVEN_LEAN_SRC="$PWD" .raven/raven lean prove odin/runhost/proofs/DurablePlan.lean
python -I -B tests/durable_plan/check_axioms.py "$lean" "$(mktemp -d "$work/durable-axioms.XXXXXXXX")"
python -I -B tests/durable_plan/check_replay.py "$quint" "$(mktemp -d "$work/durable-replay.XXXXXXXX")"
for mode in $check_modes; do
  odin test odin/flowplan/local -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/local-$mode"
  fixture=$(mktemp -d "$work/durable-plan-fixture.XXXXXXXX")
  mkdir "$fixture/.raven"
  (cd "$fixture" && odin test "$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/durable-$mode")
  cp "$1/production-$mode" "$work/noko-$mode"
  cp "$1/driver-$mode" "$work/noko-driver-$mode"
  legacy_src=$(mktemp -d "$work/legacy-src.XXXXXXXX")
  git cat-file -e "$pre_change^{commit}"
  git archive --format=tar -o "$legacy_src.tar" "$pre_change" odin examples
  tar -x -f "$legacy_src.tar" -C "$legacy_src"
  ln -s "$(pwd -P)/vendor" "$legacy_src/vendor"
  (cd "$legacy_src" && odin build odin/cmd/noko -vet -o:"$mode" -out:"$work/noko-legacy-$mode")
  python -B odin/runhost/tests/durable_plan_check.py "$work/noko-$mode" --driver "$work/noko-driver-$mode" --legacy "$work/noko-legacy-$mode"
done
