package flowgraph

// The one read decision shared by inspect and the GraphQL service
// (planhost design.md "Composition and lifetime" 2). Executable
// (versioned) input is compiled and admitted exactly once through
// planhost.open and projected into numeric rows; unversioned input keeps
// the legacy topology preview. There is no fallback from executable to
// preview on any compiler or admission failure.

import "core:mem"
import fp "../flowplan"
import ph "../planhost"

Mode :: enum u8 {
	Plain,
	Strict,
}

Diag_Kind :: enum u8 {
	Unreachable,
	Cyclic,
}

// By-value diagnostic plus caller-owned formatting storage. Reset on
// entry to read_view. In plain mode n stays 0 and describe is never
// called; in strict mode a non-static diagnostic is formatted here.
Detail :: struct {
	diag: fp.Diagnostic,
	buf:  [8192]u8,
	n:    int,
}

Read_Result :: struct {
	executable:  bool,
	has_digests: bool,
	revision:    [32]u8,
	instance:    [32]u8,
	max_issues:  int,
	entry:       int,
	node_count:  int,
	step_count:  int,
	edge_count:  int,
	diag_count:  int,
	node_steps:  [MAX_NODES]int,
	step_node:   [MAX_STEPS]int,
	edge_from:   [MAX_TRANSITIONS]int,
	edge_to:     [MAX_TRANSITIONS]int,
	diag_kind:   [2 * MAX_STEPS]Diag_Kind,
	diag_step:   [2 * MAX_STEPS]int,
	preview_buf: []u8, // caller-provided, preview only; nil omits rendering
	preview_n:   int,
}

// First-match compact conversion of design.md's table, in listed order.
compact_code :: proc "contextless" (d: fp.Diagnostic) -> Code {
	if d.code == .None { return .None }
	if d.code == .Out_Of_Memory { return .Out_Of_Memory }
	if d.code == .Internal { return .Internal }
	if d.phase == .Syntax && d.code == .Invalid_Json { return .Invalid_Json }
	if d.phase == .Syntax && d.code == .Limit { return .Limit }
	if d.code == .Denied { return .Denied }
	if d.phase == .Schema || d.phase == .Resolution || d.phase == .Graph { return .Invalid_Plan }
	return .Internal
}

reset_detail :: proc "contextless" (d: ^Detail) {
	d.diag = {}
	d.n = 0
}

// Convert detail.diag to a compact code, formatting strict non-static
// diagnostics into the detail buffer first. Formatting failure yields
// Internal with a zero length.
finish_detail :: proc(d: ^Detail, mode: Mode) -> Code {
	c := compact_code(d.diag)
	d.n = 0
	if mode != .Strict { return c }
	if _, is_static := ph.static_code(d.diag); is_static { return c }
	n, ok := ph.describe(d.diag, d.buf[:])
	if !ok { return .Internal }
	d.n = n
	return c
}

// Format the synthesized Syntax Limit (strict excess-byte refusal).
strict_limit_detail :: proc(d: ^Detail) -> Code {
	reset_detail(d)
	d.diag = ph.limit_diagnostic()
	return finish_detail(d, .Strict)
}

// Decoded top-level key presence test over already-validated JSON:
// structure and skip_value only, never a substring scan. Any present
// `format` key, whatever its value, position or repetition, makes the
// input executable.
has_format_key :: proc "contextless" (data: []u8) -> bool {
	d := data
	p := skip_ws(d, 0)
	if p >= len(d) || d[p] != '{' { return false }
	q, empty := open_object(d, p)
	p = q
	for !empty {
		k, vp := read_member(d, p)
		if key_is(&k, "format") { return true }
		p = skip_value(d, vp)
		p, empty = next_member(d, p)
	}
	return false
}

@(private)
run_analysis :: proc(res: ^Read_Result, a: mem.Allocator, entry, n: int, edges: []Edge, unreachable, cyclic: []int) -> (nu, nc: int, code: Code) {
	an, err := new(Analyzer, a)
	if err != nil { return 0, 0, .Out_Of_Memory }
	defer free(an, a)
	analyzer_init(an)
	if !analyzer_load(an, n, entry, edges) { return 0, 0, .Internal }
	for analyzer_pivot(an) {}
	nu, nc = analyzer_report(an, unreachable, cyclic)
	k := 0
	for i in 0 ..< nu {
		res.diag_kind[k] = .Unreachable
		res.diag_step[k] = unreachable[i]
		k += 1
	}
	for i in 0 ..< nc {
		res.diag_kind[k] = .Cyclic
		res.diag_step[k] = cyclic[i]
		k += 1
	}
	res.diag_count = nu + nc
	return nu, nc, .None
}

@(private)
read_executable :: proc(data: []u8, mode: Mode, check_agent: bool, res: ^Read_Result, detail: ^Detail, a: mem.Allocator) -> Code {
	caps := ph.local_caps(check_agent)
	plan, diag := ph.open(data, nil, caps, a)
	if diag.code != .None {
		detail.diag = diag
		return finish_detail(detail, mode)
	}
	defer fp.release(&plan)
	view: ph.View
	if diag = ph.project(&plan, &view); diag.code != .None {
		detail.diag = diag
		return finish_detail(detail, mode)
	}
	res.executable = true
	res.has_digests = true
	res.revision, res.instance = view.revision, view.instance
	res.max_issues = int(view.max_issues)
	res.entry = int(view.entry)
	res.node_count = int(view.node_count)
	res.step_count = int(view.step_count)
	res.edge_count = int(view.edge_count)
	for i in 0 ..< view.node_count {
		res.node_steps[i] = int(view.node_steps[i])
	}
	for i in 0 ..< view.step_count {
		res.step_node[i] = int(view.step_node[i])
	}
	edges: [ph.MAX_PAIRS]Edge
	for i in 0 ..< view.edge_count {
		res.edge_from[i] = int(view.edge_from[i])
		res.edge_to[i] = int(view.edge_to[i])
		edges[i] = Edge{int(view.edge_from[i]), int(view.edge_to[i])}
	}
	unreachable_arr, cyclic_arr: [MAX_STEPS]int
	_, _, code := run_analysis(res, a, res.entry, res.step_count, edges[:res.edge_count], unreachable_arr[:], cyclic_arr[:])
	if code == .Out_Of_Memory {
		clear_result(res)
		detail.diag = {code = .Out_Of_Memory, phase = .Execution}
		return finish_detail(detail, mode)
	}
	if code != .None {
		clear_result(res)
		detail.diag = {code = .Internal, phase = .Execution}
		return finish_detail(detail, mode)
	}
	return .None
}

// Fail closed: no partially populated rows may escape a failed read
// (design.md "Projection and bounds" / strict reporting rule 1).
// The caller-owned preview buffer pointer is preserved.
clear_result :: proc "contextless" (res: ^Read_Result) {
	pb := res.preview_buf
	res^ = {}
	res.preview_buf = pb
}

@(private)
read_preview :: proc(data: []u8, res: ^Read_Result, a: mem.Allocator) -> Code {
	ws, werr := new(Workspace, a)
	if werr != nil { return .Out_Of_Memory }
	defer free(ws, a)
	arena, aerr := make([]u8, len(data), a)
	if aerr != nil { return .Out_Of_Memory }
	defer delete(arena, a)

	pr := Projector{d = data, arena = arena, ws = ws}
	if c := project_root(&pr); c != .None { return c }
	entry, c := check_graph(&pr)
	if c != .None { return c }

	res.entry = entry
	res.node_count = ws.n_nodes
	res.step_count = ws.n_steps
	res.edge_count = ws.n_trans
	res.max_issues = 0
	for i in 0 ..< ws.n_steps {
		idx := find_span(&pr, ws.nodes[:ws.n_nodes], ws.steps[i].node)
		if idx < 0 { return .Missing_Node }
		res.step_node[i] = idx
		res.node_steps[idx] += 1
	}
	for i in 0 ..< ws.n_trans {
		res.edge_from[i] = ws.edges[i].from
		res.edge_to[i] = ws.edges[i].to
	}
	unreachable_arr, cyclic_arr: [MAX_STEPS]int
	nu, nc, code := run_analysis(res, a, entry, ws.n_steps, ws.edges[:ws.n_trans], unreachable_arr[:], cyclic_arr[:])
	if code != .None { return code }
	if res.preview_buf != nil {
		n, ok := render_line(res.preview_buf, &pr, entry, unreachable_arr[:nu], cyclic_arr[:nc])
		if !ok { return .Limit } // unreachable: 33,604 < 36,864
		res.preview_n = n
	}
	return .None
}

// The single read decision. `res.preview_buf` (optional, preview only)
// is preserved across the call; everything else in res is reset.
read_view :: proc(data: []u8, mode: Mode, check_agent: bool, res: ^Read_Result, detail: ^Detail, a: mem.Allocator) -> Code {
	pb := res.preview_buf
	res^ = {}
	res.preview_buf = pb
	reset_detail(detail)
	if len(data) > MAX_INPUT_BYTES {
		detail.diag = ph.limit_diagnostic()
		return finish_detail(detail, mode)
	}
	executable := mode == .Strict
	if mode == .Plain {
		if scan_json(data) != .None {
			// Malformed or over-depth bytes cannot enter preview;
			// open decides the first fault.
			executable = true
		} else if has_format_key(data) {
			executable = true
		}
	}
	if executable {
		code := read_executable(data, mode, check_agent, res, detail, a)
		if code != .None { clear_result(res) }
		return code
	}
	code := read_preview(data, res, a)
	if code != .None { clear_result(res) }
	return code
}

@(private)
render_summary :: proc(res: ^Read_Result, out: []u8, full: bool) -> (int, bool) {
	w := Writer{buf = out}
	rev, inst: [64]u8
	if !ph.hex32(rev[:], res.revision) || !ph.hex32(inst[:], res.instance) { return 0, false }
	put_str(&w, "{\"revision\":\"")
	put(&w, rev[:])
	put_str(&w, "\",\"instance\":\"")
	put(&w, inst[:])
	put_str(&w, "\",\"maxIssues\":")
	put_uint(&w, res.max_issues)
	if full {
		put_str(&w, ",\"entryStep\":")
		put_uint(&w, res.entry)
		put_str(&w, ",\"nodeCount\":")
		put_uint(&w, res.node_count)
		put_str(&w, ",\"stepCount\":")
		put_uint(&w, res.step_count)
		put_str(&w, ",\"dependencyCount\":")
		put_uint(&w, res.edge_count)
		put_str(&w, ",\"diagnosticCount\":")
		put_uint(&w, res.diag_count)
	}
	put_str(&w, "}\n")
	return w.n, !w.over
}
