#!/bin/sh
# Test-only: build and run the Soko s3.Client loopback exercise.
# Run from the repository root. This check prepares Soko's nested HTTP client TLS.
# Usage: tests/storage_soko/s3/check.sh
# Exit status is that of the first failing step.
# Log: .raven/storage-soko/s3/check.log (complete, includes the build)
set -eu
. scripts/check-modes.sh

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(CDPATH= cd -- "$here/../../.." && pwd -P)
cd "$repo"

out=".raven/storage-soko/s3"
mkdir -p "$out"
log="$repo/$out/check.log"

root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rm -rf "$run"' EXIT INT TERM
export TMPDIR="$run" TMP="$run" TEMP="$run"
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

status=0
{
	echo "prepare: Soko HTTP client TLS" &&
	python3 -B vendor/soko/vendor/odin-http-client/scripts/prepare_tls.py &&
	echo "build: $out/s3-exercise" &&
	mise exec -- odin build tests/storage_soko/s3 $check_plain -vet -vet-packages:main -out:"$out/s3-exercise" &&
	echo "run: fixture" &&
	python3 -I -B tests/storage_soko/s3/fixture.py "$out/s3-exercise"
} >"$log" 2>&1 || status=$?

cat "$log"
echo "exit status: $status; log: $log"
exit "$status"
