package runhost

// The plugin grant: the route selector `--plugins DIR` beside
// `--authorize-launch` and the fixed failure text of a plugin step
// (docs/migration/noko-plugin-steps.md sections 4 and 7.7). Pure. The targets
// are sealed by odin/stepgrant.

// Removes the pair `--plugins DIR`. If neither --claude nor --commands remains,
// exactly one --authorize-launch must remain and is removed too; otherwise it
// stays for the next parser. ok is false for a malformed or repeated pair.
// Without the pair out is rest itself.
strip_plugins :: proc(rest: []string, buf: ^[32]string) -> (out: []string, dir: string, found: bool, ok: bool) {
	at := -1
	for token, i in rest {
		if token == "--plugins" {
			if at >= 0 {return nil, "", false, false}
			at = i
		}
	}
	if at < 0 {return rest, "", false, true}
	if at + 1 >= len(rest) || len(rest) > len(buf) {return nil, "", false, false}
	dir = rest[at + 1]
	if !root_spelling_ok(dir) {return nil, "", false, false}
	other := false
	authorized := 0
	for token, i in rest {
		if i == at || i == at + 1 {continue}
		if token == "--claude" || token == "--commands" {other = true}
		if token == "--authorize-launch" {authorized += 1}
	}
	if !other && authorized != 1 {return nil, "", false, false}
	n := 0
	for token, i in rest {
		if i == at || i == at + 1 || !other && token == "--authorize-launch" {continue}
		buf[n] = token
		n += 1
	}
	return buf[:n], dir, true, true
}

@(private)
Plugin_Reason :: enum u8 {Input, Changed, Refused, Exit, Signal, Timeout, Output_Limit, Result, Result_Limit}

@(private)
plugin_reason_word :: proc "contextless" (r: Plugin_Reason) -> string {
	switch r {
	case .Input: return "input"
	case .Changed: return "changed"
	case .Refused: return "refused"
	case .Exit: return "exit"
	case .Signal: return "signal"
	case .Timeout: return "timeout"
	case .Output_Limit: return "output_limit"
	case .Result: return "result"
	case .Result_Limit: return "result_limit"
	}
	return "refused"
}

// PLUGIN/ACTION is cut here so that the longest text stays within the evidence
// bound. Plugin ids and action names need no JSON escaping.
@(private)
PLUGIN_NAME_BYTES :: 127

// The evidence of a failed plugin step: fixed words and the plugin's name,
// never its output. dst must hold 192 bytes. Returns 0 when it is too short.
@(private)
plugin_failure_text :: proc(dst: []u8, plugin, action: string, reason: Plugin_Reason, code: i32) -> int {
	name: [PLUGIN_NAME_BYTES]u8
	used := copy(name[:], plugin)
	used += copy(name[used:], "/")
	used += copy(name[used:], action)
	number: [16]u8
	digits := len(number)
	if reason == .Exit || reason == .Signal {
		value := max(i64(code), 0)
		for {
			digits -= 1
			number[digits] = '0' + u8(value % 10)
			value /= 10
			if value == 0 {break}
		}
	}
	member := ""
	#partial switch reason {
	case .Exit: member = `,"exitCode":`
	case .Signal: member = `,"signal":`
	}
	parts := [?]string {
		`{"status":"failed","plugin":"`, string(name[:used]), `","reason":"`, plugin_reason_word(reason), `"`,
		member, string(number[digits:]), "}",
	}
	n := 0
	for part in parts {
		if len(part) > len(dst) - n {return 0}
		n += copy(dst[n:], part)
	}
	return n
}

// Typed validation of the plugin selector: the rules of the command selector,
// and both may be set. The typed values are refused like argv ones.
@(private)
plugin_request_ok :: proc(req: Request) -> bool {
	if !req.plugins {return len(req.plugin_dir) == 0}
	return step_modes_ok(req) && root_spelling_ok(req.plugin_dir)
}
