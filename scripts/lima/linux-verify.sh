#!/usr/bin/env bash
set -uo pipefail
worktree=$1 run_id=$2
cd "$worktree" || exit 2
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
source "$worktree/scripts/lima/guest-env.sh"
export NEXTEST_STATUS_LEVEL=pass NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
out="/mnt/noko-build/evidence/$run_id"
mkdir -p "$out" || exit 2
status=0
revision=$(git rev-parse HEAD) || exit 2
# Hash tracked changes and untracked file contents without relying on timestamps.
dirty_hash=$({ git diff --binary HEAD; git ls-files --others --exclude-standard -z | LC_ALL=C sort -z | xargs -0 -r sha256sum; } | sha256sum | awk '{print $1}') || exit 2
run() {
  local name=$1 rc; shift
  ( printf '%q ' "$@"; printf '\nREVISION=%s\nDIRTY_TREE_SHA256=%s\n' "$revision" "$dirty_hash"; "$@"; rc=$?; printf 'EXIT_STATUS=%s\n' "$rc"; exit "$rc"; ) >"$out/$name.log" 2>&1 || status=1
}
run build mise exec -- cargo build --workspace --locked --offline
run clippy mise exec -- cargo clippy --workspace --all-targets --locked --offline -- -D warnings
run nextest-user mise exec -- cargo nextest run --workspace --locked --offline --no-fail-fast
rm -f /mnt/noko-build/noko-tests.tar.zst || exit 2
run archive mise exec -- cargo nextest archive --workspace --locked --offline --archive-file /mnt/noko-build/noko-tests.tar.zst
run discovery mise exec -- cargo nextest list --workspace --locked --offline -E 'test(/ignored|bwrap|podman|container/)' --run-ignored only
filter='(test(/ignored|bwrap|podman|container|projection|real_registered_principal_and_stage_retirement|real_engine_acceptance|real_podman_reopen|real_catalog_server_engine/) | binary(/mount_stage_native|d22_podman_authority/)) & not (test(/live_|apple_/) | binary(/live|apple/) | test(/^cli_bundle_container_command::real_engine_runs_/))'
run selection mise exec -- cargo nextest list --workspace --locked --offline -E "$filter" --run-ignored only
fixture_env=()
while IFS= read -r name; do fixture_env+=("$name=${!name}"); done < <(compgen -e | LC_ALL=C grep -E '^(NOKO_D22_|NOKO_TEST_OCI_STAGE_ROOT$)' || :)
nextest=$(mise exec -- which cargo-nextest 2>/dev/null || :)
rustbin=$(mise exec -- which rustc 2>/dev/null || :); rustbin=${rustbin%/*}
[[ $(tail -n 1 "$out/archive.log") == EXIT_STATUS=0 ]] && run nextest-root sudo env "PATH=$rustbin:$PATH" HOME=/root "CARGO_HOME=${CARGO_HOME:-$HOME/.cargo}" "RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}" "${fixture_env[@]}" NEXTEST_STATUS_LEVEL=pass NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 "$nextest" nextest run --archive-file /mnt/noko-build/noko-tests.tar.zst --workspace-remap "$worktree" --no-fail-fast
run podman-user podman info
run podman-root sudo podman info
run privileged-user env "${fixture_env[@]}" mise exec -- cargo nextest run --workspace --locked --offline --run-ignored only -E "$filter" --success-output immediate-final --no-fail-fast
[[ $(tail -n 1 "$out/archive.log") == EXIT_STATUS=0 ]] && run privileged-root sudo env "PATH=$rustbin:$PATH" HOME=/root "CARGO_HOME=${CARGO_HOME:-$HOME/.cargo}" "RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}" "${fixture_env[@]}" NEXTEST_STATUS_LEVEL=pass NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 "$nextest" nextest run --archive-file /mnt/noko-build/noko-tests.tar.zst --workspace-remap "$worktree" --run-ignored only -E "$filter" --success-output immediate-final --no-fail-fast
# A passing test process may still report that its engine-dependent body skipped.
skip_check() {
  local log found=0 selected passed
  # Nextest's terse listing contains one indented line per selected test.
  selected=$(grep -Ec '^    [^ ].*: test$' "$out/selection.log" || :)
  if [[ $(tail -n 1 "$out/selection.log") != EXIT_STATUS=0 || $selected -eq 0 ]]; then
    echo 'Selection failed or contained no privileged tests'
    found=1
  fi
  for log in "$out"/privileged-{user,root}.log; do
    if [[ $(tail -n 1 "$log") != EXIT_STATUS=0 ]]; then
      printf 'Privileged run did not complete successfully: %s\n' "$log"
      found=1
    fi
    passed=$(grep -Ec '^[[:space:]]*PASS[[:space:]]' "$log" || :)
    if [[ $passed -ne $selected ]]; then
      printf 'Selection/pass count mismatch in %s: selected=%s passed=%s\n' "$log" "$selected" "$passed"
      found=1
    fi
    if grep -Eiq '(skipping|skipped:|skip:|engine (is )?(unavailable|missing))' "$log"; then
      printf 'Skipped privileged test detected in %s\n' "$log"
      found=1
    fi
  done
  return "$found"
}
run skip-check skip_check
exit "$status"
