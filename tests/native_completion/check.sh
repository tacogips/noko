#!/bin/sh
# Exercise the shipped product and separate probes. Only the fault cases use a probe.
set -eu
umask 077
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
out=
cleanup_completion_run() {
    rm -rf "$run"
    if [ -n "$out" ]; then rm -rf "$out"; fi
}
trap cleanup_completion_run EXIT
trap 'exit 1' HUP INT TERM
export TMPDIR="$run" TMP="$run" TEMP="$run"
out=$(mktemp -d "$PWD/.raven/native-completion.XXXXXXXX")
cli="$PWD/$check_noko"
worker="${cli%/*}/noko-storage"
test -x "$cli"
test -x "$worker"
mkdir "$run/home" "$run/author" "$run/author-fault" "$run/gather" "$run/watch" "$run/s3" "$out/work" "$out/gather"
export HOME="$run/home"
unset PYTHONOPTIMIZE
# Keep feature flags in separate executables so the normal launch cannot depend on any cut.
odin build tests/providers/replace_store -vet -vet-nil-deref -vet-atomic-access -vet-uninitialized -o:"$check_tool" -define:PROVIDERS_FAULTS=true -out:"$out/replace"
python3 -B tests/providers/replace.py "$run" "$cli" "$out/replace"

odin build tests/native_authoring/driver -vet -vet-nil-deref -vet-atomic-access -vet-uninitialized -o:"$check_tool" -define:AUTHOR_COPY_PUBLICATION_TEST=true -out:"$out/author"
python3 -B tests/native_authoring/journey.py "$run/author-fault" "$out/author" "$cli" --copy-publication-fault
python3 -B tests/native_authoring/journey.py "$run/author" "$out/author" "$cli"

odin build odin/cmd/noko-storage -vet -vet-nil-deref -vet-atomic-access -vet-uninitialized -o:"$check_tool" -define:NOKO_STORAGE_S3_TEST_OBSERVE=true -out:"$out/observed-worker"
python3 -B tests/storage_s3_mount/run.py --noko "$cli" --worker "$worker" --observed-worker "$out/observed-worker" --run-dir "$run/s3"

odin build odin/cmd/noko -vet -vet-packages:main,runhost,flowrun -o:"$check_tool" -define:RUNHOST_DRIVER=true -out:"$out/gather/noko"
python3 -B tests/gather_service/check.py "$cli" "$out/gather/noko" "$run/gather"

odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,flowplan,recovery,flowrun,runstore -vet-nil-deref -vet-atomic-access -vet-uninitialized -o:"$check_tool" -define:RUNHOST_DRIVER=true -out:"$out/watch"
odin build odin/cmd/noko -vet -vet-packages:main,runhost,flowrun,adapter -o:"$check_tool" -define:NOKO_USAGE_CLOSE_FAULT=true -out:"$out/close-fault"
python3 -B tests/attempt_watch/native.py "$cli" "$out/watch" "$run/watch" --close-fault-cli "$out/close-fault"

odin build tests/catalog_lifecycle/native_work -vet -vet-nil-deref -vet-atomic-access -vet-uninitialized -o:"$check_tool" -define:NOKO_CATALOG_DURABILITY_PROBE=true -out:"$out/work/driver"
odin build odin/cmd/noko -vet -vet-packages:main,catalog,taskcommand,workhost -o:"$check_tool" -define:NOKO_CATALOG_DURABILITY_PROBE=true -out:"$out/work/noko"
python3 -B tests/catalog_lifecycle/native_work.py "$cli" "$out/work/noko" "$out/work/driver" "$out/work/evidence"
