// Package datastep evaluates pure JSON operations of a data step
// (docs/migration/noko-data-steps.md sections 5 to 7). It reads no file, clock
// or thread: bytes in, bytes and a fixed reason word out.
package datastep

Op :: enum u8 {Compose, Transform, Select, Batch, Gather, Record_Manifest, Utterance_Match, Progress_Tracker, Time_Signal}
Input_As :: enum u8 {Json, Text}
// None is success. Every other value is shown to the user as a fixed word.
Reason :: enum u8 {
	None, Config, Input, Template, Pointer, Missing, Shape, Identity, Receipt,
	Join, Schema, Limit, Cancelled, Out_Of_Memory,
}

MAX_CONFIG_BYTES    :: 262_144
MAX_VALUE_BYTES     :: 8_000_000
MAX_TRANSFORM_BYTES :: 8 * 1024 * 1024
MAX_JOIN_BYTES      :: 16_000_000
MAX_ROWS            :: 10_000
MAX_NODES           :: 1_000_000  // JSON values created by one evaluation
MAX_WORK            :: 50_000_000 // ticks of one evaluation
MAX_PARSE_DEPTH     :: 64         // nesting of one parsed text
MAX_VALUE_DEPTH     :: 128        // nesting after templates were rendered

// nil check: the evaluation never stops early.
Stop :: struct {
	ctx:   rawptr,
	check: proc(ctx: rawptr) -> bool,
}

// What the runner recorded about the fan-out that a gather joins. source is the
// stored result text of the step that fans out; items are its fan-out item texts.
Join_Source :: struct {
	group, source: string,
	items:         []string,
}

Request :: struct {
	op:       Op,
	config:   string,
	input:    string, // for Gather the engine's join text: an array of strings
	input_as: Input_As,
	join:     Maybe(Join_Source), // required for Gather, refused otherwise
	stop:     Stop,
}

// Budgets of one evaluation. Production uses default_limits; tests shrink them.
@(private)
Limits :: struct {
	work, nodes, value_bytes, transform_bytes, join_bytes: int,
}

@(private)
default_limits :: proc "contextless" () -> Limits {
	return {MAX_WORK, MAX_NODES, MAX_VALUE_BYTES, MAX_TRANSFORM_BYTES, MAX_JOIN_BYTES}
}

op_id :: proc "contextless" (op: Op) -> string {
	switch op {
	case .Compose:   return "noko/json-compose"
	case .Transform: return "noko/json-transform"
	case .Select:    return "noko/array-select"
	case .Batch:     return "noko/array-batch"
	case .Gather:    return "noko/array-gather"
	case .Record_Manifest: return "noko/record-manifest"
	case .Utterance_Match: return "noko/utterance-match"
	case .Progress_Tracker: return "noko/progress-tracker"
	case .Time_Signal: return "noko/time-signal"
	}
	return ""
}

op_of :: proc "contextless" (id: string) -> (Op, bool) {
	for op in Op {
		if op_id(op) == id {return op, true}
	}
	return .Compose, false
}

reason_name :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None:          return "none"
	case .Config:        return "config"
	case .Input:         return "input"
	case .Template:      return "template"
	case .Pointer:       return "pointer"
	case .Missing:       return "missing"
	case .Shape:         return "shape"
	case .Identity:      return "identity"
	case .Receipt:       return "receipt"
	case .Join:          return "join"
	case .Schema:        return "schema"
	case .Limit:         return "limit"
	case .Cancelled:     return "cancelled"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "config"
}

// The failure evidence of a data step: fixed words only, never user data.
// dst must hold 192 bytes. Returns 0 when it is too short.
render_failure :: proc(dst: []u8, op: Op, r: Reason) -> int {
	parts := [?]string{`{"status":"failed","op":"`, op_id(op), `","reason":"`, reason_name(r), `"}`}
	n := 0
	for part in parts {
		if len(part) > len(dst)-n {return 0}
		n += copy(dst[n:], part)
	}
	return n
}
