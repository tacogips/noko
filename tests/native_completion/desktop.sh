#!/bin/sh
# Desktop migration checks with the prepared ordinary Noko executables.
# Run from the checkout root: sh -eu tests/native_completion/desktop.sh NOKO NOKO_STORAGE
set -eu
umask 077
. scripts/check-modes.sh

usage() {
    echo 'usage: sh -eu tests/native_completion/desktop.sh /path/to/noko /path/to/noko-storage' >&2
    exit 2
}

[ "$#" -eq 2 ] || usage
cli=$1
worker=$2
case "$cli" in /*) ;; *) usage ;; esac
case "$worker" in /*) ;; *) usage ;; esac
if ! [ -f "$cli" ] || ! [ -x "$cli" ] || ! [ -f "$worker" ] || ! [ -x "$worker" ]; then
    echo 'desktop checks require two prepared executable files' >&2
    exit 2
fi
cli_dir=$(cd -P "${cli%/*}/" && pwd -P)
worker_dir=$(cd -P "${worker%/*}/" && pwd -P)
if [ "$cli_dir" != "$worker_dir" ]; then
    echo 'noko and noko-storage must be in the same directory' >&2
    exit 2
fi

root=$(python3 -B scripts/odin_paths.py)
output=${RAVEN_OUTPUT_DIR:-}
if [ -z "$output" ]; then
    if [ ! -x bin/raven ]; then
        echo 'desktop checks need RAVEN_OUTPUT_DIR or a prepared bin/raven' >&2
        exit 2
    fi
    output=$(bin/raven home)
fi
[ -n "$output" ] || exit 2
output=$(cd -P "$output" && pwd -P)
revision=$(git rev-parse --verify HEAD)
run=$(mktemp -d "$root/run.XXXXXXXX")
evidence=
finish() {
    status=$?
    trap - EXIT
    if [ -n "$evidence" ]; then
        printf 'desktop exit %s\n' "$status" >> "$evidence/status.log"
        printf 'desktop exit %s, evidence %s\n' "$status" "$evidence"
    fi
    if [ "$status" -eq 0 ] || [ -z "$evidence" ]; then
        rm -rf -- "$run"
    else
        printf 'desktop fixture evidence retained at %s\n' "$run" >&2
    fi
    exit "$status"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
evidence=$(mktemp -d "$output/native-desktop.XXXXXXXX")
mkdir "$run/home" "$run/tmp" "$run/owner" "$run/owner-serve" "$run/markdown" "$run/topics" "$run/operations" "$evidence/bin"
export HOME="$run/home" TMPDIR="$run/tmp" TMP="$run/tmp" TEMP="$run/tmp"
bin="$evidence/bin"
printf 'revision %s\nmode %s\nfixtures %s\n' "$revision" "$check_tool" "$run" > "$evidence/status.log"

logged() {
    label=$1
    shift
    log="$evidence/$label.log"
    printf 'running %s, log %s\n' "$label" "$log"
    status=0
    {
        printf 'argv:'
        printf ' <%s>' "$@"
        printf '\n'
        # Propagate the prepared tool PATH and private directories only. Each
        # journey supplies its own local grants, endpoints and child environment.
        env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" TMP="$TMP" TEMP="$TEMP" \
            LC_ALL=C NO_COLOR=1 PYTHONUTF8=1 "$@" </dev/null || status=$?
        printf '\n[exit %s]\n' "$status"
    } > "$log" 2>&1
    printf '%s exit %s log %s\n' "$label" "$status" "$log" >> "$evidence/status.log"
    if [ "$status" -ne 0 ]; then
        tail -n 60 "$log" >&2
    fi
    return "$status"
}

build_driver() (
    name=$1 package=$2
    shift 2
    logged "build-$name" odin build "$package" -debug -o:"$check_tool" \
        -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access "$@" -out:"$bin/$name"
)

native_tests() {
    name=$1 package=$2 count=$3 names=$4
    shift 4
    build_driver "$name-tests" "$package" -build-mode:test \
        -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
        -define:ODIN_TEST_LOG_STATE_CHANGES=true "$@"
    logged "$name-tests" python3 -B tests/native_tests.py "$bin/$name-tests" "$count" "$names"
}

logged prepared-executables shasum -a 256 "$cli" "$worker"

# The older app, window, runhost and placement gates still run their own
# suites. Select only the focused cases outside those registrations here.
native_tests admission odin/desktopjobs 1 \
    desktopjobs.future_reload_binding_freezes_cohort_without_reserving_session
native_tests instances odin/cmd/noko 5 \
    main.instance_execution_reopens_after_its_root_moves_at_journal_ready,main.instance_desktop_barriers_preserve_the_exact_reservation,main.instance_desktop_reload_refuses_a_swapped_file,main.instance_desktop_overlaps_reload_and_stops_an_older_session,main.instance_desktop_previews_grants_and_runs_offline_agent \
    -vet-packages:main,instances,instanceexecution
native_tests catalog-inputs tests/app_workflows/driver 1 \
    main.catalog_desktop_reopens_inputs_and_retires_them_on_selection
native_tests markdown odin/appscreens/timeline/markdown 4 \
    timeline_markdown.block_rows,timeline_markdown.literal_fences,timeline_markdown.inert_inline,timeline_markdown.bounded_progress
native_tests topic-disclosure odin/appscreens/topics/disclosure 4 \
    disclosure.exact_selection_required,disclosure.late_a_b_a_and_revocation,disclosure.recovered_health_cannot_reveal_unchanged,disclosure.next_belongs_to_one_result_and_cursor
native_tests operation-request odin/appscreens/operations/request 5 \
    operations_request.fresh_confirmation_is_the_only_admission,operations_request.identical_record_is_lookup_through_every_phase,operations_request.changed_or_consumed_proposal_is_stale,operations_request.exhaustion_and_denial_do_not_issue_a_preview,operations_request.cursor_is_bound_to_exact_terminal_chain

build_driver shell tests/app_shell/driver
logged desktop-owner python3 -B tests/app_shell/check.py desktop-owner "$bin/shell" "$run/owner"
logged independent-serve python3 -B tests/web_settings/journey.py desktop-owner "$run/owner-serve" "$cli" "$bin/shell"

build_driver workflows tests/app_workflows/driver
logged catalog-workflows python3 -B tests/app_workflows/desktop.py "$bin/workflows" "$cli" "$run/catalog"

build_driver desktop-job tests/app_instances/desktop_job_driver
logged desktop-jobs python3 -B tests/app_instances/desktop_jobs.py "$cli" "$bin/desktop-job" "$run"
logged desktop-job-refusals python3 -B tests/app_instances/desktop_job_driver/refusals.py "$cli" "$bin/desktop-job" "$run"

# The ordinary CLI remains the companion except at the explicitly observed
# child cut boundaries. Keep the clock fixture isolated from that build.
build_driver instances tests/app_instances/driver
build_driver admission-noko odin/cmd/noko -vet-packages:main -define:DESKTOP_ADMISSION_FIXTURE=true
logged instance-runtime python3 -B tests/app_instances/desktop_runtime.py "$cli" "$bin/instances" "$run" "$bin/admission-noko"

build_driver markdown tests/desktop_markdown/driver
logged timeline-markdown python3 -B tests/desktop_markdown/journey.py "$run/markdown" "$cli" "$bin/markdown"

build_driver topics tests/desktop_topics/driver
build_driver topic-clock odin/cmd/noko -vet-packages:main -custom-attribute:raven_checked,raven_wrap -define:TOPIC_JOB_DRIVER=true
logged topic-details python3 -B tests/desktop_topics/journey.py "$cli" "$bin/topic-clock" "$bin/topics" "$run/topics" "$revision"

build_driver operations tests/desktop_operations/driver
logged local-operations python3 -B tests/desktop_operations/journey.py "$run/operations" "$cli" "$bin/operations"
