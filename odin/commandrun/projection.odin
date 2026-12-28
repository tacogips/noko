package commandrun

import "core:mem"
import sp "../stdoutprojection"

@(private)
INVALID_SUMMARY : string : `{"status":"invalid_summary","stdout":""}`

@(private)
invalid_summary :: proc(dst: []u8) -> (int, bool, bool) {
	if len(dst) < len(INVALID_SUMMARY) {return 0, true, false}
	return copy(dst, INVALID_SUMMARY), true, true
}

// Settles a private capture. The caller owns its lifetime and cleanup.
// Projection checks original bytes before masking. Legacy forms keep their
// existing byte-mask behavior.
settle_result :: proc(dst: []u8, form: Form, accept: bool, end: End, capture: ^Capture,
	schema: string, hidden: []string, a: mem.Allocator,
) -> (int, bool, bool) {
	if schema == "" {
		mask_secrets(capture, hidden)
		return render_result(dst, form, accept, end, capture)
	}
	if form != .Stdout || accept || capture.n < 0 || capture.n > len(capture.data) {return 0, false, false}
	if end.kind != .Exited || end.code != 0 {
		mask_secrets(capture, hidden)
		report: [RESULT_BYTES]u8
		defer mem.zero_explicit(&report, size_of(report))
		n, ok := render_report_text(report[:], end, capture, false)
		if !ok || n > len(dst) {return 0, true, false}
		return copy(dst, report[:n]), true, true
	}
	if capture.n > KEEP_BYTES || u64(capture.n) != capture.total {return invalid_summary(dst)}
	text := string(capture.data[:capture.n])
	if len(text) > RESULT_BYTES && text[len(text)-1] != '\n' {return invalid_summary(dst)}
	n, status := sp.project(dst, schema, text, hidden, a)
	switch status {
	case .Success: return n, false, true
	case .Invalid, .Too_Large: return invalid_summary(dst)
	case .Resource: return 0, false, false
	}
	return 0, false, false
}
