package noderun

import result "../flowcore/result"
import "core:mem"

Reply_Value :: enum u8 {Invalid, Absent, Text, Object}

@(private)
MAX_REPLY_VALUE_BYTES :: 6 * MAX_LITERAL_BYTES + 2

// Encode one compact JSON value with no trailing newline. Absent requires
// empty input, Text requires valid literal text, and Object requires one
// strict JSON object. src and dst are disjoint and borrowed for this call.
// On failure dst is wiped and the length is zero. On success the caller owns
// dst and wipes its full extent after using dst[:n].
encode_reply_value :: proc(kind: Reply_Value, src, dst: []u8, a: mem.Allocator) -> (int, Failure) {
	published := false
	defer if !published && len(dst) != 0 {
		mem.zero_explicit(raw_data(dst), len(dst))
	}
	if len(src) > MAX_LITERAL_BYTES {
		return 0, .Execution
	}

	o := Out{buf = dst[:min(len(dst), MAX_REPLY_VALUE_BYTES)], ok = true}
	switch kind {
	case .Invalid:
		return 0, .Execution
	case .Absent:
		if len(src) != 0 {
			return 0, .Execution
		}
		put_text(&o, "null")
	case .Text:
		if !result.text_ok(src, MAX_LITERAL_BYTES) {
			return 0, .Execution
		}
		put_string(&o, string(src))
	case .Object:
		if failure := put_reply_object(&o, src, a); failure != .None {
			return 0, failure
		}
	}
	if !o.ok || o.n == 0 {
		return 0, .Execution
	}
	published = true
	return o.n, .None
}

@(private)
put_reply_object :: proc(o: ^Out, src: []u8, a: mem.Allocator) -> Failure {
	doc: Doc
	defer json_destroy(&doc)
	switch json_parse(&doc, src, a) {
	case .None:
	case .Invalid, .Limit: return .Execution
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	if doc.nodes[0].kind != .Object {
		return .Execution
	}
	put_value(o, &doc, 0)
	return .None
}
