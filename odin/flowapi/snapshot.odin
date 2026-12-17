package flowapi

// Building the immutable view. The snapshot is frozen from the single
// flowgraph.read_view decision over one captured byte slice: versioned
// input arrives as admitted numeric rows with digests, unversioned input
// as legacy preview rows. There is no second JSON cursor and no line
// comparison here. Only fixed-capacity numeric rows survive; no string
// from the input is retained.

import "core:mem"
import fg "../flowgraph"

DIAG_MAX :: 2 * fg.MAX_STEPS

Diag_Code :: enum u8 {
	Unreachable,
	Cyclic,
}

Snapshot :: struct {
	node_count:  int,
	step_count:  int,
	edge_count:  int,
	diag_count:  int,
	entry:       int,
	// Executable snapshots only; previews report empty digests and 0.
	has_digests: bool,
	revision:    [32]u8,
	instance:    [32]u8,
	max_issues:  int,
	node_steps:  [fg.MAX_NODES]int, // steps that reference each node
	step_node:   [fg.MAX_STEPS]int,
	edge_from:   [fg.MAX_TRANSITIONS]int,
	edge_to:     [fg.MAX_TRANSITIONS]int,
	diag_code:   [DIAG_MAX]Diag_Code,
	diag_step:   [DIAG_MAX]int,
}

Build_Error :: enum u8 {
	None,
	Out_Of_Memory,
	Rejected, // flowgraph refused the bytes; see the returned code
	Mismatch, // retained for callers; read_view never produces it
}

@(private)
snapshot_from_result :: proc(res: ^fg.Read_Result, out: ^Snapshot) {
	out^ = {}
	out.node_count = res.node_count
	out.step_count = res.step_count
	out.edge_count = res.edge_count
	out.diag_count = res.diag_count
	out.entry = res.entry
	out.has_digests = res.has_digests
	out.revision = res.revision
	out.instance = res.instance
	out.max_issues = res.max_issues
	for i in 0 ..< res.node_count {
		out.node_steps[i] = res.node_steps[i]
	}
	for i in 0 ..< res.step_count {
		out.step_node[i] = res.step_node[i]
	}
	for i in 0 ..< res.edge_count {
		out.edge_from[i] = res.edge_from[i]
		out.edge_to[i] = res.edge_to[i]
	}
	for i in 0 ..< res.diag_count {
		out.diag_code[i] = .Cyclic if res.diag_kind[i] == .Cyclic else .Unreachable
		out.diag_step[i] = res.diag_step[i]
	}
}

// Validate and freeze `data` into `out` (a caller-owned final address)
// under an explicit mode, propagating the by-value detail to the caller.
// On any failure `out` is zeroed and nothing is retained.
build_snapshot_ex :: proc(data: []u8, out: ^Snapshot, mode: fg.Mode, check_agent: bool, detail: ^fg.Detail, a: mem.Allocator) -> (err: Build_Error, code: fg.Code) {
	out^ = {}
	local_detail: fg.Detail
	d := detail
	if d == nil { d = &local_detail }
	res: fg.Read_Result
	code = fg.read_view(data, mode, check_agent, &res, d, a)
	if code == .Out_Of_Memory {
		out^ = {}
		return .Out_Of_Memory, .None
	}
	if code != .None {
		out^ = {}
		return .Rejected, code
	}
	snapshot_from_result(&res, out)
	return .None, .None
}

// Plain default: preview for unversioned input, admission for versioned.
build_snapshot :: proc(data: []u8, out: ^Snapshot, a: mem.Allocator) -> (err: Build_Error, code: fg.Code) {
	return build_snapshot_ex(data, out, .Plain, false, nil, a)
}
