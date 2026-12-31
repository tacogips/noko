. scripts/check-modes.sh

x_driver_flags='-define:NOKO_X_RACE_AUDIT=true -define:NOKO_X_ATTACHED_JOURNAL_FIXTURE=true'

# The standalone coordinators apply their own Seatbelt profile to each child.
build_x_driver() {
    build_once x-driver "$suite/x/driver" $x_driver_flags
}

run_x_probe() {
    report="$evidence/x-race.jsonl"
    clean_env /usr/bin/env "NOKO_X_DRIVER_BUILD_PLAN=$evidence/build-plan.json" \
        "$python" -B "$suite/x/probe.py" --driver "$built" \
        --work-root "$work/tmp" --race-report "$report" || return
    clean_env "$python" -IB "$support/x_race_report.py" "$built" "$report"
}

x_probe() {
    build_x_driver && logged "$case_name" run_x_probe
}
run_case x-probe x_probe

x_driver_control() {
    build_x_driver &&
        logged "$case_name" clean_env /usr/bin/env "NOKO_X_DRIVER_BUILD_PLAN=$evidence/build-plan.json" \
            "$python" -B "$suite/x/$1" --driver "$built" \
            --openssl /usr/bin/openssl --work-root "$work/tmp"
}
run_case x-attached x_driver_control attached_cases.py
run_case x-probe-framing x_driver_control probe_framing_test.py
run_case x-writer-workspace x_driver_control writer_workspace_test.py
run_case x-driver-directory-descriptor x_driver_control driver_directory_descriptor_test.py
run_case x-race-harness x_driver_control race_harness_test.py
run_case x-race-abi logged x-race-abi fixture "$offline" "$suite/x/race_abi_test.py" -v
run_case x-race-oracle logged x-race-oracle fixture "$offline" "$suite/x/race_oracle_test.py" -v
run_case x-race-bridge-inspection logged x-race-bridge-inspection fixture "$offline" "$suite/x/race_bridge_inspection_test.py" -v

run_case x-race-units units "$offline" "$suite/x/driver" 19 \
    main.x_digest_fixture_approval_has_two_frames,main.x_fixture_write_output_preserves_frames,main.x_fixture_write_output_reports_failed_write,main.x_race_audit_busy_preserves_raw_flock_and_close,main.x_race_audit_claim_cut_and_status_use_authenticated_prefix,main.x_race_audit_short_consumed_preserves_invalid_read,main.x_race_audit_wrong_confirmation_preserves_denial,main.x_race_control_exclusive_and_written_hold_real_consumed_publication,main.x_race_control_phase_hold_observes_durable_claim,main.x_race_control_rejects_bad_descriptors_and_early_release,main.x_race_control_rejects_wrong_and_duplicate_release,main.x_race_control_requires_read_only_matching_directory,main.x_race_control_waits_after_real_missing_reads,main.x_race_drop_right_denies_apply_at_current_account_bind,main.x_race_drop_right_refuses_other_writer_policy,main.x_race_inspector_binds_production_preview_and_claim,main.x_race_inspector_distinguishes_partial_and_rejects_bad_mac,main.x_race_inspector_reports_json_output_exhaustion,main.x_race_inspector_requires_parent_and_authenticated_clock \
    $x_driver_flags

x_execution_flags=-define:NOKO_X_EXECUTION_TLS_TEST=true
run_case x-execution-expiry units "$offline" odin/connectors/x 1 \
    x.x_unused_approval_expiry_denies_before_consumption "$x_execution_flags"

x_execution_tls() {
    scenario=$1
    names=$2
    result=0
    runner="$PWD/tests/native_tests.py"
    peer="$PWD/odin/connectors/x/execution_tls_fixture.py"
    decoder="$PWD/$support/x_decoder_tls.py"
    for unit_mode in $check_modes; do
        target="$case_name-$unit_mode"
        cwd="$work/$unit_mode"
        if [ "$phase" = execute ]; then mkdir "$cwd" || return 1; fi
        if compile_units "$target" odin/connectors/x "$unit_mode" "$x_execution_flags"; then
            record_selection "$target" 1 "$names" || return 1
            if [ "$scenario" = posts-decoder-coverage ]; then
                logged "$target" unit_fixture "$cwd" "$loopback" "$decoder" \
                    "$evidence/logs/$target-rows" "$peer" "$runner" "$built" "$names" || result=1
            else
                logged "$target" unit_fixture "$cwd" "$loopback" "$peer" "$scenario" \
                    "$python" -B "$runner" "$built" 1 "$names" || result=1
            fi
        else
            result=1
        fi
    done
    return "$result"
}
run_case x-execution-repost x_execution_tls repost x.x_execution_tls_repost_reopens_without_actor
run_case x-execution-durability x_execution_tls durability x.x_execution_tls_contender_and_durable_reopen
run_case x-execution-validation x_execution_tls validation x.x_execution_tls_validation_reports_zero_phases
run_case x-execution-posts x_execution_tls posts x.x_execution_tls_flat_posts_coverage_controls
run_case x-collection-owner x_execution_tls collection-owner x.x_collection_owner_tls_real_turns
run_case x-collection-owner-subject x_execution_tls collection-owner-subject x.x_collection_owner_tls_subject_refusal
run_case x-posts-decoder-coverage x_execution_tls posts-decoder-coverage x.x_execution_tls_posts_decoder_coverage


x_processing_tls() {
    names=soc_effects.x_processing_tls_sends_suffix_only_after_live_resolution
    result=0
    for unit_mode in $check_modes; do
        target="$case_name-$unit_mode"
        if compile_units "$target" odin/connectors/soceffects "$unit_mode" -define:NOKO_X_PROCESSING_TLS_TEST=true; then
            record_selection "$target" 1 "$names" || return 1
            logged "$target" fixture "$loopback" odin/connectors/soceffects/processing_tls_fixture.py \
                "$python" -B tests/native_tests.py "$built" 1 "$names" || result=1
        else
            result=1
        fi
    done
    return "$result"
}
run_case x-processing-tls x_processing_tls

run_case x-reader-units units "$offline" odin/connectors/x/reader_probe 1 \
    reader_probe.reader_probe_installs_and_binds_reader_policy

strict_reader() {
    probe="$PWD/odin/connectors/x/reader_probe/probe.py"
    printf 'X reader TLS driver %s via %s in %s\n' "$built" "$probe" "$work"
    unit_fixture "$work" "$loopback" "$probe" --driver "$built" || return
    printf '%s\n' 'X reader TLS assertions completed.'
}

x_reader_probe() {
    if [ "$phase" = execute ]; then mkdir "$work/.raven" || return; fi
    build_once x-reader-driver odin/connectors/x/reader_probe &&
        logged "$case_name" strict_reader
}
run_case x-reader-probe x_reader_probe
