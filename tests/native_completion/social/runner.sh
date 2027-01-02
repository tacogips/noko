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
    if [ "$phase" = plan ]; then
        printf '%s\t%s\n' "$case_name" "$label" >>"$evidence/dispatch.tsv"
        exit
    fi
    log="$evidence/logs/$label.log"
    [ ! -e "$log" ] || exit 1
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
    if [ "$phase" = plan ]; then
        case " $registered " in
            *" $case_name "*) echo "Duplicate social case: $case_name" >&2; exit 1 ;;
        esac
        registered="$registered $case_name"
    fi
    case " $requested " in
        *" $case_name "*) ;;
        *) [ -z "$requested" ] || return 0 ;;
    esac
    work="$run/cases/$case_name"
    if [ "$phase" = plan ]; then
        printf '%s\n' "$case_name" >>"$evidence/planned-cases"
        ( "$@" ) || verdict=1
        return
    fi
    mkdir "$work" "$work/home" "$work/tmp"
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
        "XDG_CONFIG_HOME=$work/home/.config" "XDG_DATA_HOME=$work/home/.local/share" \
        "XDG_STATE_HOME=$work/home/.local/state" "XDG_CACHE_HOME=$work/home/.cache" \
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

build_plan() {
    # Identical build environment for every consumer. Keep selectors, linker
    # overrides, provider variables and shell startup files out of the build.
    /usr/bin/env -i "PATH=$PATH" "HOME=$run/home" "TMPDIR=$run" "TMP=$run" "TEMP=$run" \
        LC_ALL=C NO_COLOR=1 "$python" -IB "$support/builds.py" "$evidence" "$odin" "$cli" "$worker" "$@"
}

compile() {
    target=$1
    package=$2
    mode=$3
    shift 3
    set -- build "$package" "-o:$mode" -debug -vet -vet-nil-deref \
        -vet-uninitialized -vet-atomic-access -custom-attribute:raven_checked,raven_wrap "$@"
    if [ "$phase" = plan ]; then
        build_plan register "$target" "$@" || return
        built="$bin/$target"
    else
        built=$(build_plan use "$target" "$@") || return
    fi
}

compile_units() {
    unit_target=$1
    shift
    source=$1
    shift
    optimization=$1
    shift
    compile "$unit_target" "$source" "$optimization" -build-mode:test \
        -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 \
        -define:ODIN_TEST_LOG_STATE_CHANGES=true "$@"
}

record_selection() {
    if [ "$phase" = plan ]; then
        printf '%s\t%s\t%s\n' "$@" >>"$evidence/planned-selections.tsv"
    else
        printf '%s\t%s\t%s\n' "$@" >>"$evidence/selections.tsv"
    fi
}

units() {
    profile=$1
    unit_package=$2
    count=$3
    names=$4
    shift 4
    unit_status=0
    runner="$PWD/tests/native_tests.py"
    for unit_mode in $check_modes; do
        target="$case_name-$unit_mode"
        cwd="$work/$unit_mode"
        if [ "$phase" = execute ]; then
            mkdir "$cwd" || return 1
            if [ "$unit_package" = odin/runhost ]; then mkdir "$cwd/.raven" || return 1; fi
        fi
        if compile_units "$target" "$unit_package" "$unit_mode" "$@"; then
            record_selection "$target" "$count" "$names" || return 1
            logged "$target" unit_fixture "$cwd" "$profile" "$runner" "$built" "$count" "$names" || unit_status=1
        else
            unit_status=1
        fi
    done
    return "$unit_status"
}

# The plan binds all consumers of a driver to the same recipe and result.
build_once() {
    artifact=$1
    driver_package=$2
    shift 2
    compile "$artifact" "$driver_package" "$check_tool" "$@"
}

driver_probe() {
    driver_label=$1
    driver_source=$2
    shift 2
    build_once "$driver_label" "$driver_source" || return
    # Preserve existing probe signatures, substituting the canonical producer.
    for arg do
        shift
        if [ "$arg" = "$bin/$driver_label" ]; then arg=$built; fi
        set -- "$@" "$arg"
    done
    logged "$case_name" fixture "$loopback" "$@"
}
