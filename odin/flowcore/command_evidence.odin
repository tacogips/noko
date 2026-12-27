package flowcore

import "core:strings"
import "../flowgraph"

Command_Failure_Evidence :: enum u8 {Other, Nonzero_Exit, Timeout, Spawn_Failed}

// Recognize only the canonical metadata emitted by commandrun.render_report.
// Consume fields in order; stdout cannot contribute a metadata field.
command_failure_evidence :: proc(data: []u8) -> Command_Failure_Evidence {
	if !text_valid(data) {return .Other}
	rest := string(data)
	end: Command_Failure_Evidence
	switch {
	case report_prefix(&rest, `{"status":"exited","code":`):
		code, ok := report_uint(&rest)
		if !ok || code == 0 || code > 255 {return .Other}
		end = .Nonzero_Exit
	case report_prefix(&rest, `{"status":"timed_out","timeoutMs":`):
		if _, ok := report_uint(&rest); !ok {return .Other}
		end = .Timeout
	case report_prefix(&rest, `{"status":"spawn_failed","stage":"`):
		stage_ok := false
		for stage in ([5]string{`none"`, `pipe"`, `fork"`, `chdir"`, `exec"`}) {
			if report_prefix(&rest, stage) {stage_ok = true; break}
		}
		if !stage_ok || !report_prefix(&rest, `,"errno":`) {return .Other}
		_ = report_prefix(&rest, "-")
		if _, ok := report_uint(&rest); !ok {return .Other}
		end = .Spawn_Failed
	case: return .Other
	}
	if !report_prefix(&rest, `,"stdoutBytes":`) {return .Other}
	if _, valid := report_uint(&rest); !valid {return .Other}
	if !report_prefix(&rest, `,"stdoutTruncated":`) || !report_bool(&rest) {return .Other}
	if !report_prefix(&rest, `,"stdoutReplaced":`) || !report_bool(&rest) {return .Other}
	if !report_prefix(&rest, `,"stdout":`) || len(rest) < 3 || rest[0] != '"' {return .Other}
	raw := transmute([]u8)rest
	after := string_end(raw, 0)
	if after != len(raw)-1 || raw[after] != '}' || flowgraph.scan_json(data) != .None {return .Other}
	return end
}

@(private)
report_prefix :: proc(rest: ^string, prefix: string) -> bool {
	if !strings.has_prefix(rest^, prefix) {return false}
	rest^ = rest^[len(prefix):]
	return true
}

@(private)
report_uint :: proc(rest: ^string) -> (u64, bool) {
	text := rest^
	n: u64
	i := 0
	for i < len(text) && text[i] >= '0' && text[i] <= '9' {
		digit := u64(text[i] - '0')
		if n > (max(u64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
		i += 1
	}
	if i == 0 || (i > 1 && text[0] == '0') {return 0, false}
	rest^ = text[i:]
	return n, true
}

@(private)
report_bool :: proc(rest: ^string) -> bool {
	return report_prefix(rest, "true") || report_prefix(rest, "false")
}
