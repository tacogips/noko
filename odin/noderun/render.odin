package noderun

import ds "../datastep"
import fpl "../flowplan"
import "core:mem"

MAX_OUTPUT_BYTES :: 128 << 10 // a data result is up to 64 KiB

@(private)
status_name :: proc "contextless" (o: Outcome) -> string {
	switch o {
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	case .Unconfirmed:
	}
	return ""
}

@(private)
put_u64 :: proc(o: ^Out, v: u64) {
	digits_buf: [20]u8
	i := len(digits_buf)
	rest := v
	for {
		i -= 1
		digits_buf[i] = u8('0' + rest % 10)
		rest /= 10
		if rest == 0 {
			break
		}
	}
	put_text(o, string(digits_buf[i:]))
}

// Project a confirmed outcome into `dst`. `bytes` is the verified sink output
// and is read only for a completed run. A literal is always a JSON string.
// Pass, sleep and data require an object. Plugin accepts any JSON value. The result is all or nothing.
render :: proc(
	outcome: Outcome, kind: fpl.Node_Kind, id: u64, json_mode: bool, bytes: []u8,
	dst: []u8, a: mem.Allocator,
) -> (n: int, failure: Failure) {
	if outcome == .Unconfirmed {
		return 0, .Execution
	}
	doc: Doc
	defer json_destroy(&doc)
	has_object := outcome == .Completed && (kind == .Pass || kind == .Sleep || kind == .Data)
	has_json := has_object || outcome == .Completed && kind == .Plugin
	if has_json {
		if kind == .Plugin && len(bytes) > MAX_OUTPUT_BYTES {
			return 0, .Execution
		}
		// A data result nests deeper than an input may: templates embed values.
		depth := ds.MAX_VALUE_DEPTH if kind == .Data || kind == .Plugin else MAX_DEPTH
		switch json_parse(&doc, bytes, a, depth) {
		case .None:
		case .Invalid, .Limit: return 0, .Execution
		case .Out_Of_Memory: return 0, .Out_Of_Memory
		}
		if has_object && doc.nodes[0].kind != .Object {
			return 0, .Execution
		}
	}
	o := Out{buf = dst[:min(len(dst), MAX_OUTPUT_BYTES)], ok = true}
	if json_mode {
		put_text(&o, `{"output":`)
	}
	if has_json {
		put_value(&o, &doc, 0)
	} else if outcome == .Completed && kind == .Literal {
		put_string(&o, string(bytes))
	} else if outcome == .Completed {
		return 0, .Execution
	} else {
		put_text(&o, "null")
	}
	if json_mode {
		put_text(&o, `,"sessionId":"`)
		put_u64(&o, id)
		put_text(&o, `","status":"`)
		put_text(&o, status_name(outcome))
		put_text(&o, `"}`)
	}
	put_text(&o, "\n")
	if !o.ok {
		mem.zero_explicit(raw_data(dst), len(dst))
		return 0, .Execution
	}
	return o.n, .None
}
