run_case instagram-units units "$offline" "$suite/instagram" 4 \
    instagram_test.instagram_specs_examples_and_grants,instagram_test.instagram_nested_graph_queries,instagram_test.instagram_writer_schema_and_scope,instagram_test.instagram_webhook_raw_body_and_unknown_fields
run_case instagram-saved-units units "$offline" "$suite/instagram/workflow" 3 \
    instagram_workflow_test.instagram_saved_read_lowers_and_checks_exact_rights,instagram_workflow_test.instagram_saved_mutation_checks_file_and_yes,instagram_workflow_test.instagram_disallows_conflicting_saved_cursor_aliases
run_case instagram-probe driver_probe instagram-driver "$suite/instagram/peer" \
    "$suite/instagram/probe.py" "$bin/instagram-driver"
