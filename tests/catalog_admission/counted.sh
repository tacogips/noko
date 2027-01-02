# Sourced by the catalog tasks in mise.toml.
#
#   counted PACKAGE LOG [odin test flags...]
#
# Runs one unfiltered test package and requires every declared test to finish.
# The body is a subshell, so the environment and cleanup stay with one call.
counted() (
  set -eu
  pkg=$1
  log=$2
  shift 2
  # The managed service tests of the command package create key stores, which
  # need ancestors that others cannot write, so fixtures use the per-user temp
  # root. Each call owns a new run directory and removes only that directory.
  if [ "$pkg" = odin/cmd/noko ]; then
    user_tmp=$(getconf DARWIN_USER_TEMP_DIR)
    private_root=$(ODIN_BUILD_ROOT="$(cd "$user_tmp" && pwd -P)/odin" python3 -B scripts/odin_paths.py)
    private=$(mktemp -d "$private_root/run.XXXXXXXX")
    trap 'rm -rf "$private"' EXIT
    mkdir -m 700 "$private/admission-keys" "$private/home"
    export HOME="$private/home" XDG_CONFIG_HOME="$private/home/.config"
    python -B tests/media_speech/speech_fixture.py "$HOME"
    export NOKO_MEDIA_TEST_HOME="$HOME" NOKO_MEDIA_TOOL_TEST_HOME="$HOME"
    export NOKO_MEDIA_TEST_TOKEN=offline-fixture-secret
    unset NOKO_MEDIA_TEST_PHASE
    export TMPDIR="$private" TMP="$private" TEMP="$private"
    set -- "$@" -define:SERVICEKEY_TEST_ROOT="$private/admission-keys" -define:WORKBOARD_READ_BARRIER=true -define:NOKO_MEDIA_PROCESS_FIXTURES=true
  fi
  if ! odin test "$pkg" "$@" > "$log" 2>&1; then
    cat "$log"
    echo "failed: $pkg, complete log $log"
    exit 1
  fi
  tail -n 3 "$log"
  python -B tests/catalog_admission/test_count.py "$pkg" "$log" || exit 1
)
