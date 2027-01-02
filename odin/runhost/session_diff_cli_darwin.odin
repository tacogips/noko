#+build darwin
package runhost

import fr "../flowrun"
import sd "../sessiondiff"
import "base:runtime"

// `noko session diff LEFT RIGHT --store ROOT [--output json]`. Exit 2 for
// usage, 0 for any confirmed comparison (equal or different) and 1 for every
// other failure. Failures print one fixed line on stderr and nothing on
// stdout. All values are static labels or decimal numbers. No hash, source,
// step text, path, credential or payload is ever printed.

@(private)
DIFF_ENTRY_BYTES :: 640
@(private)
DIFF_HEAD_BYTES :: 2048

@(private)
diff_bool :: proc(b: ^Builder, v: bool) {
	bput(b, "true" if v else "false")
}

@(private)
diff_json_side :: proc(b: ^Builder, s: sd.Side) {
	bput(b, "{\"sessionId\":\"")
	bput_u64(b, s.run_id)
	bput(b, "\",\"revision\":\"")
	bput_u64(b, s.revision)
	bput(b, "\",\"terminal\":\"")
	bput(b, cause_name(s.cause))
	bput(b, "\",\"rows\":")
	bput_u64(b, u64(s.rows))
	bput(b, "}")
}

@(private)
diff_json_count :: proc(b: ^Builder, compatible: bool, v: u32) {
	if !compatible {
		bput(b, "null")
		return
	}
	bput_u64(b, u64(v))
}

@(private)
diff_json_entry :: proc(b: ^Builder, e: sd.Entry) {
	bput(b, "{\"kind\":\"")
	bput(b, sd.kind_name(e.kind))
	bput(b, "\",\"step\":")
	bput_u64(b, u64(e.step))
	bput(b, ",\"wave\":")
	bput_u64(b, u64(e.wave))
	bput(b, ",\"item\":")
	bput_u64(b, u64(e.item))
	bput(b, ",\"occurrence\":")
	bput_u64(b, u64(e.occurrence))
	bput(b, ",\"left\":\"")
	bput(b, sd.state_name(e.left))
	bput(b, "\",\"right\":\"")
	bput(b, sd.state_name(e.right))
	bput(b, "\",\"leftFailure\":\"")
	bput(b, cause_name(e.left_failure))
	bput(b, "\",\"rightFailure\":\"")
	bput(b, cause_name(e.right_failure))
	bput(b, "\",\"leftAttempt\":\"")
	bput_u64(b, e.left_attempt)
	bput(b, "\",\"rightAttempt\":\"")
	bput_u64(b, e.right_attempt)
	bput(b, "\",\"leftIssuances\":")
	bput_u64(b, u64(e.left_issuances))
	bput(b, ",\"rightIssuances\":")
	bput_u64(b, u64(e.right_issuances))
	bput(b, ",\"resultChanged\":")
	diff_bool(b, e.result_changed)
	bput(b, "}")
}

@(private)
diff_text_side :: proc(b: ^Builder, label: string, s: sd.Side) {
	bput(b, label)
	bput(b, ": session ")
	bput_u64(b, s.run_id)
	bput(b, " revision ")
	bput_u64(b, s.revision)
	bput(b, " terminal ")
	bput(b, cause_name(s.cause))
	bput(b, " rows ")
	bput_u64(b, u64(s.rows))
	bput(b, "\n")
}

@(private)
diff_text_count :: proc(b: ^Builder, label: string, compatible: bool, v: u32) {
	bput(b, label)
	bput(b, ": ")
	if compatible {bput_u64(b, u64(v))} else {bput(b, "n/a")}
	bput(b, "\n")
}

@(private)
diff_text_entry :: proc(b: ^Builder, e: sd.Entry) {
	bput(b, "entry: ")
	bput(b, sd.kind_name(e.kind))
	bput(b, " step ")
	bput_u64(b, u64(e.step))
	bput(b, " wave ")
	bput_u64(b, u64(e.wave))
	bput(b, " item ")
	bput_u64(b, u64(e.item))
	bput(b, " occurrence ")
	bput_u64(b, u64(e.occurrence))
	bput(b, " left ")
	bput(b, sd.state_name(e.left))
	bput(b, " right ")
	bput(b, sd.state_name(e.right))
	bput(b, " failure ")
	bput(b, cause_name(e.left_failure))
	bput(b, " ")
	bput(b, cause_name(e.right_failure))
	bput(b, " attempt ")
	bput_u64(b, e.left_attempt)
	bput(b, " ")
	bput_u64(b, e.right_attempt)
	bput(b, " issuances ")
	bput_u64(b, u64(e.left_issuances))
	bput(b, " ")
	bput_u64(b, u64(e.right_issuances))
	bput(b, " result ")
	bput(b, "changed" if e.result_changed else "same")
	bput(b, "\n")
}

// Render the whole report into checked memory. Every entry is included. The
// buffer is sized from the entry count, and a short buffer fails the render.
@(private)
diff_render :: proc(r: ^sd.Report, format: Diff_Format, allocator: runtime.Allocator) -> (text: []u8, ok: bool) {
	size := DIFF_HEAD_BYTES + len(r.entries) * DIFF_ENTRY_BYTES
	buffer, err := make([]u8, size, allocator)
	if err != nil {return nil, false}
	b := Builder{buf = buffer, ok = true}
	if format == .Json {
		bput(&b, "{\"diff\":{\"left\":")
		diff_json_side(&b, r.left)
		bput(&b, ",\"right\":")
		diff_json_side(&b, r.right)
		bput(&b, ",\"compatible\":")
		diff_bool(&b, r.compatible)
		bput(&b, ",\"equal\":")
		diff_bool(&b, r.equal)
		bput(&b, ",\"definitionChanged\":")
		diff_bool(&b, r.definition_changed)
		bput(&b, ",\"policyChanged\":")
		diff_bool(&b, r.policy_changed)
		bput(&b, ",\"terminalChanged\":")
		diff_bool(&b, r.terminal_changed)
		bput(&b, ",\"added\":")
		diff_json_count(&b, r.compatible, r.added)
		bput(&b, ",\"removed\":")
		diff_json_count(&b, r.compatible, r.removed)
		bput(&b, ",\"changed\":")
		diff_json_count(&b, r.compatible, r.changed)
		bput(&b, ",\"unchanged\":")
		diff_json_count(&b, r.compatible, r.unchanged)
		bput(&b, ",\"entries\":[")
		for e, i in r.entries {
			if i > 0 {bput(&b, ",")}
			diff_json_entry(&b, e)
		}
		bput(&b, "]}}\n")
	} else {
		diff_text_side(&b, "left", r.left)
		diff_text_side(&b, "right", r.right)
		bput(&b, "compatible: ")
		diff_bool(&b, r.compatible)
		bput(&b, "\nequal: ")
		diff_bool(&b, r.equal)
		bput(&b, "\ndefinitionChanged: ")
		diff_bool(&b, r.definition_changed)
		bput(&b, "\npolicyChanged: ")
		diff_bool(&b, r.policy_changed)
		bput(&b, "\nterminalChanged: ")
		diff_bool(&b, r.terminal_changed)
		bput(&b, "\n")
		diff_text_count(&b, "added", r.compatible, r.added)
		diff_text_count(&b, "removed", r.compatible, r.removed)
		diff_text_count(&b, "changed", r.compatible, r.changed)
		diff_text_count(&b, "unchanged", r.compatible, r.unchanged)
		for e in r.entries {diff_text_entry(&b, e)}
	}
	if !b.ok {
		delete(buffer, allocator)
		return nil, false
	}
	// The unused tail is released by keeping the exact slice and owning its base.
	return buffer[:b.n], true
}

// Parse before any IO. Returns the two IDs and the format.
@(private)
diff_parse :: proc(args: []string) -> (left, right: u64, format: Diff_Format, ok: bool) {
	if len(args) != 5 && len(args) != 7 {return}
	if args[0] != "diff" || args[3] != "--store" || !root_spelling_ok(args[4]) {return}
	l, l_ok := canonical_run_id(args[1])
	r, r_ok := canonical_run_id(args[2])
	if !l_ok || !r_ok {return}
	format = .Text
	if len(args) == 7 {
		if args[5] != "--output" || args[6] != "json" {return}
		format = .Json
	}
	return l, r, format, true
}

// args[0] is "diff". The caller dispatches only that exact word.
session_diff_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	left, right, format, valid := diff_parse(args)
	if !valid {
		_ = fr.native_write(.Err, "noko session: error: usage\n")
		return 2
	}
	allocator := runtime.default_allocator()
	owner, reason := session_diff_confirmed(args[4], left, right, allocator, format)
	if reason != .None {
		_ = fr.native_write(.Err, "noko session: error: confirmed comparison unavailable\n")
		return 1
	}
	text := owner.text
	// The shared lock is already released. Only the immutable bytes remain.
	wrote := fr.native_write(.Out, string(text))
	session_diff_release(&owner)
	if !wrote {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}
