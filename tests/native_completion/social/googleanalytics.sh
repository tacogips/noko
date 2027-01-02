run_case googleanalytics-units units "$offline" "$suite/googleanalytics" 4 \
    googleanalytics_consumer.googleanalytics_discovery,googleanalytics_consumer.googleanalytics_wire_and_negative_grammar,googleanalytics_consumer.googleanalytics_graphql_preflight,googleanalytics_consumer.googleanalytics_every_discovery_example_is_a_typed_request
run_case googleanalytics-saved-units units "$offline" "$suite/googleanalytics/saved" 2 \
    googleanalytics_saved_consumer.googleanalytics_saved_native_and_grant,googleanalytics_saved_consumer.googleanalytics_saved_literal_refusals
run_case googleanalytics-probe driver_probe googleanalytics-driver "$suite/googleanalytics/driver" \
    "$suite/googleanalytics/googleanalytics_probe.py" "$bin/googleanalytics-driver" --work-root "$run"
