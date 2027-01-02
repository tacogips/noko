package voice

// The route entry. The whole tail is admitted before any discovery, spawn or
// inbox access.

Platform :: enum u8 {
	Darwin,
	Linux,
	Other,
}

// Empty when capture is supported. No other platform ever probes a helper.
unavailable_reason :: proc(p: Platform) -> string {
	switch p {
	case .Darwin: return ""
	case .Linux: return "microphone capture is not available on Linux"
	case .Other: return "microphone capture is not available on this platform"
	}
	return "microphone capture is not available on this platform"
}

operation_name :: proc(op: Operation) -> string {
	return op == .Devices ? "devices" : "listen"
}

// `tail` is argv after "voice". Returns the process status after cleanup:
// 0 success, 1 unavailable or failed, 2 usage.
process_main :: proc(tail: []string) -> int {
	prepare_process()
	req, err := parse(tail)
	if err != .None {
		emit_error("noko voice: error: ")
		emit_error(parse_error_message(err))
		emit_error("\n")
		emit_error(HELP)
		return 2
	}
	if req.help {
		return emit_output(HELP) ? 0 : 1
	}
	return run_platform(req)
}
