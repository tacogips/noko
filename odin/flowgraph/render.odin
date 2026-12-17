package flowgraph

import "core:mem"

// Output rendering and the pure inspect pipeline.

// Bounded writer. A write past the end sets `over` and stores nothing more.
@(private)
Writer :: struct {
	buf:  []u8,
	n:    int,
	over: bool,
}

@(private)
put :: proc "contextless" (w: ^Writer, s: []u8) {
	if w.over || w.n + len(s) > len(w.buf) {
		w.over = true
		return
	}
	copy(w.buf[w.n:], s)
	w.n += len(s)
}

@(private)
put_str :: proc "contextless" (w: ^Writer, s: string) {
	put(w, transmute([]u8)s)
}

@(private)
put_uint :: proc "contextless" (w: ^Writer, v: int) {
	tmp: [20]u8
	i := len(tmp)
	v := v
	for {
		i -= 1
		tmp[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 { break }
	}
	put(w, tmp[i:])
}

// ["a","b"] over indices into the step list. Valid IDs need no escaping.
@(private)
put_list :: proc(w: ^Writer, pr: ^Projector, idx: []int) {
	put_str(w, "[")
	for i, k in idx {
		if k > 0 { put_str(w, ",") }
		put_str(w, "\"")
		put(w, span_bytes(pr, pr.ws.steps[i].id))
		put_str(w, "\"")
	}
	put_str(w, "]")
}

// The result line: fixed key order, one compact object plus LF.
@(private)
render_line :: proc(out: []u8, pr: ^Projector, entry: int, unreachable, cyclic: []int) -> (n: int, ok: bool) {
	w := Writer{buf = out}
	put_str(&w, "{\"entry\":\"")
	put(&w, span_bytes(pr, pr.ws.steps[entry].id))
	put_str(&w, "\",\"steps\":")
	put_uint(&w, pr.ws.n_steps)
	put_str(&w, ",\"transitions\":")
	put_uint(&w, pr.ws.n_trans)
	put_str(&w, ",\"unreachable\":")
	put_list(&w, pr, unreachable)
	put_str(&w, ",\"cyclic\":")
	put_list(&w, pr, cyclic)
	put_str(&w, "}\n")
	return w.n, !w.over
}

// The whole pure pipeline over one snapshot. Versioned input is admitted
// once and rendered as the strict numeric summary; unversioned input
// keeps the legacy preview line. `out` is the one output allocation
// from `a`; the result line is `out[:n]` and the caller releases `out`
// itself, exactly once. On failure `out` is nil.
inspect_bytes :: proc(data: []u8, a: mem.Allocator) -> (out: []u8, n: int, code: Code) {
	if len(data) > MAX_INPUT_BYTES { return nil, 0, .Limit }
	buf, berr := make([]u8, MAX_OUTPUT_BYTES, a)
	if berr != nil { return nil, 0, .Out_Of_Memory }
	res: Read_Result
	res.preview_buf = buf
	detail: Detail
	code = read_view(data, .Plain, false, &res, &detail, a)
	if code != .None {
		delete(buf, a)
		return nil, 0, code
	}
	if res.executable {
		len_out, ok := render_summary(&res, buf, true)
		if !ok {
			delete(buf, a)
			return nil, 0, .Internal
		}
		return buf, len_out, .None
	}
	return buf, res.preview_n, .None
}
