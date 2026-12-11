#!/usr/bin/env bash
# Exercise the real skip/count gate with synthetic nextest output.
set -eu
root=$(cd "$(dirname "$0")/../../.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
eval "$(sed -n '/^skip_check() {/,/^}/p' "$root/scripts/lima/linux-verify.sh")"
printf '    one: test\n    two: test\nEXIT_STATUS=0\n' > "$out/selection.log"
for role in user root; do
  printf '    PASS [0.001s] one\n    PASS [0.001s] two\nEXIT_STATUS=0\n' > "$out/privileged-$role.log"
done
skip_check
printf '    PASS [0.001s] one\nEXIT_STATUS=0\n' > "$out/privileged-root.log"
if skip_check; then echo 'Expected count mismatch to fail' >&2; exit 1; fi
printf '    PASS [0.001s] one\n    PASS [0.001s] two\nskipping unavailable engine\nEXIT_STATUS=0\n' > "$out/privileged-root.log"
if skip_check; then echo 'Expected skipped engine to fail' >&2; exit 1; fi
printf 'EXIT_STATUS=0\n' > "$out/selection.log"
if skip_check; then echo 'Expected empty selection to fail' >&2; exit 1; fi
