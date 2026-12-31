run_case tiktok-saved-units units "$offline" "$suite/tiktokbusiness/saved" 2 \
    tiktokbusiness_saved_test.tiktokbusiness_saved_compiler_lowers_and_checks_assertions,tiktokbusiness_saved_test.tiktokbusiness_saved_compiler_refuses_duplicate_and_surplus_operands
run_case tiktok-probe driver_probe tiktok-driver "$suite/tiktokbusiness/driver" \
    "$suite/tiktokbusiness/probe.py" "$bin/tiktok-driver" --work-root "$run" --noko "$cli"
