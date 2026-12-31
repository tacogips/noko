#!/bin/sh
# Run the saved productivity native gates from the repository root.
# NOKO_PRODUCTIVITY_BASELINE names the approved UTF-8 JSON transcript.
# Format: {"revision":"<40 hex>", "responses":[{"argv":["--help"],
#          "exit":0, "stdout":"<verbatim bytes as text>", "stderr":""}, ...]}.
set -eu
umask 077

if [ "$#" -ne 2 ]; then
    echo "usage: sh tests/native_completion/productivity.sh /absolute/noko /absolute/noko-storage" >&2
    exit 2
fi
for executable in "$@"; do
    case "$executable" in
        /*) test -f "$executable" && test -x "$executable" || exit 2 ;;
        *) echo "an absolute executable path is required" >&2; exit 2 ;;
    esac
done
cli=$1
worker=$2
if [ "${cli%/*}" != "${worker%/*}" ] || [ "${worker##*/}" != noko-storage ] || [ "$cli" = "$worker" ]; then
    echo "the ordinary CLI and its sibling noko-storage are required" >&2
    exit 2
fi

. scripts/check-modes.sh
baseline=${NOKO_PRODUCTIVITY_BASELINE:?set NOKO_PRODUCTIVITY_BASELINE to the approved discovery transcript JSON}
case "$baseline" in
    /*) test -f "$baseline" && test -r "$baseline" || exit 2 ;;
    *) echo "NOKO_PRODUCTIVITY_BASELINE must be an absolute file path" >&2; exit 2 ;;
esac
output=${RAVEN_OUTPUT_DIR:-}
if [ -z "$output" ]; then
    output=$(bin/raven home)
fi
output=$(cd "$output" && pwd -P)
out=$(mktemp -d "$output/native-productivity.XXXXXXXX")
office=
status_file="$out/status.txt"
finish() {
    status=$?
    trap - 0
    printf 'exit=%s\n' "$status" >>"$status_file"
    if [ -n "$office" ]; then rm -rf "$office"; fi
    printf 'Saved productivity exit=%s, logs in %s\n' "$status" "$out" >&2
    exit "$status"
}
trap finish 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

office=$(mktemp -d /private/tmp/noko-office.XXXXXXXX)
export ODIN_BUILD_ROOT="$office"
root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
mkdir "$run/home" "$run/docs" "$run/unit"
export HOME="$run/home" TMPDIR="$run" TMP="$run" TEMP="$run"
export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share" XDG_STATE_HOME="$HOME/.local/state"
export OTEL_SDK_DISABLED=true NO_COLOR=1
unset PYTHONOPTIMIZE

support=tests/native_completion/productivity
suite=tests/productivitynative
vet='-vet -vet-nil-deref -vet-uninitialized -vet-atomic-access'
attributes=-custom-attribute:raven_checked,raven_wrap
unit_flags='-build-mode:test -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true'
no_network='(version 1) (allow default) (deny network*)'
loopback="$no_network
    (allow network-bind (local tcp \"localhost:*\"))
    (allow network-inbound (local tcp \"localhost:*\"))
    (allow network-outbound (remote tcp \"localhost:*\"))
    (deny mach-lookup (global-name \"com.apple.mDNSResponder\"))
    (deny mach-lookup (global-name \"com.apple.mDNSResponderHelper\"))
    (deny mach-lookup (global-name \"com.apple.networkd\"))"

gate() {
    label=$1
    shift
    log="$out/$label.log"
    status=0
    "$@" </dev/null >"$log" 2>&1 || status=$?
    printf '\nexit=%s\n' "$status" >>"$log"
    printf '%s exit=%s %s\n' "$label" "$status" "$log" >>"$status_file"
    printf '%s exit=%s %s\n' "$label" "$status" "$log"
    return "$status"
}

build() {
    binary=$1
    package=$2
    shift 2
    gate "build-${binary##*/}" odin build "$package" $vet "$attributes" "-o:$check_tool" "-out:$binary" "$@"
}
units() {
    binary=$1
    count=$2
    names=$3
    directory="$run/unit/${binary##*/}"
    mkdir "$directory"
    gate "test-${binary##*/}" /usr/bin/sandbox-exec -p "$no_network" \
        python3 -B "$support/run.py" units "$directory" "$binary" "$count" "$names"
}
local_journey() {
    name=$1
    shift
    gate "$name" /usr/bin/sandbox-exec -p "$loopback" python3 -B "$@"
}

# Run frozen discovery before building fixture CLIs. The recorded baseline
# is independent of this checkout and the original discovery gate checks all
# saved rows, detail blocks, negative selectors and historical crosswalks.
gate consumer-discovery python3 -B "$support/run.py" discovery "$cli" "$baseline" "$run/discovery" "$out"
gate service-discovery python3 -B tests/serviceworkflow/discovery.py "$cli"

# Reuse one main test binary for the local contracts and all journey hosts.
# The flowplan, runhost, catalog, Google Docs and guides package suites already
# exercise their own tests in mise. Keep the existing suite counts with those owners.
build "$out/noko-tests" odin/cmd/noko $unit_flags -vet-packages:main -define:RUNHOST_DRIVER=true
units "$out/noko-tests" 5 main.calendar_saved_cli_exact_flags,main.drive_wrong_arms_and_unsigned_dispatch_do_not_open_clients,main.gmail_workflow_lease_binds_the_first_login_and_current_generation,main.productivity_help_requires_a_registered_family_handler,main.production_join_places_every_added_operation

build "$out/calendar-contracts" "$suite/calendar" $unit_flags
units "$out/calendar-contracts" 4 saved_calendar_test.registry_and_direct_builders_match_saved_rows,saved_calendar_test.saved_raw_only_allows_one_calendar_relative_request,saved_calendar_test.saved_free_busy_bounds_and_meet_id,saved_calendar_test.expiration_and_physical_claim_survive_reopen

build "$out/docs-contracts" "$suite/docs" $unit_flags
units "$out/docs-contracts" 2 saved_docs_tests.saved_docs_typed_grant_and_projection,saved_docs_tests.saved_docs_selector_rejects_unrelated_rights

build "$out/gmail-contracts" "$suite/gmail_action/contracts" $unit_flags
units "$out/gmail-contracts" 3 gmail_action_contracts.gmail_action_saved_source_contract,gmail_action_contracts.gmail_action_cli_selector_contract,gmail_action_contracts.gmail_action_typed_grant_checks_the_selected_save_and_targets

build "$out/gmail-intent" tests/catalogparity/gmail_intent $unit_flags
units "$out/gmail-intent" 3 gmail_draft_consumer.reviewed_mail_uses_closed_shape,gmail_draft_consumer.reviewed_intent_keeps_authenticated_evidence,gmail_draft_consumer.reviewed_mail_allocation_failure_never_publishes_partial_body

build "$out/service-consumer" tests/serviceworkflow/consumer $unit_flags
units "$out/service-consumer" 2 serviceworkflow_consumer.service_extension_keeps_exact_ids_examples_and_ordinals,serviceworkflow_consumer.service_extension_rejects_aliases_and_core_ids

build "$out/office-driver" "$suite/shared/driver"
local_journey office-shared "$suite/shared/check.py" "$out/office-driver" "$run"

build "$out/docs-cli" odin/cmd/noko -vet-packages:main -define:RUNHOST_DRIVER=true -define:NOKO_DOCS_FIXTURE=true
build "$out/gdocs-driver" tests/google_docs/driver
local_journey docs "$suite/docs/workflow.py" "$out/docs-cli" "$out/gdocs-driver" "$run/docs"

build "$out/calendar-driver" tests/calendar/driver
build "$out/gmail-driver" tests/gmail_read/driver
legacy_journey() {
    name=$1
    script=$2
    driver=$3
    test_name=$4
    local_journey "$name" "$support/run.py" journey "$out/$name-commands" "$test_name" "$script" \
        "$cli" "$out/noko-tests" "$driver" "$run/$name"
}
legacy_journey sheets "$suite/sheets/journeys.py" "$out/gdocs-driver" main.sheets_saved_loopback_workflow
legacy_journey drive "$suite/drive/journey.py" "$out/gdocs-driver" main.drive_loopback_workflow
legacy_journey calendar "$suite/calendar/journey.py" "$out/calendar-driver" main.calendar_loopback_workflow
legacy_journey gmail-draft tests/catalogparity/gmail_draft.py "$out/gmail-driver" main.gmail_draft_loopback_workflow

gate stage-consumer python3 -B "$suite/consumer/stage.py" "$run/consumer-source"
build "$out/noko-productivity-fixture" "$run/consumer-source/odin/cmd/noko" -vet-packages:main -define:RUNHOST_DRIVER=true
gate consumer-journeys python3 -B "$support/run.py" consumer "$out/noko-productivity-fixture" "$run/consumer" "$out/consumer-commands"

gate build-gmail-fixtures python3 -B "$support/run.py" gmail-build "$run" "$out"
local_journey gmail-collection "$support/run.py" collection "$run/collection" "$out"
gate gmail-digest python3 -B "$support/run.py" digest "$run/digest" "$out"
local_journey gmail-actions "$support/run.py" actions "$run/actions" "$out"
