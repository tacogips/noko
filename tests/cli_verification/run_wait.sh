set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/runstate --require odin/flowcore --forbid odin/flowrun --forbid odin/adapter --forbid odin/runstore --forbid odin/runhost --forbid odin/flowapi --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/runstate/wait_replay --require odin/runstate --require vendor/raven/quint-odin --forbid odin/runstore --forbid odin/runhost
for mode in $check_modes; do
  odin test odin/flowcore -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/flowcore-wait-$mode"
  odin test odin/flowrun -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -custom-attribute:raven_checked,raven_wrap -out:"$work/flowrun-wait-$mode"
  cp "$1/production-$mode" "$work/noko-wait-$mode"
  cp "$1/driver-$mode" "$work/noko-wait-driver-$mode"
  python -B odin/runhost/tests/wait_check.py "$work/noko-wait-$mode" "$work/noko-wait-driver-$mode"
done
python -B odin/runstate/wait_check.py
