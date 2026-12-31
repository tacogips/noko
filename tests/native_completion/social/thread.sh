run_case thread-units units "$offline" "$suite/thread/spec" 4 \
    thread_spec_test.intents_keep_parameter_order_and_escape_plus,thread_spec_test.reader_paths_and_bounds,thread_spec_test.creation_form_checks_ranges_and_secondary_rights,thread_spec_test.protected_pkce_and_raw_webhook_verification
run_case thread-probe driver_probe thread-driver "$suite/thread/driver" \
    "$suite/thread/thread_probe.py" "$bin/thread-driver" --work-root "$run"
run_case thread-cli logged thread-cli fixture "$offline" \
    "$suite/thread/thread_cli.py" "$cli" --work-root "$run"
run_case thread-refusals logged thread-refusals fixture "$offline" \
    "$support/thread_refusals.py" "$cli"
