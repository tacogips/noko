package main

import "core:fmt"
import q "../../agentquota"
import qc "../../quotacli"
import qq "../../quotaquery"

SUBSCRIPTION_SAMPLE_LIMIT :: 4096
SUBSCRIPTION_VALUE_LIMIT :: 8192

View :: qq.View

// A shared, by-value projection for CLI and GraphQL. The query constructor
// checks every numeric domain, freshness, and the derived headroom.
view :: proc(result: qq.Result) -> (View, bool) {
	return qq.view(result)
}

// project returns a compact JSON value without LF, borrowing storage until
// reuse. The caller's buffer is untouched if validation or staging fails.
project :: proc(value: View, storage: []u8) -> ([]u8, bool) {
	checked, valid := view(qq.Result{code = .Ok, snapshot = value.snapshot, headroom = value.headroom})
	if !valid || checked != value {return nil, false}

	sample_storage: [SUBSCRIPTION_SAMPLE_LIMIT]u8
	sample, rendered := qc.render(sample_storage[:], value.snapshot)
	if !rendered || len(sample) == 0 || sample[len(sample) - 1] != '\n' {return nil, false}

	header_storage: [80]u8
	header := fmt.bprintf(header_storage[:], "{{\"vendor\":\"%s\",\"status\":\"%s\",\"sample\":", value.vendor, value.status)
	headroom_storage: [176]u8
	headroom := "null"
	if value.headroom.present {
		h := value.headroom
		reset_storage: [20]u8
		reset := "null"
		if h.reset_ms.present {reset = fmt.bprintf(reset_storage[:], "%d", h.reset_ms.value)}
		headroom = fmt.bprintf(headroom_storage[:],
			"{{\"remaining_numerator\":%d,\"remaining_denominator\":%d,\"rate_limited\":%s,\"reset_ms\":%s}}",
			h.remaining_numerator, h.remaining_denominator, "true" if h.rate_limited else "false", reset)
	}

	parts := [?]string{header, string(sample[:len(sample) - 1]), ",\"headroom\":", headroom, "}"}
	size := 0
	for part in parts {size += len(part)}
	if size > min(len(storage), SUBSCRIPTION_VALUE_LIMIT) {return nil, false}
	offset := 0
	for part in parts {offset += copy(storage[offset:], part)}
	return storage[:size], true
}

// Shared closed domain diagnostics, including binding for Invalid.
subscription_failure :: qc.code_name

// Uncertain child cleanup takes precedence on the command surface.

subscription_result_code :: proc(result: qq.Result) -> q.Code {
	if subscription_cleanup_failed(result.cleanup) {return .Cleanup_Failed}
	return result.code
}

subscription_cleanup_failed :: proc(cleanup: q.Cleanup) -> bool {
	return cleanup.lost || cleanup.overrun || cleanup.reap_failed
}
