#!/bin/sh
# Offline release-facing journeys. Run from the repository root with prepared inputs.
set -eu
umask 077
. scripts/check-modes.sh

if [ "$#" -ne 2 ]; then
    echo "usage: sh tests/native_completion/services.sh /absolute/noko /absolute/noko-storage" >&2
    exit 2
fi
cli=$1
worker=$2
for command in "$cli" "$worker"; do
    case "$command" in
        /*) test -f "$command" && test -x "$command" || exit 2 ;;
        *) echo "services requires absolute executable paths" >&2; exit 2 ;;
    esac
done
if [ "${cli%/*}" != "${worker%/*}" ] || [ "$cli" = "$worker" ] || [ "${worker##*/}" != noko-storage ]; then
    echo "services requires the ordinary CLI and its adjacent noko-storage worker" >&2
    exit 2
fi
baseline="$PWD/tests/native_completion/services/8d5ef35f.json"
: "${NOKO_DELIVERY_SOURCE:?supply the prepared offline source export}"
: "${NOKO_DELIVERY_TOOLCHAIN:?supply the prepared offline toolchain}"
: "${NOKO_DELIVERY_REVISION:?supply the source revision}"
: "${NOKO_DELIVERY_SOURCE_DIGEST:?supply the reviewed source snapshot digest}"
: "${NOKO_DELIVERY_TOOLCHAIN_DIGEST:?supply the reviewed toolchain snapshot digest}"

root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
out=
evidence=
cleanup_services() {
    status=$?
    trap - EXIT
    rm -rf "$run"
    if [ -n "$evidence" ]; then
        printf '%s\n' "$status" >"$evidence/exit-status"
        printf 'Native services exit %s. Complete evidence: %s\n' "$status" "$evidence"
    fi
    if [ "$status" -eq 0 ] && [ -n "$out" ]; then rm -rf "$out"; fi
    exit "$status"
}
trap cleanup_services EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

output_root=${RAVEN_OUTPUT_DIR:-$(bin/raven home)}
mkdir -p "$output_root"
output_root=$(cd "$output_root" && pwd -P)
evidence=$(mktemp -d "$output_root/native-services.XXXXXXXX")
out="$evidence/artifacts"
mkdir "$run/home" "$run/quota" "$evidence/logs" "$out" "$out/delivery"
export HOME="$run/home" TMPDIR="$run" TEMP="$run" TMP="$run"
export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
export XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache"
unset PYTHONOPTIMIZE PYTHONPATH PYTHONHOME PYTHONPYCACHEPREFIX

logged() {
    label=$1
    shift
    log="$evidence/logs/$label.log"
    printf 'Native services %s\n' "$label"
    result=0
    "$@" </dev/null >"$log" 2>&1 || result=$?
    printf '\nExit status: %s\n' "$result" >>"$log"
    cat "$log"
    printf 'Complete log: %s\n' "$log"
    return "$result"
}

build() {
    target=$1
    package=$2
    mode=$3
    shift 3
    logged "$target-build" odin build "$package" -o:"$mode" -vet -vet-nil-deref \
        -vet-uninitialized -vet-atomic-access -custom-attribute:raven_checked,raven_wrap \
        "$@" -out:"$out/$target"
}

suite=tests/native_completion/services
offline='(version 1) (allow default) (deny network*)'
# Each package and mode has one binary and one exact membership assertion.
for mode in $check_modes; do
    while read -r package count names; do
        target="tests-$(printf '%s' "$package" | tr / -)-$mode"
        set --
        if [ "$package" = odin/cmd/noko ]; then
            set -- -vet-packages:main
        fi
        build "$target" "$package" "$mode" -build-mode:test -define:ODIN_TEST_THREADS=1 \
            -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true "$@"
        logged "$target" /usr/bin/sandbox-exec -p "$offline" \
            python3 -B tests/native_tests.py "$out/$target" "$count" "$names"
    done < "$suite/odin-tests.txt"
done

build quota-discovery tests/quotaquery/consumer "$check_tool"
build quota-catalog tests/quotaquery/service_fixture "$check_tool"
logged quota-consumer "$out/quota-discovery"
logged quota-discovery python3 -B "$suite/quota.py" discovery "$cli" "$baseline"
logged quota-cli /usr/bin/sandbox-exec -p "$offline" \
    python3 -B "$suite/quota.py" cli "$run/quota" "$cli" "$out/quota-catalog"
logged quota-serve /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*) (allow network-bind (local ip "localhost:*")) (allow network-inbound (local ip "localhost:*")) (allow network-outbound (remote ip "localhost:*"))' \
    python3 -B tests/quotaquery/service.py "$run/quota" "$cli" "$out/quota-catalog"

logged typed-provider python3 -B "$suite/typed.py" "$out" "$cli"

build delivery-command odin/cmd/noko-desktop-delivery "$check_tool"
build delivery-sibling tests/desktop_delivery/command/sibling "$check_tool"
build delivery-stage tests/desktop_delivery/build_stage "$check_tool"
logged desktop-delivery python3 -B "$suite/delivery.py" "$out/delivery" "$out/delivery-command" \
    "$out/delivery-sibling" "$out/delivery-stage"
