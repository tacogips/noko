set -eu
. scripts/check-modes.sh
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
# Package boundaries: pure policy, provider-free plan admission, adapter without CLI.
python -B "$deps" odin/modelswitch --forbid odin/flowrun --forbid odin/runstate --forbid odin/runstore --forbid odin/runhost --forbid odin/cmd --forbid odin/adapter --forbid vendor/miko
# The model spelling leaf stays below every consumer.
python -B "$deps" odin/profilemodels --forbid odin/runhost --forbid odin/runstore --forbid odin/runstate --forbid odin/flowrun --forbid odin/modelswitch --forbid odin/adapter --forbid odin/cmd --forbid odin/aicli --forbid odin/cliargs --forbid vendor/miko
python -B "$deps" odin/planhost --forbid odin/adapter --forbid vendor/miko
python -B "$deps" odin/adapter --require vendor/miko/agent --forbid odin/cliargs --forbid odin/cmd --forbid odin/runhost --forbid odin/modelswitch
# The authority replay is a public consumer of runhost and modelswitch.
python -B "$deps" tests/launch_profiles/replay --require odin/runhost --require odin/modelswitch --forbid odin/cmd --forbid odin/aicli
for mode in $check_modes; do
  odin test odin/modelswitch -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/ms-$mode"
  python -B tests/runhost_select.py launch-profiles "$mode" "$work/runhost-$mode"
  # The historical read depends on the existing-only owner lock.
  store_fixture=$(mktemp -d "$work/lock-fixture.XXXXXXXX")
  mkdir "$store_fixture/.raven"
  store_package="$(pwd -P)/odin/runstore"
  (cd "$store_fixture" && odin test "$store_package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/runstore-$mode")
  cp "$1/production-$mode" "$work/noko-$mode"
  cp "$1/driver-$mode" "$work/noko-driver-$mode"
  LAUNCH_PROFILE_MODE="$mode" python -B tests/launch_profiles/check.py "$work/noko-$mode" "$work/noko-driver-$mode"
  LAUNCH_PROFILE_MODE="$mode" python -B tests/launch_profiles/history_check.py "$work/noko-$mode" "$work/noko-driver-$mode"
done
RAVEN_LEAN_SRC="$PWD" .raven/raven lean prove odin/modelswitch/proofs/Modelswitch.lean
model=odin/modelswitch/profile.qnt
python -B scripts/migration/formal.py .raven/raven quint check "$model"
python -B scripts/migration/formal.py quint test "$model" --backend rust --match '_run$'
RAVEN_RUNNER=odin/modelswitch/replay_profile python -B scripts/migration/formal.py .raven/raven quint test "$model" safe 1000 60 12345
odin build odin/modelswitch/replay_profile $check_plain -vet -out:"$work/profile-replay"
python -B odin/modelswitch/tests/profile_replay_check.py "$work/profile-replay" "$work"
# Inspection against launch authority: witnesses, Raven safe 1000 60 12345,
# targeted mutants and the private import probe.
authority=odin/runhost/profile_authority.qnt
python -B scripts/migration/formal.py .raven/raven quint check "$authority"
python -B scripts/migration/formal.py quint test "$authority" --backend rust --match '_run$'
python -B tests/launch_profiles/authority_replay_check.py "$work"
# Completed earlier runs: view theorem, witnesses, CLI replay and mutants.
RAVEN_LEAN_SRC="$PWD" .raven/raven lean prove odin/runhost/proofs/ProfileHistory.lean
history=odin/runhost/profile_history.qnt
python -B "$deps" tests/launch_profiles/history_replay --require odin/runhost --forbid odin/cmd --forbid odin/aicli
python -B "$deps" tests/launch_profiles/history_control --require odin/runhost --forbid odin/cmd --forbid odin/aicli
python -B scripts/migration/formal.py .raven/raven quint check "$history"
python -B scripts/migration/formal.py quint test "$history" --backend rust --match '_run$'
python -B tests/launch_profiles/history_replay_check.py "$work"
