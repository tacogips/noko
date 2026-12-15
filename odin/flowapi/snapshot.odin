package flowapi

// Building the immutable view (design.md "Building the immutable view").
//
// `build_snapshot` takes one captured byte slice and never touches a file. It
// calls flowgraph.inspect_bytes first and stops on any failure. A bounded
// structural cursor then recovers the associations that the public inspect
// line omits: node per step and the endpoints of each transition. The cursor
// decodes JSON escapes in keys and IDs, skips opaque subtrees without
// retaining them, checks capacity before every append, and only follows the
// exact structural levels of flowgraph/project.odin. The resolved graph is
// run through the public analyzer and its canonical line is compared byte for
// byte with the inspect result, so a summary drift cannot publish.
//
// Only fixed-capacity numeric rows survive in the Snapshot. All decoded IDs,
// spans, the analyzer, the inspect output and the comparison buffer are freed
// before return. No string from the input is retained.

import "core:mem"
import fg "../flowgraph"

DIAG_MAX :: 2 * fg.MAX_STEPS

Diag_Code :: enum u8 {
	Unreachable,
	Cyclic,
}

Snapshot :: struct {
	node_count: int,
	step_count: int,
	edge_count: int,
	diag_count: int,
	entry:      int,
	node_steps: [fg.MAX_NODES]int, // steps that reference each node
	step_node:  [fg.MAX_STEPS]int,
	edge_from:  [fg.MAX_TRANSITIONS]int,
	edge_to:    [fg.MAX_TRANSITIONS]int,
	diag_code:  [DIAG_MAX]Diag_Code,
	diag_step:  [DIAG_MAX]int,
}

Build_Error :: enum u8 {
	None,
	Out_Of_Memory,
	Rejected, // flowgraph.inspect_bytes refused the bytes; see the returned code
	Mismatch, // the cursor and the public inspection disagree
}

@(private)
Span :: struct {
	off, len: int,
}

@(private)
Work :: struct {
	nodes:     [fg.MAX_NODES]Span,
	n_nodes:   int,
	step_id:   [fg.MAX_STEPS]Span,
	step_ref:  [fg.MAX_STEPS]Span,
	n_steps:   int,
	has_steps: bool,
	tr_from:   [fg.MAX_TRANSITIONS]Span,
	tr_to:     [fg.MAX_TRANSITIONS]Span,
	n_trans:   int,
	entry:     Span,
	has_entry: bool,
}

@(private)
Cur :: struct {
	d:     []u8,
	arena: []u8,
	ap:    int,
	w:     ^Work,
}

// ---------------------------------------------------------------------------
// Byte helpers for input that flowgraph.inspect_bytes already accepted. Every
// index is still bounds checked by the language; a surprise fails closed.
// ---------------------------------------------------------------------------

@(private)
is_ws :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private)
skip_ws :: proc "contextless" (d: []u8, i: int) -> int {
	i := i
	for i < len(d) && is_ws(d[i]) {
		i += 1
	}
	return i
}

@(private)
hex_val :: proc "contextless" (c: u8) -> u32 {
	switch {
	case c >= '0' && c <= '9': return u32(c - '0')
	case c >= 'a' && c <= 'f': return u32(c - 'a') + 10
	case c >= 'A' && c <= 'F': return u32(c - 'A') + 10
	}
	return 0
}

@(private)
hex4 :: proc "contextless" (d: []u8, i: int) -> u32 {
	v: u32
	for k in 0 ..< 4 {
		v = v << 4 | hex_val(d[i + k])
	}
	return v
}

// d[p] is the opening quote. Returns the index after the closing quote.
@(private)
skip_string :: proc "contextless" (d: []u8, p: int) -> int {
	i := p + 1
	for i < len(d) {
		switch d[i] {
		case '"':  return i + 1
		case '\\': i += 2
		case:      i += 1
		}
	}
	return i
}

@(private)
skip_value :: proc "contextless" (d: []u8, p: int) -> int {
	i := p
	n := len(d)
	if p >= n { return p }
	switch d[p] {
	case '"':
		return skip_string(d, p)
	case '{', '[':
		depth := 0
		for i < n {
			switch d[i] {
			case '"':
				i = skip_string(d, i)
				continue
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
				if depth == 0 { return i + 1 }
			}
			i += 1
		}
		return i
	}
	for i < n {
		switch d[i] {
		case ',', '}', ']', ' ', '\t', '\n', '\r':
			return i
		}
		i += 1
	}
	return i
}

// Decode the string at d[p] into out. Bytes beyond len(out) are counted but
// not stored. Returns the index after the closing quote, the decoded length
// and whether it overflowed.
@(private)
decode_string :: proc "contextless" (d: []u8, p: int, out: []u8) -> (end, n: int, over: bool) {
	put :: proc "contextless" (out: []u8, n: ^int, b: u8) {
		if n^ < len(out) { out[n^] = b }
		n^ += 1
	}
	i := p + 1
	for i < len(d) && d[i] != '"' {
		c := d[i]
		if c != '\\' {
			put(out, &n, c)
			i += 1
			continue
		}
		e := d[i + 1]
		i += 2
		switch e {
		case 'b': put(out, &n, 8)
		case 'f': put(out, &n, 12)
		case 'n': put(out, &n, 10)
		case 'r': put(out, &n, 13)
		case 't': put(out, &n, 9)
		case 'u':
			v := hex4(d, i)
			i += 4
			if v >= 0xD800 && v <= 0xDBFF {
				lo := hex4(d, i + 2)
				i += 6
				v = 0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00)
			}
			switch {
			case v < 0x80:
				put(out, &n, u8(v))
			case v < 0x800:
				put(out, &n, u8(0xC0 | v >> 6))
				put(out, &n, u8(0x80 | v & 0x3F))
			case v < 0x10000:
				put(out, &n, u8(0xE0 | v >> 12))
				put(out, &n, u8(0x80 | (v >> 6) & 0x3F))
				put(out, &n, u8(0x80 | v & 0x3F))
			case:
				put(out, &n, u8(0xF0 | v >> 18))
				put(out, &n, u8(0x80 | (v >> 12) & 0x3F))
				put(out, &n, u8(0x80 | (v >> 6) & 0x3F))
				put(out, &n, u8(0x80 | v & 0x3F))
			}
		case:
			put(out, &n, e) // " \ /
		}
	}
	return i + 1, n, n > len(out)
}

// A decoded member name. Only names of up to 11 bytes can be recognized.
@(private)
Key :: struct {
	b:    [11]u8,
	n:    int,
	over: bool,
}

@(private)
key_is :: proc "contextless" (k: ^Key, s: string) -> bool {
	return !k.over && string(k.b[:k.n]) == s
}

// d[p] is the opening quote of a member name. Returns the key and the index of
// the member value (after the colon and whitespace).
@(private)
read_member :: proc "contextless" (d: []u8, p: int) -> (k: Key, vp: int) {
	end, n, over := decode_string(d, p, k.b[:])
	k.n, k.over = n, over
	vp = skip_ws(d, end)
	vp = skip_ws(d, vp + 1) // the colon
	return
}

// After a member value: the index of the next key with done = false, or the
// index after the closing brace with done = true.
@(private)
next_member :: proc "contextless" (d: []u8, p: int) -> (int, bool) {
	i := skip_ws(d, p)
	if i < len(d) && d[i] == ',' { return skip_ws(d, i + 1), false }
	return i + 1, true
}

// d[p] is '{'. Returns the index of the first key, or the index after '}' with
// empty = true.
@(private)
open_object :: proc "contextless" (d: []u8, p: int) -> (int, bool) {
	i := skip_ws(d, p + 1)
	if i < len(d) && d[i] == '}' { return i + 1, true }
	return i, false
}

@(private)
mark :: proc "contextless" (seen: ^u8, bit: u8) -> bool {
	if seen^ & bit != 0 { return false }
	seen^ |= bit
	return true
}

// ---------------------------------------------------------------------------
// The structural cursor
// ---------------------------------------------------------------------------

// Decode the string at c.d[p] into the arena.
@(private)
take_string :: proc(c: ^Cur, p: int) -> (s: Span, end: int, e: Build_Error) {
	if p >= len(c.d) || c.d[p] != '"' { return {}, p, .Mismatch }
	end2, n, over := decode_string(c.d, p, c.arena[c.ap:])
	if over { return {}, p, .Mismatch } // a decoded string never exceeds its encoding
	s = Span{c.ap, n}
	c.ap += n
	return s, end2, .None
}

@(private)
Arr :: enum u8 {
	Nodes,
	Steps,
	Transitions,
}

@(private)
cursor_root :: proc(c: ^Cur) -> Build_Error {
	d := c.d
	p := skip_ws(d, 0)
	if p >= len(d) || d[p] != '{' { return .Mismatch }
	NODES, STEPS, TRANS, ENTRY :: u8(1), u8(2), u8(4), u8(8)
	seen: u8
	e: Build_Error
	empty: bool
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "nodes"):
			if !mark(&seen, NODES) { return .Mismatch }
			p, e = cursor_array(c, vp, .Nodes)
		case key_is(&k, "steps"):
			if !mark(&seen, STEPS) { return .Mismatch }
			c.w.has_steps = true
			p, e = cursor_array(c, vp, .Steps)
		case key_is(&k, "transitions"):
			if !mark(&seen, TRANS) { return .Mismatch }
			p, e = cursor_array(c, vp, .Transitions)
		case key_is(&k, "entryStepId"):
			if !mark(&seen, ENTRY) { return .Mismatch }
			c.w.entry, p, e = take_string(c, vp)
			c.w.has_entry = true
		case:
			p = skip_value(d, vp)
		}
		if e != .None { return e }
		p, empty = next_member(d, p)
	}
	if seen & NODES == 0 { return .Mismatch }
	return .None
}

@(private)
cursor_array :: proc(c: ^Cur, p: int, kind: Arr) -> (int, Build_Error) {
	d := c.d
	w := c.w
	if p >= len(d) || d[p] != '[' { return p, .Mismatch }
	p := p
	p = skip_ws(d, p + 1)
	if p < len(d) && d[p] == ']' { return p + 1, .None }
	for {
		switch kind {
		case .Nodes:       if w.n_nodes == fg.MAX_NODES { return p, .Mismatch }
		case .Steps:       if w.n_steps == fg.MAX_STEPS { return p, .Mismatch }
		case .Transitions: if w.n_trans == fg.MAX_TRANSITIONS { return p, .Mismatch }
		}
		if p >= len(d) || d[p] != '{' { return p, .Mismatch }
		e: Build_Error
		switch kind {
		case .Nodes:       p, e = cursor_node(c, p)
		case .Steps:       p, e = cursor_step(c, p)
		case .Transitions: p, e = cursor_transition(c, p)
		}
		if e != .None { return p, e }
		p = skip_ws(d, p)
		if p >= len(d) || d[p] != ',' { return p + 1, .None }
		p = skip_ws(d, p + 1)
	}
}

@(private)
cursor_node :: proc(c: ^Cur, p: int) -> (int, Build_Error) {
	d := c.d
	id: Span
	seen: u8
	e: Build_Error
	empty: bool
	p := p
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		if key_is(&k, "id") {
			if !mark(&seen, 1) { return p, .Mismatch }
			id, p, e = take_string(c, vp)
			if e != .None { return p, e }
		} else {
			p = skip_value(d, vp)
		}
		p, empty = next_member(d, p)
	}
	if seen != 1 { return p, .Mismatch }
	c.w.nodes[c.w.n_nodes] = id
	c.w.n_nodes += 1
	return p, .None
}

@(private)
cursor_step :: proc(c: ^Cur, p: int) -> (int, Build_Error) {
	d := c.d
	id, ref: Span
	seen: u8
	e: Build_Error
	empty: bool
	p := p
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "id"):
			if !mark(&seen, 1) { return p, .Mismatch }
			id, p, e = take_string(c, vp)
		case key_is(&k, "nodeId"):
			if !mark(&seen, 2) { return p, .Mismatch }
			ref, p, e = take_string(c, vp)
		case:
			p = skip_value(d, vp)
		}
		if e != .None { return p, e }
		p, empty = next_member(d, p)
	}
	if seen != 3 { return p, .Mismatch }
	c.w.step_id[c.w.n_steps] = id
	c.w.step_ref[c.w.n_steps] = ref
	c.w.n_steps += 1
	return p, .None
}

@(private)
cursor_transition :: proc(c: ^Cur, p: int) -> (int, Build_Error) {
	d := c.d
	from, to: Span
	seen: u8
	e: Build_Error
	empty: bool
	p := p
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "fromStepId"):
			if !mark(&seen, 1) { return p, .Mismatch }
			from, p, e = take_string(c, vp)
		case key_is(&k, "target"):
			if !mark(&seen, 2) { return p, .Mismatch }
			to, p, e = cursor_target(c, vp)
		case:
			p = skip_value(d, vp)
		}
		if e != .None { return p, e }
		p, empty = next_member(d, p)
	}
	if seen != 3 { return p, .Mismatch }
	c.w.tr_from[c.w.n_trans] = from
	c.w.tr_to[c.w.n_trans] = to
	c.w.n_trans += 1
	return p, .None
}

// The target object: only toStepId is kept. condition, label and every other
// member are skipped and never interpreted.
@(private)
cursor_target :: proc(c: ^Cur, p: int) -> (to: Span, end: int, e: Build_Error) {
	d := c.d
	if p >= len(d) || d[p] != '{' { return {}, p, .Mismatch }
	seen: u8
	empty: bool
	p := p
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		if key_is(&k, "toStepId") {
			if !mark(&seen, 1) { return {}, p, .Mismatch }
			to, p, e = take_string(c, vp)
			if e != .None { return {}, p, e }
		} else {
			p = skip_value(d, vp)
		}
		p, empty = next_member(d, p)
	}
	if seen != 1 { return {}, p, .Mismatch }
	return to, p, .None
}

@(private)
span_bytes :: proc "contextless" (c: ^Cur, s: Span) -> []u8 {
	return c.arena[s.off:s.off + s.len]
}

@(private)
span_eq :: proc "contextless" (c: ^Cur, a, b: Span) -> bool {
	return string(span_bytes(c, a)) == string(span_bytes(c, b))
}

@(private)
find_in :: proc "contextless" (c: ^Cur, list: []Span, s: Span) -> int {
	for x, i in list {
		if span_eq(c, x, s) { return i }
	}
	return -1
}

// ---------------------------------------------------------------------------
// Canonical line, compared with the inspect output
// ---------------------------------------------------------------------------

@(private)
Wr :: struct {
	buf:  []u8,
	n:    int,
	over: bool,
}

@(private)
wr_bytes :: proc "contextless" (w: ^Wr, s: []u8) {
	if w.over || w.n + len(s) > len(w.buf) {
		w.over = true
		return
	}
	copy(w.buf[w.n:], s)
	w.n += len(s)
}

@(private)
wr_str :: proc "contextless" (w: ^Wr, s: string) {
	wr_bytes(w, transmute([]u8)s)
}

@(private)
wr_uint :: proc "contextless" (w: ^Wr, v: int) {
	tmp: [20]u8
	i := len(tmp)
	v := v
	for {
		i -= 1
		tmp[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 { break }
	}
	wr_bytes(w, tmp[i:])
}

@(private)
wr_ids :: proc "contextless" (w: ^Wr, c: ^Cur, ids: []Span, idx: []int) {
	wr_str(w, "[")
	for i, k in idx {
		if k > 0 { wr_str(w, ",") }
		wr_str(w, "\"")
		wr_bytes(w, span_bytes(c, ids[i]))
		wr_str(w, "\"")
	}
	wr_str(w, "]")
}

// ---------------------------------------------------------------------------
// Public entry
// ---------------------------------------------------------------------------

// Validate and freeze `data` into `out` (a caller-owned final address). On any
// failure `out` is zeroed and nothing is retained. The returned flowgraph code
// is meaningful only for Rejected.
build_snapshot :: proc(data: []u8, out: ^Snapshot, a: mem.Allocator) -> (err: Build_Error, code: fg.Code) {
	out^ = {}
	line, n, fcode := fg.inspect_bytes(data, a)
	if fcode == .Out_Of_Memory { return .Out_Of_Memory, .None }
	if fcode != .None {
		return .Rejected, fcode
	}
	defer delete(line, a)

	w, werr := new(Work, a)
	if werr != nil { return .Out_Of_Memory, .None }
	defer free(w, a)
	arena, aerr := make([]u8, len(data) + 1, a)
	if aerr != nil { return .Out_Of_Memory, .None }
	defer delete(arena, a)
	cmp, cerr := make([]u8, fg.MAX_OUTPUT_BYTES, a)
	if cerr != nil { return .Out_Of_Memory, .None }
	defer delete(cmp, a)
	an, anerr := new(fg.Analyzer, a)
	if anerr != nil { return .Out_Of_Memory, .None }
	defer free(an, a)
	edges, eerr := make([]fg.Edge, fg.MAX_TRANSITIONS, a)
	if eerr != nil { return .Out_Of_Memory, .None }
	defer delete(edges, a)

	c := Cur{d = data, arena = arena, w = w}
	if e := cursor_root(&c); e != .None { return e, .None }

	// Absent `steps` synthesizes one step per node, with equal IDs.
	if !w.has_steps {
		for i in 0 ..< w.n_nodes {
			w.step_id[i] = w.nodes[i]
			w.step_ref[i] = w.nodes[i]
		}
		w.n_steps = w.n_nodes
	}
	if w.n_nodes < 1 || w.n_steps < 1 { return .Mismatch, .None }

	snap := out
	snap.node_count = w.n_nodes
	snap.step_count = w.n_steps
	snap.edge_count = w.n_trans
	for i in 0 ..< w.n_steps {
		ni := find_in(&c, w.nodes[:w.n_nodes], w.step_ref[i])
		if ni < 0 {
			out^ = {}
			return .Mismatch, .None
		}
		snap.step_node[i] = ni
		snap.node_steps[ni] += 1
	}
	for i in 0 ..< w.n_trans {
		from := find_in(&c, w.step_id[:w.n_steps], w.tr_from[i])
		to := find_in(&c, w.step_id[:w.n_steps], w.tr_to[i])
		if from < 0 || to < 0 {
			out^ = {}
			return .Mismatch, .None
		}
		snap.edge_from[i] = from
		snap.edge_to[i] = to
		edges[i] = fg.Edge{from, to}
	}
	entry := 0
	if w.has_entry {
		entry = find_in(&c, w.step_id[:w.n_steps], w.entry)
		if entry < 0 {
			out^ = {}
			return .Mismatch, .None
		}
	}
	snap.entry = entry

	fg.analyzer_init(an)
	if !fg.analyzer_load(an, w.n_steps, entry, edges[:w.n_trans]) {
		out^ = {}
		return .Mismatch, .None
	}
	for fg.analyzer_pivot(an) {}
	unreachable, cyclic: [fg.MAX_STEPS]int
	nu, nc := fg.analyzer_report(an, unreachable[:], cyclic[:])
	if an.phase != .Done || nu + nc > DIAG_MAX {
		out^ = {}
		return .Mismatch, .None
	}

	// The summary must be byte for byte the public inspect line.
	cw := Wr{buf = cmp}
	wr_str(&cw, "{\"entry\":\"")
	wr_bytes(&cw, span_bytes(&c, w.step_id[entry]))
	wr_str(&cw, "\",\"steps\":")
	wr_uint(&cw, w.n_steps)
	wr_str(&cw, ",\"transitions\":")
	wr_uint(&cw, w.n_trans)
	wr_str(&cw, ",\"unreachable\":")
	wr_ids(&cw, &c, w.step_id[:w.n_steps], unreachable[:nu])
	wr_str(&cw, ",\"cyclic\":")
	wr_ids(&cw, &c, w.step_id[:w.n_steps], cyclic[:nc])
	wr_str(&cw, "}\n")
	if cw.over || string(cmp[:cw.n]) != string(line[:n]) {
		out^ = {}
		return .Mismatch, .None
	}

	k := 0
	for i in 0 ..< nu {
		snap.diag_code[k] = .Unreachable
		snap.diag_step[k] = unreachable[i]
		k += 1
	}
	for i in 0 ..< nc {
		snap.diag_code[k] = .Cyclic
		snap.diag_step[k] = cyclic[i]
		k += 1
	}
	snap.diag_count = k
	return .None, .None
}
