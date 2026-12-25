package flowrun

// Plan creation (design.md "Preflight and data"). Pure: bytes in, an immutable
// admitted plan out, nothing else. The whole snapshot is scanned first with the
// public flowgraph.scan_json, then only the closed `noko-local-v1` shapes are
// decoded with a bounded cursor. Every error is a fixed code; no input text
// reaches a diagnostic.
//
// Static possible edges are distinct from executable transitions. The edges
// below (both branch arms, source to worker, worker to join) are used only to
// reject cycles and unreachable steps before any effect. They never decide
// which step runs; plan_route does that from the actual output text.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import flowgraph "../flowgraph"
import "../agentaccess"

Span :: struct {
	off, len: u32,
}

Node_Kind :: enum u8 {
	Literal = 0,
	Pass    = 1,
	Fail    = 2,
	Agent   = 3,
	// noko-plan-2 only, lowered by flowplan/local. Settled by the durable host.
	Command = 4,
	Sleep   = 5,
	Data    = 6,
	Records = 7,
	Plugin  = 8,
	Container = 9,
	Workflow = 10,
	Git     = 11,
}

Succ_Kind :: enum u8 {
	Finish,
	Local,
	Branch,
	Fanout,
}

Role :: enum u8 {
	Ordinary,
	Worker,
	Join,
}

Node :: struct {
	id:   Span,
	kind: Node_Kind,
	text: Span,
	access: agentaccess.Access, // agent and command nodes; zero elsewhere
	repeatable: bool, // command and plugin nodes that may run again after a lost attempt
}

Step :: struct {
	id:      Span,
	node:    u32,
	succ:    Succ_Kind,
	role:    Role,
	a, b:    u32, // Local: target. Branch: equals target, otherwise target. Fanout: worker, join.
	eq:      Span, // Branch only
	items:   [MAX_ITEMS]Span,
	n_items: u32,
	conc:    u32,
	follow:  u32, // Worker only: its join step
	// Durable plans only: the one optional boolean question of a serial
	// agent fanout. Zero for every standalone plan (see question.odin).
	has_q:    bool,
	q_item:   u32,
	q_prompt: Span,
	// Dynamic fan-out (dynamic.odin): the source keeps its pointer, not items.
	dynamic_source, dynamic_worker: bool,
	items_from: Span,
}

// One heap object. Contents are opaque by convention: use the accessors below.
Plan :: struct {
	pool:     []u8,
	pool_len: int,
	nodes:    [MAX_NODES]Node,
	n_nodes:  int,
	steps:    [MAX_STEPS]Step,
	n_steps:  int,
	entry:    u32,
	agents:   int, // number of agent steps
	commands: int, // number of command steps
	containers: int, // number of container steps
	records:  int, // number of records steps
	plugins:  int, // number of plugin steps
	calls:    int, // number of workflow call steps (flowplan/local)
	versioned: int, // number of steps whose kind needs version 4 records
	dynamics: int, // number of dynamic fan-out sources (dynamic.odin)
	gits, pushes: int, // number of git steps, and of those the push steps
	admitted: bool,
	a:        mem.Allocator,
}

Route_Kind :: enum u8 {
	Sink,
	Local,
	Fanout,
}

Route :: struct {
	kind:                    Route_Kind,
	next, worker, join, n, c: u32,
}

// ---------------------------------------------------------------------------
// Accessors
// ---------------------------------------------------------------------------

plan_text :: proc(p: ^Plan, s: Span) -> string {
	return string(p.pool[s.off:s.off + s.len])
}

plan_step_id :: proc(p: ^Plan, step: u32) -> string {
	return plan_text(p, p.steps[step].id)
}

plan_node_id :: proc(p: ^Plan, step: u32) -> string {
	return plan_text(p, p.nodes[p.steps[step].node].id)
}

plan_node_kind :: proc(p: ^Plan, step: u32) -> Node_Kind {
	return p.nodes[p.steps[step].node].kind
}

// The one repeat rule of the engine: the kind's trait, and for a command only
// a node that says so.
plan_repeatable :: proc(p: ^Plan, step: u32) -> bool {
	n := &p.nodes[p.steps[step].node]
	switch kind_traits(n.kind).repeat {
	case .Never: return false
	case .Declared: return n.repeatable
	case .Always: return true
	}
	return false
}

// The effective level of the step's node; Locked for a non-agent node.
plan_step_access :: proc(p: ^Plan, step: u32) -> agentaccess.Level {
	return p.nodes[p.steps[step].node].access.level
}

// Every agent node becomes agentaccess.legacy(). Called only for a record sealed
// before agentSandbox existed, whose source must not be widened by the default.
plan_lock_access :: proc(p: ^Plan) {
	for &n in p.nodes[:p.n_nodes] {
		if n.kind == .Agent {
			n.access = agentaccess.legacy()
		}
	}
}

plan_literal :: proc(p: ^Plan, step: u32) -> string {
	return plan_text(p, p.nodes[p.steps[step].node].text)
}

plan_item :: proc(p: ^Plan, step: u32, k: u32) -> string {
	return plan_text(p, p.steps[step].items[k])
}

// The executable transition chosen by the actual successful output. Exact
// byte equality, independent of declaration order.
plan_route :: proc(p: ^Plan, step: u32, text: []u8) -> Route {
	st := &p.steps[step]
	switch st.succ {
	case .Finish:
		return Route{kind = .Sink}
	case .Local:
		return Route{kind = .Local, next = st.a}
	case .Branch:
		if string(text) == plan_text(p, st.eq) {
			return Route{kind = .Local, next = st.a}
		}
		return Route{kind = .Local, next = st.b}
	case .Fanout:
		return Route{kind = .Fanout, worker = st.a, join = st.b, n = st.n_items, c = st.conc}
	}
	return Route{kind = .Sink}
}

// Text rule: 1..4096 bytes, valid UTF-8, no NUL, not blank.
text_valid :: proc(t: []u8) -> bool {
	return text_ok(t, MAX_TEXT_BYTES)
}

// The text rule with the byte limit of one result kind.
text_ok :: proc(t: []u8, limit: int) -> bool {
	if len(t) == 0 || len(t) > limit {
		return false
	}
	for b in t {
		if b == 0 {
			return false
		}
	}
	s := string(t)
	return utf8.valid_string(s) && len(strings.trim_space(s)) > 0
}

// ---------------------------------------------------------------------------
// Creation and release
// ---------------------------------------------------------------------------

@(private)
Raw_Step :: struct {
	node_ref: Span,
}

@(private)
Raw_Trans :: struct {
	from:    Span,
	local:   bool,
	to:      Span,
	has_eq:  bool,
	eq:      Span,
	other:   bool,
	worker:  Span,
	join:    Span,
	items:   [MAX_ITEMS]Span,
	n_items: u32,
	conc:    u32,
	has_q:    bool,
	q_item:   u32,
	q_prompt: Span,
}

@(private)
Parser :: struct {
	d:    []u8,
	i:    int,
	p:    ^Plan,
	rs:   [MAX_STEPS]Raw_Step,
	rt:   [MAX_TRANSITIONS]Raw_Trans,
	n_rt: int,
	durable: bool, // accepts the fanoutDecl question member (question.odin)
	entry:   Entry_Mode, // Seeded accepts a pass entry step
}

@(private) ROOT_KEYS   := [?]string{"format", "id", "entryStepId", "nodes", "steps", "transitions"}
@(private) NODE_KEYS   := [?]string{"id", "kind", "text", agentaccess.KEY}
@(private) STEP_KEYS   := [?]string{"id", "nodeId"}
@(private) TRANS_KEYS  := [?]string{"fromStepId", "target"}
@(private) TARGET_KEYS := [?]string{"kind", "toStepId", "equals", "otherwise", "targetStepId", "joinStepId", "fanoutDecl"}
@(private) DECL_KEYS   := [?]string{"items", "concurrency", "question"}

// Allocation or compile failure publishes no plan.
plan_compile :: proc(data: []u8, a: mem.Allocator) -> (plan: ^Plan, code: Code) {
	return compile(data, a, false)
}

// Same closed grammar as plan_compile, except the entry step may be a pass.
// Only the versioned family operation seeds that pass with pinned input.
// Never use this plan with the ordinary scheduler entry points. It does not
// accept the durable question member.
plan_compile_seeded :: proc(data: []u8, a: mem.Allocator) -> (plan: ^Plan, code: Code) {
	return compile(data, a, false, .Seeded)
}

@(private)
Entry_Mode :: enum {
	Ordinary,
	Seeded,
}

@(private)
compile :: proc(data: []u8, a: mem.Allocator, durable: bool, entry: Entry_Mode = .Ordinary) -> (plan: ^Plan, code: Code) {
	if len(data) == 0 {
		return nil, .Invalid_Json
	}
	if len(data) > MAX_INPUT_BYTES {
		return nil, .Limit
	}
	#partial switch flowgraph.scan_json(data) {
	case .None:
	case .Limit:
		return nil, .Limit
	case:
		return nil, .Invalid_Json
	}
	p, err := new(Plan, a)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	pool, perr := make([]u8, len(data), a)
	if perr != nil {
		free(p, a)
		return nil, .Out_Of_Memory
	}
	p.pool = pool
	p.a = a
	ps := Parser {
		d = data,
		p = p,
		durable = durable,
		entry = entry,
	}
	if !parse_root(&ps) || !build(&ps) {
		delete(p.pool, a)
		free(p, a)
		return nil, .Invalid_Plan
	}
	p.admitted = true
	return p, .None
}

// Idempotent. Releases with the allocator that created the plan.
plan_release :: proc(pp: ^^Plan) {
	if pp == nil || pp^ == nil {
		return
	}
	p := pp^
	a := p.a
	delete(p.pool, a)
	free(p, a)
	pp^ = nil
}

// ---------------------------------------------------------------------------
// Cursor over bytes that scan_json accepted
// ---------------------------------------------------------------------------

@(private)
pws :: proc(ps: ^Parser) {
	for ps.i < len(ps.d) {
		c := ps.d[ps.i]
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			return
		}
		ps.i += 1
	}
}

@(private)
hexv :: proc(c: u8) -> u32 {
	switch {
	case c >= '0' && c <= '9': return u32(c - '0')
	case c >= 'a' && c <= 'f': return u32(c - 'a') + 10
	case c >= 'A' && c <= 'F': return u32(c - 'A') + 10
	}
	return 0
}

@(private)
hex4v :: proc(d: []u8, at: int) -> u32 {
	v: u32
	for k in 0 ..< 4 {
		v = v << 4 | hexv(d[at + k])
	}
	return v
}

@(private)
put :: proc(out: []u8, n: ^int, b: u8) {
	if n^ < len(out) {
		out[n^] = b
	}
	n^ += 1
}

// Decode the string at the cursor into out. ok is false when the cursor is not
// at a string or the decoded length exceeds len(out). Escapes are decoded
// before any comparison, so an escaped key equals its plain spelling.
@(private)
pdecode :: proc(ps: ^Parser, out: []u8) -> (n: int, ok: bool) {
	if ps.i >= len(ps.d) || ps.d[ps.i] != '"' {
		return 0, false
	}
	d := ps.d
	i := ps.i + 1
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
			v := hex4v(d, i)
			i += 4
			if v >= 0xD800 && v <= 0xDBFF {
				lo := hex4v(d, i + 2)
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
	ps.i = i + 1
	return n, n <= len(out)
}

// A text value stored in the pool.
@(private)
ptext :: proc(ps: ^Parser) -> (sp: Span, ok: bool) {
	p := ps.p
	room := p.pool[p.pool_len:]
	n, good := pdecode(ps, room[:min(len(room), MAX_TEXT_BYTES)])
	if !good || !text_valid(room[:n]) {
		return {}, false
	}
	sp = Span{u32(p.pool_len), u32(n)}
	p.pool_len += n
	return sp, true
}

// An ID value stored in the pool.
@(private)
pid :: proc(ps: ^Parser) -> (sp: Span, ok: bool) {
	p := ps.p
	room := p.pool[p.pool_len:]
	n, good := pdecode(ps, room[:min(len(room), MAX_TEXT_BYTES)])
	if !good || !flowgraph.valid_id(room[:n]) {
		return {}, false
	}
	sp = Span{u32(p.pool_len), u32(n)}
	p.pool_len += n
	return sp, true
}

@(private)
popen :: proc(ps: ^Parser, open: u8) -> bool {
	pws(ps)
	if ps.i >= len(ps.d) || ps.d[ps.i] != open {
		return false
	}
	ps.i += 1
	return true
}

@(private)
Key_State :: enum u8 {
	Key,
	End,
	Bad,
}

// Next member of an object whose '{' was consumed. Unknown and duplicate keys
// are Bad. The key is decoded before it is compared.
@(private)
pnext_key :: proc(ps: ^Parser, names: []string, seen: ^u32) -> (idx: int, st: Key_State) {
	pws(ps)
	if ps.i >= len(ps.d) {
		return 0, .Bad
	}
	if ps.d[ps.i] == '}' {
		ps.i += 1
		return 0, .End
	}
	if ps.d[ps.i] == ',' {
		ps.i += 1
		pws(ps)
	}
	kb: [32]u8
	n, ok := pdecode(ps, kb[:])
	if !ok {
		return 0, .Bad
	}
	pws(ps)
	if ps.i >= len(ps.d) || ps.d[ps.i] != ':' {
		return 0, .Bad
	}
	ps.i += 1
	pws(ps)
	key := string(kb[:n])
	for name, k in names {
		if name == key {
			bit := u32(1) << u32(k)
			if seen^ & bit != 0 {
				return 0, .Bad
			}
			seen^ |= bit
			return k, .Key
		}
	}
	return 0, .Bad
}

// True when another element follows in an array whose '[' was consumed.
@(private)
parr_next :: proc(ps: ^Parser) -> bool {
	pws(ps)
	if ps.i < len(ps.d) && ps.d[ps.i] == ']' {
		ps.i += 1
		return false
	}
	if ps.i < len(ps.d) && ps.d[ps.i] == ',' {
		ps.i += 1
		pws(ps)
	}
	return true
}

// The bare token of a number or literal.
@(private)
ptoken :: proc(ps: ^Parser) -> string {
	start := ps.i
	for ps.i < len(ps.d) {
		switch ps.d[ps.i] {
		case ',', '}', ']', ' ', '\t', '\n', '\r':
			return string(ps.d[start:ps.i])
		}
		ps.i += 1
	}
	return string(ps.d[start:ps.i])
}

@(private)
parse_root :: proc(ps: ^Parser) -> bool {
	if !popen(ps, '{') {
		return false
	}
	seen: u32
	entry_ref: Span
	for {
		k, st := pnext_key(ps, ROOT_KEYS[:], &seen)
		if st == .Bad {
			return false
		}
		if st == .End {
			break
		}
		ok := false
		switch k {
		case 0:
			buf: [32]u8
			n, good := pdecode(ps, buf[:])
			ok = good && string(buf[:n]) == FORMAT
		case 1:
			_, ok = pid(ps)
		case 2:
			entry_ref, ok = pid(ps)
		case 3:
			ok = parse_nodes(ps)
		case 4:
			ok = parse_steps(ps)
		case 5:
			ok = parse_transitions(ps)
		}
		if !ok {
			return false
		}
	}
	if seen != 0x3F {
		return false
	}
	p := ps.p
	e, found := find_step(p, plan_text(p, entry_ref))
	if !found {
		return false
	}
	p.entry = e
	return true
}

@(private)
parse_nodes :: proc(ps: ^Parser) -> bool {
	if !popen(ps, '[') {
		return false
	}
	p := ps.p
	for parr_next(ps) {
		if p.n_nodes >= MAX_NODES || !parse_node(ps, &p.nodes[p.n_nodes]) {
			return false
		}
		p.n_nodes += 1
	}
	return p.n_nodes >= 1
}

@(private)
parse_node :: proc(ps: ^Parser, node: ^Node) -> bool {
	if !popen(ps, '{') {
		return false
	}
	seen: u32
	sandbox: [24]u8
	sandbox_n: int
	for {
		k, st := pnext_key(ps, NODE_KEYS[:], &seen)
		if st == .Bad {
			return false
		}
		if st == .End {
			break
		}
		ok := false
		switch k {
		case 0:
			node.id, ok = pid(ps)
		case 1:
			buf: [16]u8
			n, good := pdecode(ps, buf[:])
			if good {
				ok = true
				switch string(buf[:n]) {
				case "literal": node.kind = .Literal
				case "pass":    node.kind = .Pass
				case "fail":    node.kind = .Fail
				case "agent":   node.kind = .Agent
				case:           ok = false
				}
			}
		case 2:
			node.text, ok = ptext(ps)
		case 3:
			// A longer value fails to decode; a non-string has no opening quote.
			sandbox_n, ok = pdecode(ps, sandbox[:])
		}
		if !ok {
			return false
		}
	}
	if seen & 3 != 3 {
		return false
	}
	has_access := seen & 8 != 0
	if has_access && node.kind != .Agent {
		return false
	}
	if node.kind == .Agent {
		access, good := agentaccess.resolve(string(sandbox[:sandbox_n]) if has_access else "", has_access)
		if !good {
			return false
		}
		node.access = access
	}
	has_text := seen & 4 != 0
	return has_text == (node.kind == .Literal)
}

@(private)
parse_steps :: proc(ps: ^Parser) -> bool {
	if !popen(ps, '[') {
		return false
	}
	p := ps.p
	for parr_next(ps) {
		if p.n_steps >= MAX_STEPS {
			return false
		}
		if !popen(ps, '{') {
			return false
		}
		seen: u32
		for {
			k, st := pnext_key(ps, STEP_KEYS[:], &seen)
			if st == .Bad {
				return false
			}
			if st == .End {
				break
			}
			ok := false
			if k == 0 {
				p.steps[p.n_steps].id, ok = pid(ps)
			} else {
				ps.rs[p.n_steps].node_ref, ok = pid(ps)
			}
			if !ok {
				return false
			}
		}
		if seen != 3 {
			return false
		}
		p.n_steps += 1
	}
	return p.n_steps >= 1
}

@(private)
parse_transitions :: proc(ps: ^Parser) -> bool {
	if !popen(ps, '[') {
		return false
	}
	for parr_next(ps) {
		if ps.n_rt >= MAX_TRANSITIONS {
			return false
		}
		if !popen(ps, '{') {
			return false
		}
		t := &ps.rt[ps.n_rt]
		seen: u32
		for {
			k, st := pnext_key(ps, TRANS_KEYS[:], &seen)
			if st == .Bad {
				return false
			}
			if st == .End {
				break
			}
			ok := false
			if k == 0 {
				t.from, ok = pid(ps)
			} else {
				ok = parse_target(ps, t)
			}
			if !ok {
				return false
			}
		}
		if seen != 3 {
			return false
		}
		ps.n_rt += 1
	}
	return true
}

@(private)
parse_target :: proc(ps: ^Parser, t: ^Raw_Trans) -> bool {
	if !popen(ps, '{') {
		return false
	}
	seen: u32
	is_local, is_fanout := false, false
	for {
		k, st := pnext_key(ps, TARGET_KEYS[:], &seen)
		if st == .Bad {
			return false
		}
		if st == .End {
			break
		}
		ok := false
		switch k {
		case 0:
			buf: [16]u8
			n, good := pdecode(ps, buf[:])
			if good {
				is_local = string(buf[:n]) == "local"
				is_fanout = string(buf[:n]) == "fanout"
				ok = is_local || is_fanout
			}
		case 1:
			t.to, ok = pid(ps)
		case 2:
			t.eq, ok = ptext(ps)
			t.has_eq = ok
		case 3:
			ok = ptoken(ps) == "true"
			t.other = ok
		case 4:
			t.worker, ok = pid(ps)
		case 5:
			t.join, ok = pid(ps)
		case 6:
			ok = parse_decl(ps, t)
		}
		if !ok {
			return false
		}
	}
	// bits: 0 kind, 1 to, 2 equals, 3 otherwise, 4 target, 5 join, 6 decl
	if is_local {
		t.local = true
		return seen & 3 == 3 && seen & 0x70 == 0 && seen & 0xC != 0xC
	}
	return is_fanout && seen & 0x71 == 0x71 && seen & 0xE == 0
}

@(private)
parse_decl :: proc(ps: ^Parser, t: ^Raw_Trans) -> bool {
	if !popen(ps, '{') {
		return false
	}
	seen: u32
	for {
		names := DECL_KEYS[:] if ps.durable else DECL_KEYS[:2]
		k, st := pnext_key(ps, names, &seen)
		if st == .Bad {
			return false
		}
		if st == .End {
			break
		}
		if k == 2 {
			if !parse_question(ps, t) {
				return false
			}
		} else if k == 0 {
			if !popen(ps, '[') {
				return false
			}
			for parr_next(ps) {
				if t.n_items >= MAX_ITEMS {
					return false
				}
				sp, ok := ptext(ps)
				if !ok {
					return false
				}
				t.items[t.n_items] = sp
				t.n_items += 1
			}
		} else {
			tok := ptoken(ps)
			switch tok {
			case "1": t.conc = 1
			case "2": t.conc = 2
			case:     return false
			}
		}
	}
	return seen & 3 == 3 && t.n_items >= 1 && t.conc <= t.n_items
}

// ---------------------------------------------------------------------------
// Resolution and whole-graph validation
// ---------------------------------------------------------------------------

@(private)
find_step :: proc(p: ^Plan, id: string) -> (u32, bool) {
	for i in 0 ..< p.n_steps {
		if plan_text(p, p.steps[i].id) == id {
			return u32(i), true
		}
	}
	return 0, false
}

@(private)
find_node :: proc(p: ^Plan, id: string) -> (int, bool) {
	for i in 0 ..< p.n_nodes {
		if plan_text(p, p.nodes[i].id) == id {
			return i, true
		}
	}
	return 0, false
}

// Successors on the static possible-edge graph.
@(private)
possible_edges :: proc(p: ^Plan, s: u32) -> (e: [2]u32, n: int) {
	st := &p.steps[s]
	if st.role == .Worker {
		e[0] = st.follow
		return e, 1
	}
	switch st.succ {
	case .Finish:
	case .Local, .Fanout:
		e[0] = st.a
		n = 1
	case .Branch:
		e[0], e[1] = st.a, st.b
		n = 2
	}
	return e, n
}

@(private)
build :: proc(ps: ^Parser) -> bool {
	p := ps.p
	// Unique IDs per namespace.
	for i in 0 ..< p.n_nodes {
		for j in 0 ..< i {
			if plan_text(p, p.nodes[i].id) == plan_text(p, p.nodes[j].id) {
				return false
			}
		}
	}
	for i in 0 ..< p.n_steps {
		for j in 0 ..< i {
			if plan_text(p, p.steps[i].id) == plan_text(p, p.steps[j].id) {
				return false
			}
		}
	}
	used: [MAX_NODES]bool
	for i in 0 ..< p.n_steps {
		n, found := find_node(p, plan_text(p, ps.rs[i].node_ref))
		if !found {
			return false
		}
		p.steps[i].node = u32(n)
		used[n] = true
	}
	for i in 0 ..< p.n_nodes {
		if !used[i] {
			return false
		}
	}

	// Group transitions by source: at most two per source.
	count: [MAX_STEPS]int
	slot: [MAX_STEPS][2]int
	for i in 0 ..< ps.n_rt {
		f, found := find_step(p, plan_text(p, ps.rt[i].from))
		if !found {
			return false
		}
		if count[f] >= 2 {
			return false
		}
		slot[f][count[f]] = i
		count[f] += 1
	}

	for s in 0 ..< p.n_steps {
		st := &p.steps[s]
		kind := p.nodes[st.node].kind
		if count[s] > 0 && kind == .Fail {
			return false
		}
		switch count[s] {
		case 0:
			st.succ = .Finish
		case 1:
			t := &ps.rt[slot[s][0]]
			if t.local {
				if t.has_eq || t.other {
					return false
				}
				to, found := find_step(p, plan_text(p, t.to))
				if !found {
					return false
				}
				st.succ, st.a = .Local, to
			} else {
				w, wok := find_step(p, plan_text(p, t.worker))
				j, jok := find_step(p, plan_text(p, t.join))
				if !wok || !jok || w == j || w == u32(s) || j == u32(s) {
					return false
				}
				if p.steps[w].role != .Ordinary || p.steps[j].role != .Ordinary {
					return false
				}
				p.steps[w].role, p.steps[j].role = .Worker, .Join
				p.steps[w].follow = j
				st.succ, st.a, st.b = .Fanout, w, j
				st.items, st.n_items, st.conc = t.items, t.n_items, t.conc
				if t.has_q && !bind_question(ps, st, t, w) {
					return false
				}
			}
		case 2:
			x, y := &ps.rt[slot[s][0]], &ps.rt[slot[s][1]]
			if !x.local || !y.local {
				return false
			}
			if x.other {
				x, y = y, x
			}
			// x must carry equals, y must be the fallback.
			if !x.has_eq || x.other || y.has_eq || !y.other {
				return false
			}
			a, aok := find_step(p, plan_text(p, x.to))
			b, bok := find_step(p, plan_text(p, y.to))
			if !aok || !bok || a == b {
				return false
			}
			st.succ, st.a, st.b, st.eq = .Branch, a, b, x.eq
		}
	}

	// Roles and edges.
	for s in 0 ..< p.n_steps {
		st := &p.steps[s]
		kind := p.nodes[st.node].kind
		// Every local or branch target must be ordinary whatever the source
		// role: a join may not jump into another wave's worker or join.
		if st.succ == .Local || st.succ == .Branch {
			if p.steps[st.a].role != .Ordinary { return false }
			if st.succ == .Branch && p.steps[st.b].role != .Ordinary { return false }
		}
		switch st.role {
		case .Ordinary:
		case .Worker:
			if st.succ != .Finish || u32(s) == p.entry { return false }
		case .Join:
			if (kind != .Pass && kind != .Agent) || u32(s) == p.entry { return false }
		}
		if kind == .Agent {
			p.agents += 1
		}
	}
	entry := &p.steps[p.entry]
	ekind := p.nodes[entry.node].kind
	if entry.role != .Ordinary || (ekind != .Literal && ekind != .Fail && !(ps.entry == .Seeded && ekind == .Pass)) {
		return false
	}

	// Cycles (Kahn) and reachability over every possible edge.
	indeg: [MAX_STEPS]int
	for s in 0 ..< p.n_steps {
		e, n := possible_edges(p, u32(s))
		for k in 0 ..< n {
			indeg[e[k]] += 1
		}
	}
	queue: [MAX_STEPS]u32
	head, tail := 0, 0
	for s in 0 ..< p.n_steps {
		if indeg[s] == 0 {
			queue[tail] = u32(s)
			tail += 1
		}
	}
	for head < tail {
		s := queue[head]
		head += 1
		e, n := possible_edges(p, s)
		for k in 0 ..< n {
			indeg[e[k]] -= 1
			if indeg[e[k]] == 0 {
				queue[tail] = e[k]
				tail += 1
			}
		}
	}
	if tail != p.n_steps {
		return false
	}
	seen: [MAX_STEPS]bool
	stack: [MAX_STEPS]u32
	sp := 0
	stack[0] = p.entry
	sp = 1
	seen[p.entry] = true
	reached := 1
	for sp > 0 {
		sp -= 1
		s := stack[sp]
		e, n := possible_edges(p, s)
		for k in 0 ..< n {
			if !seen[e[k]] {
				seen[e[k]] = true
				reached += 1
				stack[sp] = e[k]
				sp += 1
			}
		}
	}
	return reached == p.n_steps
}
