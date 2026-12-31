#!/bin/sh
# Offline service journeys from the checkout root with the prepared ordinary pair.
set -eu
umask 077
. scripts/check-modes.sh

ordinary=
if [ "$#" -eq 3 ] && [ "$1" = --ordinary ]; then
    ordinary=1
    shift
fi
if [ "$#" -ne 2 ]; then
    echo "usage: sh -eu tests/native_completion/services.sh [--ordinary] /absolute/noko /absolute/noko-storage" >&2
    exit 2
fi
cli=$1
worker=$2
for command in "$cli" "$worker"; do
    case "$command" in
        /*) if [ -f "$command" ] && [ -x "$command" ] && [ ! -L "$command" ]; then continue; fi ;;
    esac
    echo "services requires absolute regular executable paths" >&2
    exit 2
done
if [ "${cli%/*}" != "${worker%/*}" ] || [ "$cli" -ef "$worker" ] || [ "${worker##*/}" != noko-storage ]; then
    echo "services requires the ordinary CLI and its adjacent noko-storage worker" >&2
    exit 2
fi
suite=tests/native_completion/services
baseline="$PWD/$suite/8d5ef35f.json"
if [ -z "$ordinary" ]; then
    : "${NOKO_DELIVERY_SOURCE:?supply the prepared offline source export}"
    : "${NOKO_DELIVERY_TOOLCHAIN:?supply the prepared offline toolchain}"
    : "${NOKO_DELIVERY_REVISION:?supply the source revision}"
    : "${NOKO_DELIVERY_SOURCE_DIGEST:?supply the reviewed source snapshot digest}"
    : "${NOKO_DELIVERY_TOOLCHAIN_DIGEST:?supply the reviewed toolchain snapshot digest}"
else
    : "${RAVEN_OUTPUT_DIR:?supply a private directory for scope evidence}"
fi

# The scope owner supplies the trusted tool PATH. Use this same interpreter for
# every Python helper and pass only the helper-specific environment.
python=$(command -v python3)
odin=$(command -v odin)
for tool in "$python" "$odin"; do
    case "$tool" in
        /*) if [ -f "$tool" ] && [ -x "$tool" ]; then continue; fi ;;
    esac
    echo "services requires absolute Python and Odin executables" >&2
    exit 2
done
if [ "${ODIN_BUILD_ROOT+x}" = x ]; then
    root=$(/usr/bin/env -i HOME="$HOME" ODIN_BUILD_ROOT="$ODIN_BUILD_ROOT" PATH=/usr/bin:/bin LC_ALL=C \
        "$python" -IB scripts/odin_paths.py)
else
    root=$(/usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin LC_ALL=C "$python" -IB scripts/odin_paths.py)
fi
build_root=${root%/*}
run=
out=
evidence=
cleanup_services() {
    status=$?
    trap - EXIT
    if [ -n "$run" ]; then /bin/rm -rf "$run" || status=1; fi
    if [ "$status" -eq 0 ] && [ -n "$out" ]; then /bin/rm -rf "$out" || status=1; fi
    if [ -n "$evidence" ]; then
        printf '%s\n' "$status" >"$evidence/exit-status" || status=1
        printf 'Native services exit %s. Complete evidence: %s\n' "$status" "$evidence"
    fi
    exit "$status"
}
trap cleanup_services EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

output_root=${RAVEN_OUTPUT_DIR:-"$PWD/.raven"}
case "$output_root" in
    /*) ;;
    *) echo "services requires an absolute evidence root" >&2; exit 2 ;;
esac
mkdir -p "$output_root"
output_root=$(cd "$output_root" && pwd -P)
evidence=$(mktemp -d "$output_root/native-services.XXXXXXXX")
run=$(mktemp -d "$root/run.XXXXXXXX")
out="$evidence/artifacts"
mkdir "$run/home" "$run/quota" "$evidence/logs" "$evidence/binaries" "$out"

scope() {
    if [ -n "$check_release" ]; then set -- ODIN_CHECK_RELEASE=1 "$@"; fi
    /usr/bin/env -i PATH="$PATH" LC_ALL=C ODIN_BUILD_ROOT="$build_root" RAVEN_OUTPUT_DIR="$evidence" \
        HOME="$run/home" TMPDIR="$run" TEMP="$run" TMP="$run" \
        XDG_CONFIG_HOME="$run/home/.config" XDG_DATA_HOME="$run/home/.local/share" \
        XDG_STATE_HOME="$run/home/.local/state" XDG_CACHE_HOME="$run/home/.cache" "$@"
}

logged() {
    label=$1
    shift
    log="$evidence/logs/$label.log"
    printf 'Native services %s\n' "$label"
    result=0
    scope "$@" </dev/null >"$log" 2>&1 || result=$?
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
    logged "$target-build" "$odin" build "$package" -o:"$mode" -debug -vet -vet-nil-deref \
        -vet-uninitialized -vet-atomic-access -custom-attribute:raven_checked,raven_wrap \
        "$@" -out:"$out/$target"
    logged "$target-seal" "$python" -IB "$suite/ordinary.py" seal \
        "$out/$target" "$evidence/binaries/$target"
}

verify_binary() {
    logged "$2" "$python" -IB "$suite/ordinary.py" verify "$out/$1" "$evidence/binaries/$1"
}

offline='(version 1) (allow default) (deny network*)'
logged service-plan "$python" -IB "$suite/ordinary.py" plan
# Each package and flag set has one producer and one exact membership assertion.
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
            "$python" -B tests/native_tests.py "$out/$target" "$count" "$names"
    done < "$suite/odin-tests.txt"
done

build quota-discovery tests/quotaquery/consumer "$check_tool"
build quota-catalog tests/quotaquery/service_fixture "$check_tool"
logged quota-consumer /usr/bin/sandbox-exec -p "$offline" "$out/quota-discovery"
logged quota-discovery "$python" -B "$suite/quota.py" discovery "$cli" "$baseline"
logged quota-cli /usr/bin/sandbox-exec -p "$offline" \
    "$python" -B "$suite/quota.py" cli "$run/quota" "$cli" "$out/quota-catalog"
# The same immutable, single-mode catalog producer supplies both quota journeys.
verify_binary quota-catalog quota-catalog-before-serve
logged quota-serve /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*) (allow network-bind (local ip "localhost:*")) (allow network-inbound (local ip "localhost:*")) (allow network-outbound (remote ip "localhost:*"))' \
    "$python" -B tests/quotaquery/service.py "$run/quota" "$cli" "$out/quota-catalog"

logged typed-provider "$python" -B "$suite/typed.py" "$out" "$cli"
logged exporter-fixtures /usr/bin/sandbox-exec -p "$offline" "$python" -IB "$suite/ordinary.py" export-fixtures

if [ -z "$ordinary" ]; then
    mkdir "$out/delivery"
    build delivery-command odin/cmd/noko-desktop-delivery "$check_tool"
    build delivery-sibling tests/desktop_delivery/command/sibling "$check_tool"
    build delivery-stage tests/desktop_delivery/build_stage "$check_tool"
    logged desktop-delivery \
        NOKO_DELIVERY_SOURCE="$NOKO_DELIVERY_SOURCE" NOKO_DELIVERY_TOOLCHAIN="$NOKO_DELIVERY_TOOLCHAIN" \
        NOKO_DELIVERY_REVISION="$NOKO_DELIVERY_REVISION" NOKO_DELIVERY_SOURCE_DIGEST="$NOKO_DELIVERY_SOURCE_DIGEST" \
        NOKO_DELIVERY_TOOLCHAIN_DIGEST="$NOKO_DELIVERY_TOOLCHAIN_DIGEST" \
        "$python" -B "$suite/delivery.py" "$out/delivery" "$out/delivery-command" \
        "$out/delivery-sibling" "$out/delivery-stage"
fi

for receipt in "$evidence/binaries/"*; do
    name=${receipt##*/}
    verify_binary "$name" "$name-final"
done
if [ -n "$ordinary" ]; then
    printf '%s\n' 'Native ordinary services complete. Approved delivery remains outstanding.'
fi
