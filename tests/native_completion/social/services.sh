run_case service-consumer-units units "$offline" tests/serviceworkflow/consumer 2 \
    serviceworkflow_consumer.service_extension_keeps_exact_ids_examples_and_ordinals,serviceworkflow_consumer.service_extension_rejects_aliases_and_core_ids

# The discovery consumer applies its own network-denial profile to the ordinary CLI.
run_case service-discovery logged service-discovery clean_env "$python" -B \
    tests/serviceworkflow/discovery.py "$cli"

service_workflow() {
    probe=$1
    shift
    # Only the fixture may inject the release failure and receipt crash cuts.
    build_once service-fixture odin/cmd/noko -vet-packages:main -define:RUNHOST_DRIVER=true \
        -define:NOKO_WRIKE_OFFLINE=true -define:NOKO_RESEND_FIXTURE=true \
        -define:DOCUMENT_OCR_OFFLINE_FIXTURE=true &&
        logged "$case_name" fixture "$loopback" "$probe" "$bin/service-fixture" "$@"
}

run_case wrike-workflow service_workflow tests/wrike/workflow.py
run_case resend-workflow service_workflow tests/resend/workflow.py
documentocr_workflow() {
    service_workflow tests/documentocr/workflow.py "$work"
}
run_case documentocr-workflow documentocr_workflow
