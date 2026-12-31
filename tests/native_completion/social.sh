#!/bin/sh
# Run from the repository root with prepared dependencies and two built binaries.
# Set NOKO_SOCIAL_CASES to a space-separated list of case names for a focused run.
set -eu
set -f
umask 077

if [ "$#" -ne 2 ]; then
    echo 'usage: sh -eu tests/native_completion/social.sh /absolute/noko /absolute/noko-storage' >&2
    exit 2
fi
cli=$1
worker=$2
for executable in "$cli" "$worker"; do
    case "$executable" in
        /*) if [ -f "$executable" ] && [ -x "$executable" ]; then continue; fi ;;
    esac
    printf 'Expected an absolute executable file: %s\n' "$executable" >&2
    exit 2
done
if [ "${cli%/*}" != "${worker%/*}" ] || [ "${worker##*/}" != noko-storage ] || [ "$cli" -ef "$worker" ]; then
    echo 'Expected the ordinary CLI and its adjacent noko-storage worker' >&2
    exit 2
fi

. scripts/check-modes.sh
support=tests/native_completion/social
suite=tests/socialnative
# Normalize shell whitespace once. An explicitly empty selection is a usage error.
requested=
if [ "${NOKO_SOCIAL_CASES+x}" = x ]; then
    for wanted in $NOKO_SOCIAL_CASES; do requested="$requested $wanted"; done
    if [ -z "$requested" ]; then
        echo 'NOKO_SOCIAL_CASES must list at least one case when set' >&2
        exit 2
    fi
fi
registered=
verdict=0
run=
evidence=

finish() {
    status=$?
    trap - 0
    if [ -n "$run" ]; then rm -rf "$run" || status=1; fi
    if [ -n "$evidence" ]; then
        if [ "$status" -eq 0 ]; then rm -rf "$evidence/bin" || status=1; fi
        printf '%s\n' "$status" >"$evidence/exit-status"
        printf 'Native social exit %s. Complete evidence: %s\n' "$status" "$evidence"
    fi
    exit "$status"
}
trap finish 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

unset PYTHONOPTIMIZE PYTHONPATH PYTHONHOME PYTHONPYCACHEPREFIX
root=$(python3 -B scripts/odin_paths.py)
output_root=${RAVEN_OUTPUT_DIR:-$(bin/raven home)}
mkdir -p "$output_root"
output_root=$(cd "$output_root" && pwd -P)
evidence=$(mktemp -d "$output_root/native-social.XXXXXXXX")
run=$(mktemp -d "$root/run.XXXXXXXX")
mkdir "$evidence/bin" "$evidence/logs" "$run/home" "$run/cases"
printf 'command\texit\tlog\n' >"$evidence/commands.tsv"
printf 'case\texit\n' >"$evidence/cases.tsv"
export HOME="$run/home" TMPDIR="$run" TMP="$run" TEMP="$run"
export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
export XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache"
bin="$evidence/bin"
python=$(command -v python3)

. "$support/runner.sh"
offline=$(sandbox_profile)
loopback="$offline
    (allow network-bind (local tcp \"localhost:*\"))
    (allow network-inbound (local tcp \"localhost:*\"))
    (allow network-outbound (remote tcp \"localhost:*\"))"

for family in shared x youtube thread instagram tiktokbusiness googlemarketing googleanalytics metamarketing services; do
    . "$support/$family.sh"
done

case_status=$verdict
for wanted in $requested; do
    case " $registered " in
        *" $wanted "*) ;;
        *) printf 'Unknown social case: %s\nAvailable cases:%s\n' "$wanted" "$registered" >&2
           case_status=2 ;;
    esac
done
exit "$case_status"
