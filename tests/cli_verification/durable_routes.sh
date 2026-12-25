set -eu
. scripts/check-modes.sh
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/modelswitch --forbid odin/adapter --forbid odin/flowrun --forbid odin/runhost --forbid odin/cmd --forbid vendor/miko
python -B "$deps" odin/flowrun --require odin/adapter --forbid odin/runhost --forbid odin/cmd --forbid odin/aicli
python -B "$deps" odin/runhost --require odin/modelswitch --require odin/adapter --forbid odin/cmd --forbid odin/aicli
python -B "$deps" tests/durable_routes/consumer --require odin/runhost --require odin/modelswitch --forbid odin/cmd --forbid odin/aicli
python -B "$deps" tests/durable_routes/replay --require odin/runhost --require odin/modelswitch --forbid odin/cmd --forbid odin/aicli
work="$RAVEN_RUN_DIR"
package="$(pwd -P)/odin/runhost"
mkdir "$work/none" ${check_release:+"$work/speed"}
for mode in $check_modes; do
  odin build tests/durable_routes/consumer -vet -vet-packages:main -o:"$mode" -out:"$work/$mode/consumer"
  odin test odin/modelswitch -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode/modelswitch"
  fixture=$(mktemp -d "$work/durable-fixture.XXXXXXXX")
  mkdir "$fixture/.raven"
  (cd "$fixture" && odin test "$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode/runhost")
  cp "$1/production-$mode" "$work/$mode/noko"
done
RAVEN_LEAN_SRC="$PWD" .raven/raven lean prove tests/durable_routes/Grants.lean
model=tests/durable_routes/Grants.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$'
RAVEN_RUNNER=tests/durable_routes/replay .raven/raven quint test "$model" safe 1000 60 12345
odin build tests/durable_routes/replay $check_plain -vet -out:"$work/durable-replay"
python -B tests/durable_routes/replay_check.py "$work/durable-replay" "$work"
python -B tests/durable_routes/consumer_check.py "$work/consumer" "$work/none/consumer" ${check_release:+"$work/speed/consumer"}
python -B tests/durable_routes/check.py "$work/cli" "$work/none/noko" ${check_release:+"$work/speed/noko"}
