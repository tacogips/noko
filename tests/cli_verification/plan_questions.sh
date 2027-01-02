set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/flowplan --forbid odin/runhost --forbid odin/runstate --forbid odin/runstore --forbid odin/planhost --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/verification/question_replay --require odin/runhost --require odin/flowplan/local --require vendor/raven/quint-odin --forbid odin/cmd --forbid odin/flowapi
for mode in $check_modes; do
  for pkg in flowplan flowplan/local; do
    odin test "odin/$pkg" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$(basename "$pkg")-question-$mode"
  done
  odin test odin/catalog -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=catalog.typed_question_definition_is_refused_before_storage -custom-attribute:raven_checked,raven_wrap -out:"$work/catalog-question-$mode"
  cp "$1/production-$mode" "$work/noko-question-$mode"
  cp "$1/driver-$mode" "$work/noko-question-driver-$mode"
  python -B odin/runhost/tests/plan_question_check.py "$work/noko-question-$mode" "$work/noko-question-driver-$mode"
done
python -B odin/runhost/plan_question_gate.py
