. scripts/check-modes.sh

run_case instagram-units units "$offline" "$suite/instagram" 4 \
    instagram_test.instagram_specs_examples_and_grants,instagram_test.instagram_nested_graph_queries,instagram_test.instagram_writer_schema_and_scope,instagram_test.instagram_webhook_raw_body_and_unknown_fields
run_case instagram-saved-units units "$offline" "$suite/instagram/workflow" 3 \
    instagram_workflow_test.instagram_saved_read_lowers_and_checks_exact_rights,instagram_workflow_test.instagram_saved_mutation_checks_file_and_yes,instagram_workflow_test.instagram_disallows_conflicting_saved_cursor_aliases
run_case instagram-probe driver_probe instagram-driver "$suite/instagram/peer" \
    "$suite/instagram/probe.py" "$bin/instagram-driver"

instagram_tls() {
    names=main.instagram_direct_vocabulary,main.instagram_private_signed_imports_and_lease,main.instagram_private_webhook_challenge_and_decode,main.instagram_private_feature_binding,main.instagram_private_upload_continuation,main.instagram_private_upload_range_boundaries
    result=0
    for unit_mode in $check_modes; do
        target="$case_name-$unit_mode"
        scratch="$work/$unit_mode"
        if [ "$phase" = execute ]; then mkdir "$scratch" || return; fi
        record_selection "$target" 6 "$names" || return 1
        logged "$target" fixture "$loopback" "$support/instagram_tls.py" \
            "$scratch" "$odin" "$python" "$names" -debug "-o:$unit_mode" \
            -vet-packages:main -custom-attribute:raven_checked,raven_wrap || result=1
    done
    return "$result"
}
run_case instagram-tls instagram_tls
