#!/bin/sh
set -eu
. scripts/check-modes.sh
dir=$(mktemp -d "${RAVEN_OUTPUT_DIR:-$(bin/raven home)}/replay-scratch.XXXXXXXX")
names=main.scratch_isolates_replays_and_cleans_up_after_failure,main.scratch_lookup_respects_build_mode
for private in false true; do
  odin build tests/replay_scratch -build-mode:test -vet -vet-uninitialized -vet-nil-deref -vet-atomic-access -o:"$check_tool" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:NOKO_RAVEN_SCRATCH="$private" -out:"$dir/test-$private"
  python3 -B tests/native_tests.py "$dir/test-$private" 2 "$names"
done
