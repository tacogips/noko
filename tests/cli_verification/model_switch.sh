set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/modelswitch --forbid odin/flowrun --forbid odin/runstate --forbid odin/runstore --forbid odin/runhost --forbid odin/cmd
package="$(pwd -P)/odin/runhost"
for mode in $check_modes; do
  odin test odin/modelswitch -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/modelswitch-$mode"
  fixture=$(mktemp -d "$work/model-fixture.XXXXXXXX")
  mkdir "$fixture/.raven"
  (cd "$fixture" && odin test "$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/runhost-$mode")
  cp "$1/production-$mode" "$work/noko-$mode"
  cp "$1/driver-$mode" "$work/noko-driver-$mode"
  python -B odin/runhost/tests/model_check.py "$work/noko-$mode" "$work/noko-driver-$mode"
done
RAVEN_LEAN_SRC="$PWD" .raven/raven lean prove odin/modelswitch/proofs/Modelswitch.lean
model=odin/modelswitch/model.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$'
RAVEN_RUNNER=odin/modelswitch/replay .raven/raven quint test "$model" safe 1000 60 12345
odin build odin/modelswitch/replay $check_plain -vet -out:"$work/modelswitch-replay"
python -B odin/modelswitch/tests/replay_check.py "$work/modelswitch-replay" "$work"
