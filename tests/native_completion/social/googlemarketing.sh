run_case googlemarketing-units units "$offline" "$suite/googlemarketing/driver" 1 \
    googlemarketing_fixture.registration_and_scope_inventory
run_case googlemarketing-probe driver_probe googlemarketing-driver "$suite/googlemarketing/driver" \
    "$suite/googlemarketing/probe.py" "$bin/googlemarketing-driver" --work-root "$run"

# The production CLI children get Seatbelt rules from the existing consumer.
# The only other native invocation is the driver's local seed-native operation.
googlemarketing_cli() {
    build_once googlemarketing-driver "$suite/googlemarketing/driver" &&
        logged "$case_name" clean_env "$python" -B "$suite/googlemarketing/cli_probe.py" \
            "$cli" "$bin/googlemarketing-driver" --work-root "$run"
}
run_case googlemarketing-cli googlemarketing_cli
