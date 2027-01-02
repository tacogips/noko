package records

import "core:encoding/json"
import "core:slice"
import "core:unicode/utf8"

MAX_PATTERN :: 1024
MAX_ROWS :: 4096
MAX_SCAN_BYTES :: 8000000
MAX_TRANSITIONS :: 16000000

// Why a scan stopped before it saw every live row.
Reason :: enum u8 {
	None,
	Rows,
	Bytes,
	Transitions,
	Interrupted,
}

Query_Error :: enum u8 {
	None,
	Pattern_Too_Long,
	Unsupported_Syntax,
	Empty_Pattern,
}

// poll is called before every row and before every matcher step. A true
// result interrupts the scan. Each limit is clamped to its hard cap.
Budget :: struct {
	rows:        int,
	bytes:       int,
	transitions: int,
	poll:        proc(data: rawptr, visited: int) -> bool,
	data:        rawptr,
}

default_budget :: proc() -> Budget {
	return {rows = MAX_ROWS, bytes = MAX_SCAN_BYTES, transitions = MAX_TRANSITIONS}
}

Query_Result :: struct {
	keys:     []string, // borrowed from the store, ascending
	complete: bool, // false means some live row was not examined
	reason:   Reason,
	visited:  int,
	scanned:  int,
	steps:    int,
}

// One alternative of a pattern. Anchors are line anchors, so a multiline
// value matches at any line start or end. The text is atoms with optional
// postfixes, borrowed from the pattern. See parse_pattern in pattern.odin.
Alt :: struct {
	text:  string,
	front: bool,
	back:  bool,
}

// Stop the result at the first reason. Later reasons never replace it.
@(private)
halt :: proc(r: ^Query_Result, why: Reason) {
	if r.complete {
		r.complete, r.reason = false, why
	}
}

// Scan live rows of the scope in key order, one snapshot. Skipped rows and
// misses are charged. The scan never claims a complete miss after it stopped
// early or lost work. Values are the decoded string or compact JSON of each
// row. The returned keys are an exact allocation from allocator and borrow the
// store strings.
query :: proc(s: ^Store, scope: string, alts: []Alt, b: Budget, allocator := context.allocator) -> Query_Result {
	r := Query_Result {
		complete = true,
	}
	row_cap := clamp(b.rows, 0, MAX_ROWS)
	byte_cap := clamp(b.bytes, 0, MAX_SCAN_BYTES)
	run := Run {
		poll  = b.poll,
		data  = b.data,
		limit = clamp(b.transitions, 0, MAX_TRANSITIONS),
	}
	rows := make([dynamic]^Entry, context.temp_allocator)
	for &e in s.entries {
		if e.scope == scope && e.kind == .Ordinary && e.live {
			if _, aerr := append(&rows, &e); aerr != nil {
				halt(&r, .Interrupted)
				return r
			}
		}
	}
	slice.sort_by(rows[:], proc(a, b: ^Entry) -> bool {return a.key < b.key})
	m, built := compile(alts, allocator)
	if !built {
		halt(&r, .Interrupted)
		return r
	}
	defer release_machine(&m, allocator)
	found := make([dynamic]string, context.temp_allocator)
	for e in rows {
		if run.poll != nil && run.poll(run.data, r.visited) {
			halt(&r, .Interrupted)
			break
		}
		if r.visited >= row_cap {
			halt(&r, .Rows)
			break
		}
		// Check the length before the value is touched.
		if len(e.value) > byte_cap - r.scanned {
			halt(&r, .Bytes)
			break
		}
		r.visited += 1
		r.scanned += len(e.value)
		text := e.value
		// A string value is matched by its decoded text, anything else by compact JSON.
		if len(text) > 0 && text[0] == '"' {
			// The decoder repairs bad bytes silently. Refuse them instead.
			if !utf8.valid_string(text) {
				halt(&r, .Interrupted)
				break
			}
			v, perr := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
			str, is_str := v.(json.String)
			if perr != .None || !is_str {
				halt(&r, .Interrupted)
				break
			}
			text = string(str)
		}
		hit, stop := match_row(&m, text, &r, run)
		if stop != .None {
			halt(&r, stop)
			break
		}
		if hit {
			if _, aerr := append(&found, e.key); aerr != nil {
				halt(&r, .Interrupted)
				break
			}
		}
	}
	if len(found) > 0 {
		keys, kerr := make([]string, len(found), allocator)
		if kerr != nil {
			halt(&r, .Interrupted)
			return r
		}
		copy(keys, found[:])
		r.keys = keys
	}
	return r
}
