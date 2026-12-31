. scripts/check-modes.sh

# The loopback coordinator applies its own Seatbelt profile to each child.
x_probe() {
    build_once x-driver "$suite/x/driver" &&
        logged "$case_name" clean_env "$python" -B "$suite/x/probe.py" --driver "$built"
}
run_case x-probe x_probe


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
