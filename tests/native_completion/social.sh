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
        /*) if [ -f "$executable" ] && [ ! -L "$executable" ] && [ -x "$executable" ]; then continue; fi ;;
    esac
    printf 'Expected an absolute executable file: %s\n' "$executable" >&2
    exit 2
done
if [ "${cli%/*}" != "${worker%/*}" ] || [ "${worker##*/}" != noko-storage ] || [ "$cli" -ef "$worker" ]; then
    echo 'Expected the ordinary CLI and its adjacent noko-storage worker' >&2
    exit 2
fi

support=tests/native_completion/social
suite=tests/socialnative
# Normalize shell whitespace once. An explicitly empty selection is a usage error.
requested=
if [ "${NOKO_SOCIAL_CASES+x}" = x ]; then
    for wanted in $NOKO_SOCIAL_CASES; do
        case " $requested " in
            *" $wanted "*) printf 'Duplicate social case: %s\n' "$wanted" >&2; exit 2 ;;
        esac
        requested="$requested $wanted"
    done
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

unset ENV BASH_ENV PYTHONOPTIMIZE PYTHONPATH PYTHONHOME PYTHONPYCACHEPREFIX
python=$(command -v python3)
odin=$(command -v odin)
for tool in "$python" "$odin"; do
    case "$tool" in
        /*) [ -f "$tool" ] && [ -x "$tool" ] || exit 2 ;;
        *) printf 'Expected an absolute tool path: %s\n' "$tool" >&2; exit 2 ;;
    esac
done
test -x /usr/bin/sandbox-exec
root=$("$python" -IB scripts/odin_paths.py)
output_root=${RAVEN_OUTPUT_DIR:-"$PWD/.raven"}
mkdir -p "$output_root"
output_root=$(cd "$output_root" && pwd -P)
evidence=$(mktemp -d "$output_root/native-social.XXXXXXXX")
run=$(mktemp -d "$root/run.XXXXXXXX")
mkdir "$evidence/bin" "$evidence/logs" "$run/home" "$run/cases"
printf 'command\texit\tlog\n' >"$evidence/commands.tsv"
printf 'case\texit\n' >"$evidence/cases.tsv"
printf 'family\tseconds\n' >"$evidence/groups.tsv"
for receipt in planned-cases dispatch.tsv planned-selections.tsv selections.tsv; do
    : >"$evidence/$receipt"
done
export HOME="$run/home" TMPDIR="$run" TMP="$run" TEMP="$run"
export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
export XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache"
bin="$evidence/bin"

. scripts/check-modes.sh
. "$support/runner.sh"
offline=$(sandbox_profile)
loopback="$offline
    (allow network-bind (local tcp \"localhost:*\"))
    (allow network-inbound (local tcp \"localhost:*\"))
    (allow network-outbound (remote tcp \"localhost:*\"))"

run_families() {
    for family in shared x youtube thread instagram tiktokbusiness googlemarketing googleanalytics metamarketing services; do
        if [ "$phase" = execute ]; then begin=$(date +%s); fi
        . "$support/$family.sh"
        if [ "$phase" = execute ]; then
            end=$(date +%s)
            printf '%s\t%s\n' "$family" "$((end - begin))" >>"$evidence/groups.tsv"
        fi
    done
}

phase=plan
run_families
for wanted in $requested; do
    case " $registered " in
        *" $wanted "*) ;;
        *) printf 'Unknown social case: %s\nAvailable cases:%s\n' "$wanted" "$registered" >&2
           exit 2 ;;
    esac
done
[ "$verdict" -eq 0 ] || exit "$verdict"
"$python" -IB "$support/coverage.py" plan "$evidence" "$check_modes" $requested
build_plan seal

phase=execute
run_families
build_plan complete || verdict=1
if [ "$verdict" -eq 0 ]; then
    "$python" -IB "$support/coverage.py" complete "$evidence" "$check_modes" $requested || verdict=1
fi
exit "$verdict"
