package main

// ITF replay runner for odin/flowgraph/flowgraph.qnt.
//
// Trace text is untrusted data. Every name is decoded to an enum and every
// integer is range-checked against the model alphabet (at most 4 vertices and
// 3 edges); an unknown or out-of-range value is a decode fault with a fixed
// message, so a marker string never reaches a diagnostic or production code.
//
// Applying an action calls the production analyzer_init, analyzer_load and
// analyzer_pivot with decoded inputs only. Actual observables come from the
// production Analyzer and analyzer_report. Expected fields are decoded on
// their own, compared, and never written into the state. Load inputs are
// copied into a fixed array, so nothing borrowed from a trace row is kept
// across steps. The replay performs no I/O of its own besides reading traces.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import flowgraph ".."

STATE_VARS := [?]string {
	"op", "inN", "inEntry", "inEdges", "accepted", "phase", "n", "entry", "edgeCount",
	"k", "edges", "cells", "unreachable", "cyclic",
}
EDGE_FIELDS := [?]string{"src", "dst"}

MAX_N :: 4
MAX_EDGES :: 4 // the random model uses at most 3; named runs use 4

State :: struct {
	an:       flowgraph.Analyzer,
	accepted: bool, // the result of the last production call
	// Edges of the last accepted load, kept only for comparison with the
	// trace's retained `edges`. The analyzer itself does not keep them.
	edges:      [MAX_EDGES]flowgraph.Edge,
	edge_count: int,
}

Action_Init :: struct {}

Action_Load :: struct {
	n, entry: int,
	count:    int,
	edges:    [MAX_EDGES]flowgraph.Edge,
}

Action_Pivot :: struct {}

Action :: union {
	Action_Init,
	Action_Load,
	Action_Pivot,
}

Expected :: struct {
	accepted:    bool,
	phase:       flowgraph.Phase,
	n:           int,
	entry:       int,
	edge_count:  int,
	k:           int,
	edges:       [MAX_EDGES]flowgraph.Edge,
	retained:    int,
	cells:       []bool,
	unreachable: []int,
	cyclic:      []int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// A model integer in lo..=hi.
ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault(detail) }
	return x, nil
}

decode_edges :: proc(v: q.Value, out: ^[MAX_EDGES]flowgraph.Edge) -> (count: int, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) > MAX_EDGES { return 0, fault("edge list is longer than the model alphabet") }
	for entry, i in list {
		rec := q.expect_record(entry) or_return
		q.require_exact_fields(rec, EDGE_FIELDS[:]) or_return
		out[i].from = ranged(q.field_value(rec, "src"), 0, MAX_N - 1, "edge endpoint outside the model alphabet") or_return
		out[i].to = ranged(q.field_value(rec, "dst"), 0, MAX_N - 1, "edge endpoint outside the model alphabet") or_return
	}
	return len(list), nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return nil, e }
	op, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return nil, q.in_field(e_op, "op") }
	n, e_n := ranged(q.field_value(row, "inN"), 0, MAX_N, "input vertex count outside the model alphabet")
	if e_n != nil { return nil, q.in_field(e_n, "inN") }
	entry, e_e := ranged(q.field_value(row, "inEntry"), 0, MAX_N, "input entry outside the model alphabet")
	if e_e != nil { return nil, q.in_field(e_e, "inEntry") }
	load: Action_Load
	count, e_l := decode_edges(q.field_value(row, "inEdges"), &load.edges)
	if e_l != nil { return nil, q.in_field(e_l, "inEdges") }
	switch op {
	case "init", "pivot":
		if n != 0 || entry != 0 || count != 0 { return nil, fault("action carries load inputs") }
		if op == "init" { return Action_Init{}, nil }
		return Action_Pivot{}, nil
	case "load":
		load.n, load.entry, load.count = n, entry, count
		return load, nil
	}
	return nil, fault("unknown op")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	ok: bool
	r.phase, ok = reflect.enum_from_name(flowgraph.Phase, phase)
	if !ok { return r, fault("unknown phase") }
	r.n = ranged(q.field_value(row, "n"), 0, MAX_N, "vertex count outside the model alphabet") or_return
	r.entry = ranged(q.field_value(row, "entry"), 0, MAX_N, "entry outside the model alphabet") or_return
	r.edge_count = ranged(q.field_value(row, "edgeCount"), 0, MAX_EDGES, "edge count outside the model alphabet") or_return
	r.k = ranged(q.field_value(row, "k"), 0, MAX_N, "pivot count outside the model alphabet") or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	if op != "init" && op != "load" && op != "pivot" { return r, fault("unknown op") }

	r.retained = decode_edges(q.field_value(row, "edges"), &r.edges) or_return

	cells := q.expect_list(q.field_value(row, "cells")) or_return
	if len(cells) > MAX_N * MAX_N { return r, fault("matrix is larger than the model alphabet") }
	r.cells = q.alloc_slice(bool, len(cells), a) or_return
	for entry, i in cells {
		r.cells[i] = q.expect_bool(entry) or_return
	}
	r.unreachable = decode_indices(q.field_value(row, "unreachable"), a) or_return
	r.cyclic = decode_indices(q.field_value(row, "cyclic"), a) or_return
	return
}

decode_indices :: proc(v: q.Value, a: mem.Allocator) -> (out: []int, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) > MAX_N { return nil, fault("index list is longer than the model alphabet") }
	out = q.alloc_slice(int, len(list), a) or_return
	for entry, i in list {
		out[i] = ranged(entry, 0, MAX_N - 1, "index outside the model alphabet") or_return
	}
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if _, ok := action.(Action_Init); !ok { return false }
	flowgraph.analyzer_init(&s.an)
	s.accepted = true
	s.edges, s.edge_count = {}, 0
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	switch act in action {
	case Action_Init:
		return false // init is only valid as the first state
	case Action_Load:
		edges := act.edges // a copy: `act` is the decoded action
		s.accepted = flowgraph.analyzer_load(&s.an, act.n, act.entry, edges[:act.count])
			if s.accepted { s.edges, s.edge_count = edges, act.count }
	case Action_Pivot:
		s.accepted = flowgraph.analyzer_pivot(&s.an)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	an := &s.an
	// Active matrix cells, row-major, copied out of the production analyzer.
	cells := make([]bool, an.n * an.n, context.temp_allocator)
	for i in 0 ..< an.n {
		for j in 0 ..< an.n {
			cells[i * an.n + j] = an.r[i][j]
		}
	}
	unreachable, cyclic: [flowgraph.MAX_STEPS]int
	nu, nc := flowgraph.analyzer_report(an, unreachable[:], cyclic[:])

	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "phase", expected.phase, an.phase) && ok
	ok = q.check_field(diffs, "n", expected.n, an.n) && ok
	ok = q.check_field(diffs, "entry", expected.entry, an.entry) && ok
	ok = q.check_field(diffs, "edgeCount", expected.edge_count, an.edge_count) && ok
	ok = q.check_field(diffs, "k", expected.k, an.k) && ok
	want_edges := expected.edges // a copy, so it can be sliced
	ok = q.check_list(diffs, "edges", want_edges[:expected.retained], s.edges[:s.edge_count]) && ok
	ok = q.check_list(diffs, "cells", expected.cells, cells) && ok
	ok = q.check_list(diffs, "unreachable", expected.unreachable, unreachable[:nu]) && ok
	ok = q.check_list(diffs, "cyclic", expected.cyclic, cyclic[:nc]) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch _ in action {
	case Action_Init:  return "init"
	case Action_Load:  return "load"
	case Action_Pivot: return "pivot"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "flowgraph",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
