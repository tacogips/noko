package webactions

// Bounded response bytes. No body, path, diagnostic or foreign state is echoed:
// the only request value returned is a validated public identity.

REPLY_BYTES :: 384

@(private)
phase_names := [Phase]string {
	.Absent     = "absent",
	.Stopped    = "stopped",
	.Open       = "open",
	.Running    = "running",
	.Cancelling = "cancelling",
	.Frozen     = "frozen",
}

// HTTP status and stable error code. An empty code is a success.
status_of :: proc "contextless" (outcome: Outcome) -> (status: int, code: string) {
	switch outcome {
	case .Created: return 201, ""
	case .Admitted, .Applied, .Unchanged: return 200, ""
	case .Accepted: return 202, ""
	case .Forbidden: return 403, "writes_disabled"
	case .Unknown: return 404, "unknown_instance"
	case .Unknown_Execution: return 404, "unknown_execution"
	case .Stale: return 409, "stale_generation"
	case .Closed: return 409, "instance_stopped"
	case .Busy: return 409, "instance_busy"
	case .Not_Running: return 409, "not_running"
	case .Exhausted: return 503, "generation_exhausted"
	case .Frozen: return 500, "instance_frozen"
	case .Unavailable: return 503, "unavailable"
	}
	return 500, "internal"
}

@(private)
Writer :: struct {
	out: []u8,
	n:   int,
}

@(private)
put_text :: proc "contextless" (w: ^Writer, s: string) {
	for i in 0 ..< len(s) {
		if w.n >= len(w.out) {return}
		w.out[w.n] = s[i]
		w.n += 1
	}
}

@(private)
put_number :: proc "contextless" (w: ^Writer, value: u64) {
	digits: [20]u8
	i := len(digits)
	v := value
	for {
		i -= 1
		digits[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 {break}
	}
	put_text(w, string(digits[i:]))
}

error_body :: proc "contextless" (out: []u8, code: string) -> string {
	w := Writer{out = out}
	put_text(&w, `{"error":"`)
	put_text(&w, code)
	put_text(&w, `"}`)
	return string(out[:w.n])
}

// out must hold REPLY_BYTES. identity is a validated public name.
render :: proc "contextless" (out: []u8, identity: string, receipt: Receipt) -> (status: int, body: string) {
	code: string
	status, code = status_of(receipt.outcome)
	if code != "" {return status, error_body(out, code)}
	w := Writer{out = out}
	put_text(&w, `{"identity":"`)
	put_text(&w, identity)
	put_text(&w, `","generation":"`)
	put_number(&w, receipt.generation)
	put_text(&w, `","state":"`)
	put_text(&w, phase_names[receipt.phase])
	if receipt.session != 0 {
		put_text(&w, `","sessionId":"`)
		put_number(&w, receipt.session)
	}
	put_text(&w, `"}`)
	return status, string(out[:w.n])
}
