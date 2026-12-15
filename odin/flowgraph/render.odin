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

// The whole pure pipeline over one snapshot (phases 2 to 4 and the analysis).
// `out` is the one output allocation from `a`; the result line is `out[:n]`
// and the caller releases `out` itself, exactly once. On failure `out` is nil.
// Every other allocation is released before return.
inspect_bytes :: proc(data: []u8, a: mem.Allocator) -> (out: []u8, n: int, code: Code) {
	if len(data) > MAX_INPUT_BYTES { return nil, 0, .Limit }
	if c := scan_json(data); c != .None { return nil, 0, c }

	ws, werr := new(Workspace, a)
	if werr != nil { return nil, 0, .Out_Of_Memory }
	defer free(ws, a)
	arena, aerr := make([]u8, len(data), a)
	if aerr != nil { return nil, 0, .Out_Of_Memory }
	defer delete(arena, a)
	buf, berr := make([]u8, MAX_OUTPUT_BYTES, a)
	if berr != nil { return nil, 0, .Out_Of_Memory }

	pr := Projector{d = data, arena = arena, ws = ws}
	if c := project_root(&pr); c != .None {
		delete(buf, a)
		return nil, 0, c
	}
	entry, c := check_graph(&pr)
	if c != .None {
		delete(buf, a)
		return nil, 0, c
	}

	an, anerr := new(Analyzer, a)
	if anerr != nil {
		delete(buf, a)
		return nil, 0, .Out_Of_Memory
	}
	defer free(an, a)
	analyzer_init(an)
	if !analyzer_load(an, ws.n_steps, entry, ws.edges[:ws.n_trans]) {
		delete(buf, a)
		return nil, 0, .Limit // unreachable: the caps are checked above
	}
	for analyzer_pivot(an) {}
	unreachable, cyclic: [MAX_STEPS]int
	nu, nc := analyzer_report(an, unreachable[:], cyclic[:])

	len_out, ok := render_line(buf, &pr, entry, unreachable[:nu], cyclic[:nc])
	if !ok {
		delete(buf, a)
		return nil, 0, .Limit // unreachable: 33,604 < 36,864
	}
	return buf, len_out, .None
}
