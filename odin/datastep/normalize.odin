package datastep

import "core:mem"

// The compact, key-sorted form of one JSON text, or of text as a JSON string.
// It uses the strict parser of the data steps, so duplicate keys and lone
// surrogates are refused and number spellings are kept.
//
// n is 0 unless reason is None. A form longer than out is Limit. Every
// allocation is released before the return.
normalize :: proc(text: string, input_as: Input_As, out: []u8, a: mem.Allocator, stop: Stop = {}) -> (n: int, reason: Reason) {
	w: Work
	work_begin(&w, a, stop, default_limits())
	defer work_end(&w)
	if stopped(&w) {return 0, .Cancelled}
	v: ^Value
	switch input_as {
	case .Text:
		if len(text) > w.limits.value_bytes {return 0, .Limit}
		if !valid_utf8(text) {return 0, .Input}
		s, r := mk_string(&w, text)
		if r != .None {return 0, r}
		v = s
	case .Json:
		parsed, r := parse_json(&w, text)
		if r != .None {return 0, r}
		v = parsed
	}
	if stopped(&w) {return 0, .Cancelled}
	if v.size > w.limits.value_bytes || v.height > MAX_VALUE_DEPTH {return 0, .Limit}
	written, fits := write_value(v, out)
	if !fits {return 0, .Limit}
	return written, .None
}
