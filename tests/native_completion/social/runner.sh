# Sourced by social.sh. Commands run in the foreground and each writes its own receipt.
. scripts/check-modes.sh
sandbox_profile() {
    "$python" -I -B - <<'PY'
import json
import os
import pwd

login_home = pwd.getpwuid(os.geteuid()).pw_dir.rstrip("/")
print("(version 1) (allow default) (deny network*)")
for path in (login_home + "/.noko", login_home + "/Library/Keychains", "/Library/Keychains"):
    print(f"(deny file-read* file-write* (subpath {json.dumps(path)}))")
for service in ("com.apple.mDNSResponder", "com.apple.mDNSResponderHelper", "com.apple.networkd",
                "com.apple.securityd", "com.apple.securityd.xpc", "com.apple.secd"):
    print(f"(deny mach-lookup (global-name {json.dumps(service)}))")
PY
}

logged() (
    label=$1
    shift
    log="$evidence/logs/$label.log"
    status=0
    printf 'Native social %s\n' "$label"
    "$@" </dev/null >"$log" 2>&1 || status=$?
    printf '\nExit status: %s\n' "$status" >>"$log" || exit 1
    printf '%s\t%s\t%s\n' "$label" "$status" "$log" >>"$evidence/commands.tsv" || exit 1
    printf '%s exit=%s %s\n' "$label" "$status" "$log"
    if [ "$status" -ne 0 ]; then tail -n 40 "$log"; fi
    exit "$status"
)

run_case() {
    case_name=$1
    shift
    registered="$registered $case_name"
    case " $requested " in
        *" $case_name "*) ;;
        *) [ -z "$requested" ] || return 0 ;;
    esac
    work="$run/cases/$case_name"
    mkdir "$work"
    mkdir "$work/home" "$work/tmp"
    if ( "$@" ); then
        status=0
    else
        status=$?
        verdict=1
    fi
    printf '%s\t%s\n' "$case_name" "$status" >>"$evidence/cases.tsv"
}

clean_env() {
    /usr/bin/env -i "PATH=$PATH" "HOME=$work/home" "TMPDIR=$work/tmp" "TMP=$work/tmp" "TEMP=$work/tmp" \
        LC_ALL=C NO_COLOR=1 OTEL_SDK_DISABLED=true "$@"
}

fixture() {
    profile=$1
    shift
    clean_env /usr/bin/sandbox-exec -p "$profile" "$python" -B "$@"
}

unit_fixture() (
    cd "$1" || exit 1
    shift
    fixture "$@"
)

compile() {
    target=$1
    package=$2
    mode=$3
    shift 3
    logged "$target-build" odin build "$package" "-o:$mode" -vet -vet-nil-deref \
        -vet-uninitialized -vet-atomic-access -custom-attribute:raven_checked,raven_wrap \
        "$@" "-out:$bin/$target"
}

units() {
    profile=$1
    package=$2
    count=$3
    names=$4
    shift 4
    unit_status=0
    runner="$PWD/tests/native_tests.py"
    for mode in $check_modes; do
        target="$case_name-$mode"
        cwd="$work/$mode"
        mkdir "$cwd" || return 1
        if [ "$package" = odin/runhost ]; then mkdir "$cwd/.raven" || return 1; fi
        if compile "$target" "$package" "$mode" -build-mode:test \
            -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 \
            -define:ODIN_TEST_LOG_STATE_CHANGES=true "$@"; then
            logged "$target" unit_fixture "$cwd" "$profile" "$runner" "$bin/$target" "$count" "$names" || unit_status=1
        else
            unit_status=1
        fi
    done
    return "$unit_status"
}

# Probes sharing a driver share its build, including its reported failure.
build_once() (
    artifact=$1
    package=$2
    shift 2
    receipt="$evidence/$artifact-build.status"
    if [ -f "$receipt" ]; then
        read -r status <"$receipt" || exit 1
    else
        status=0
        compile "$artifact" "$package" "$check_tool" "$@" || status=$?
        printf '%s\n' "$status" >"$receipt" || exit 1
    fi
    exit "$status"
)

driver_probe() {
    artifact=$1
    package=$2
    shift 2
    build_once "$artifact" "$package" &&
        logged "$case_name" fixture "$loopback" "$@"
}
