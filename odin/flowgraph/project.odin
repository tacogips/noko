package flowgraph

// Phases 3 and 4 of design.md: project the structural fields from a snapshot
// that scan_json accepted, then check IDs and references.
//
// Nothing here allocates. The caller supplies a Workspace and an arena of at
// least len(snapshot) bytes. A decoded string never exceeds its encoded form,
// so the arena always fits every decoded ID. The walk is a fixed-depth set of
// procedures (root, array, element, target): no recursion and no payload tree.
// Opaque values and unlisted keys are skipped without being retained.

@(private)
Span :: struct {
	off, len: int, // into the arena
}

@(private)
Step_Rec :: struct {
	id, node: Span,
}

@(private)
Pair :: struct {
	from, to: Span,
}

@(private)
Entry_Kind :: enum u8 {
	Absent,
	Text,
	Bad_Type, // present but not a string
}

@(private)
Workspace :: struct {
	workflow:   Span,
	nodes:      [MAX_NODES]Span,
	n_nodes:    int,
	steps:      [MAX_STEPS]Step_Rec,
	n_steps:    int,
	has_steps:  bool,
	trans:      [MAX_TRANSITIONS]Pair,
	n_trans:    int,
	entry:      Span,
	entry_kind: Entry_Kind,
	edges:      [MAX_TRANSITIONS]Edge, // resolved by check_graph
}

@(private)
Projector :: struct {
	d:     []u8,
	arena: []u8,
	ap:    int,
	ws:    ^Workspace,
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

// Decode the string at pr.d[p] into the arena.
@(private)
take_string :: proc(pr: ^Projector, p: int) -> (s: Span, end: int, c: Code) {
	if pr.d[p] != '"' { return {}, p, .Schema }
	end2, n, over := decode_string(pr.d, p, pr.arena[pr.ap:])
	if over { return {}, p, .Limit } // unreachable: decoded never exceeds encoded
	s = Span{pr.ap, n}
	pr.ap += n
	return s, end2, .None
}

// A string that must be present as a string and is never kept.
@(private)
skip_text :: proc "contextless" (d: []u8, p: int) -> (int, Code) {
	if d[p] != '"' { return p, .Schema }
	return skip_string(d, p), .None
}

// Mark a recognized key as seen. False when it repeats.
@(private)
mark :: proc "contextless" (seen: ^u8, bit: u8) -> bool {
	if seen^ & bit != 0 { return false }
	seen^ |= bit
	return true
}

// After a member value: the index of the next key with done=false, or the
// index after the closing brace with done=true.
@(private)
next_member :: proc "contextless" (d: []u8, p: int) -> (int, bool) {
	i := skip_ws(d, p)
	if d[i] == ',' { return skip_ws(d, i + 1), false }
	return i + 1, true
}

// d[p] is '{'. Returns the index of the first key, or of the index after '}'
// with empty=true.
@(private)
open_object :: proc "contextless" (d: []u8, p: int) -> (int, bool) {
	i := skip_ws(d, p + 1)
	if d[i] == '}' { return i + 1, true }
	return i, false
}

@(private)
project_root :: proc(pr: ^Projector) -> Code {
	d := pr.d
	ws := pr.ws
	p := skip_ws(d, 0)
	if d[p] != '{' { return .Schema }
	ID, NODES, STEPS, TRANS, ENTRY :: u8(1), u8(2), u8(4), u8(8), u8(16)
	seen: u8
	c: Code
	q, empty := open_object(d, p)
	p = q
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "extends"):
			return .Unsupported
		case key_is(&k, "id"):
			if !mark(&seen, ID) { return .Duplicate_Key }
			ws.workflow, p, c = take_string(pr, vp)
		case key_is(&k, "nodes"):
			if !mark(&seen, NODES) { return .Duplicate_Key }
			p, c = project_array(pr, vp, .Nodes)
		case key_is(&k, "steps"):
			if !mark(&seen, STEPS) { return .Duplicate_Key }
			ws.has_steps = true
			p, c = project_array(pr, vp, .Steps)
		case key_is(&k, "transitions"):
			if !mark(&seen, TRANS) { return .Duplicate_Key }
			p, c = project_array(pr, vp, .Transitions)
		case key_is(&k, "entryStepId"):
			if !mark(&seen, ENTRY) { return .Duplicate_Key }
			if d[vp] == '"' {
				ws.entry, p, c = take_string(pr, vp)
				ws.entry_kind = .Text
			} else {
				p = skip_value(d, vp)
				ws.entry_kind = .Bad_Type
			}
		case:
			p = skip_value(d, vp)
		}
		if c != .None { return c }
		p, empty = next_member(d, p)
	}
	if seen & (ID | NODES) != ID | NODES { return .Schema }
	return .None
}

@(private)
Arr :: enum u8 {
	Nodes,
	Steps,
	Transitions,
}

// d[p] must be an array of objects. Counts are checked before an element is
// stored. Empty nodes or steps are a schema error; empty transitions are fine.
@(private)
project_array :: proc(pr: ^Projector, p: int, kind: Arr) -> (int, Code) {
	d := pr.d
	ws := pr.ws
	if d[p] != '[' { return p, .Schema }
	p := p
	p = skip_ws(d, p + 1)
	if d[p] == ']' {
		return p + 1, .Schema if kind != .Transitions else .None
	}
	for {
		switch kind {
		case .Nodes:       if ws.n_nodes == MAX_NODES { return p, .Limit }
		case .Steps:       if ws.n_steps == MAX_STEPS { return p, .Limit }
		case .Transitions: if ws.n_trans == MAX_TRANSITIONS { return p, .Limit }
		}
		if d[p] != '{' { return p, .Schema }
		c: Code
		switch kind {
		case .Nodes:       p, c = project_node(pr, p)
		case .Steps:       p, c = project_step(pr, p)
		case .Transitions: p, c = project_transition(pr, p)
		}
		if c != .None { return p, c }
		p = skip_ws(d, p)
		if d[p] != ',' { return p + 1, .None }
		p = skip_ws(d, p + 1)
	}
}

@(private)
project_node :: proc(pr: ^Projector, p: int) -> (int, Code) {
	d := pr.d
	id: Span
	seen: u8
	c: Code
	p := p
	empty: bool
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		if key_is(&k, "id") {
			if !mark(&seen, 1) { return p, .Duplicate_Key }
			id, p, c = take_string(pr, vp)
			if c != .None { return p, c }
		} else {
			p = skip_value(d, vp)
		}
		p, empty = next_member(d, p)
	}
	if seen != 1 { return p, .Schema }
	pr.ws.nodes[pr.ws.n_nodes] = id
	pr.ws.n_nodes += 1
	return p, .None
}

@(private)
project_step :: proc(pr: ^Projector, p: int) -> (int, Code) {
	d := pr.d
	rec: Step_Rec
	seen: u8
	c: Code
	p := p
	empty: bool
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "transitions"):
			return p, .Unsupported
		case key_is(&k, "id"):
			if !mark(&seen, 1) { return p, .Duplicate_Key }
			rec.id, p, c = take_string(pr, vp)
		case key_is(&k, "nodeId"):
			if !mark(&seen, 2) { return p, .Duplicate_Key }
			rec.node, p, c = take_string(pr, vp)
		case:
			p = skip_value(d, vp)
		}
		if c != .None { return p, c }
		p, empty = next_member(d, p)
	}
	if seen != 3 { return p, .Schema }
	pr.ws.steps[pr.ws.n_steps] = rec
	pr.ws.n_steps += 1
	return p, .None
}

@(private)
project_transition :: proc(pr: ^Projector, p: int) -> (int, Code) {
	d := pr.d
	rec: Pair
	seen: u8
	c: Code
	p := p
	empty: bool
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "fromStepId"):
			if !mark(&seen, 1) { return p, .Duplicate_Key }
			rec.from, p, c = take_string(pr, vp)
		case key_is(&k, "target"):
			if !mark(&seen, 2) { return p, .Duplicate_Key }
			rec.to, p, c = project_target(pr, vp)
		case:
			p = skip_value(d, vp)
		}
		if c != .None { return p, c }
		p, empty = next_member(d, p)
	}
	if seen != 3 { return p, .Schema }
	pr.ws.trans[pr.ws.n_trans] = rec
	pr.ws.n_trans += 1
	return p, .None
}

// The target object. Returns toStepId. `condition` and `label` must be
// strings but are never evaluated, kept or printed.
@(private)
project_target :: proc(pr: ^Projector, p: int) -> (to: Span, end: int, c: Code) {
	d := pr.d
	if d[p] != '{' { return {}, p, .Schema }
	KIND, TO :: u8(1), u8(2)
	seen: u8
	is_local := false
	p := p
	empty: bool
	p, empty = open_object(d, p)
	for !empty {
		k, vp := read_member(d, p)
		switch {
		case key_is(&k, "kind"):
			if !mark(&seen, KIND) { return {}, p, .Duplicate_Key }
			if d[vp] != '"' { return {}, p, .Schema }
			buf: [8]u8
			e, n, over := decode_string(d, vp, buf[:])
			is_local = !over && string(buf[:n]) == "local"
			p = e
		case key_is(&k, "toStepId"):
			if !mark(&seen, TO) { return {}, p, .Duplicate_Key }
			to, p, c = take_string(pr, vp)
		case key_is(&k, "condition"):
			if !mark(&seen, 4) { return {}, p, .Duplicate_Key }
			p, c = skip_text(d, vp)
		case key_is(&k, "label"):
			if !mark(&seen, 8) { return {}, p, .Duplicate_Key }
			p, c = skip_text(d, vp)
		case:
			p = skip_value(d, vp)
		}
		if c != .None { return {}, p, c }
		p, empty = next_member(d, p)
	}
	if seen & KIND == 0 { return {}, p, .Schema }
	if !is_local { return {}, p, .Unsupported }
	if seen & TO == 0 { return {}, p, .Schema }
	return to, p, .None
}

// ---------------------------------------------------------------------------
// Phase 4
// ---------------------------------------------------------------------------

@(private)
span_bytes :: proc "contextless" (pr: ^Projector, s: Span) -> []u8 {
	return pr.arena[s.off:s.off + s.len]
}

@(private)
span_eq :: proc "contextless" (pr: ^Projector, a, b: Span) -> bool {
	return string(span_bytes(pr, a)) == string(span_bytes(pr, b))
}

@(private)
find_span :: proc "contextless" (pr: ^Projector, list: []Span, s: Span) -> int {
	for x, i in list {
		if span_eq(pr, x, s) { return i }
	}
	return -1
}

@(private)
find_step :: proc "contextless" (pr: ^Projector, s: Span) -> int {
	ws := pr.ws
	for i in 0 ..< ws.n_steps {
		if span_eq(pr, ws.steps[i].id, s) { return i }
	}
	return -1
}

// Check IDs and references in the order of design.md. Fills ws.edges and
// returns the entry step index.
@(private)
check_graph :: proc(pr: ^Projector) -> (entry: int, c: Code) {
	ws := pr.ws
	if !ws.has_steps {
		// Absent `steps` synthesizes one step per node, both IDs equal.
		for i in 0 ..< ws.n_nodes {
			ws.steps[i] = Step_Rec{ws.nodes[i], ws.nodes[i]}
		}
		ws.n_steps = ws.n_nodes
	}
	ok := valid_id(span_bytes(pr, ws.workflow))
	for i in 0 ..< ws.n_nodes {
		ok = ok && valid_id(span_bytes(pr, ws.nodes[i]))
	}
	for i in 0 ..< ws.n_steps {
		ok = ok && valid_id(span_bytes(pr, ws.steps[i].id))
	}
	for i in 0 ..< ws.n_steps {
		ok = ok && valid_id(span_bytes(pr, ws.steps[i].node))
	}
	for i in 0 ..< ws.n_trans {
		ok = ok && valid_id(span_bytes(pr, ws.trans[i].from)) && valid_id(span_bytes(pr, ws.trans[i].to))
	}
	if !ok { return 0, .Invalid_Id }

	for i in 1 ..< ws.n_nodes {
		if find_span(pr, ws.nodes[:i], ws.nodes[i]) >= 0 { return 0, .Duplicate_Node }
	}
	for i in 1 ..< ws.n_steps {
		for j in 0 ..< i {
			if span_eq(pr, ws.steps[i].id, ws.steps[j].id) { return 0, .Duplicate_Step }
		}
	}
	for i in 0 ..< ws.n_steps {
		if find_span(pr, ws.nodes[:ws.n_nodes], ws.steps[i].node) < 0 { return 0, .Missing_Node }
	}
	for i in 0 ..< ws.n_trans {
		from := find_step(pr, ws.trans[i].from)
		if from < 0 { return 0, .Missing_Source }
		to := find_step(pr, ws.trans[i].to)
		if to < 0 { return 0, .Missing_Target }
		ws.edges[i] = Edge{from, to}
	}
	switch ws.entry_kind {
	case .Absent:
		return 0, .None
	case .Bad_Type:
		return 0, .Invalid_Entry
	case .Text:
		if !valid_id(span_bytes(pr, ws.entry)) { return 0, .Invalid_Entry }
		idx := find_step(pr, ws.entry)
		if idx < 0 { return 0, .Invalid_Entry }
		return idx, .None
	}
	return 0, .None
}
