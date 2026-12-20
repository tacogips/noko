package runhost

// Durable local workflow commands (design.md). runhost composes runstore
// (st), runstate (rs) and flowrun (fr); it owns no second scheduler, journal
// or grant model. The only executable head is the validated journal under
// one live store owner, and a physical start happens only by consuming a
// one-use Right minted from that owner's acknowledged Dispatch commit.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"

Operation :: enum u8 {
	Run,
	Status,
	Cancel,
	Resume,
}

HELP_RUN    :: "usage: noko workflow run --store ROOT --run-id ID [--max-steps N] [--deadline-ms N] [GRANT] FILE\n"
HELP_STATUS :: "usage: noko workflow status --store ROOT --run-id ID\n"
HELP_CANCEL :: "usage: noko workflow cancel --store ROOT --run-id ID\n"
HELP_RESUME :: "usage: noko workflow resume --store ROOT --run-id ID [GRANT]\n"

BINDING_MAGIC :: "NOKOHST1"
BINDING_BYTES :: 232
POLICY_PREFIX :: "noko-local-v1/runhost-1/claude-code/deny-all/no-tools"

// Pure argv result. Strings borrow argv; nothing is opened by parsing.
Request :: struct {
	op:          Operation,
	verb:        string, // "run" | "status" | "cancel" | "resume"
	root:        string,
	run_id:      u64,
	file:        string, // Run only
	max_steps:   u32, // Run only
	deadline_ms: u64, // Run only
	has_grant:   bool,
	grant:       fr.Grant,
}

Parse_Kind :: enum u8 {
	Ok,
	Help,
	Usage,
}

parse :: proc(verb: string, tail: []string) -> (Request, Parse_Kind) {
	return parse_request(verb, tail)
}

operation_name :: proc "contextless" (op: Operation) -> string {
	switch op {
	case .Run: return "run"
	case .Status: return "status"
	case .Cancel: return "cancel"
	case .Resume: return "resume"
	}
	return "run"
}

help_text :: proc "contextless" (op: Operation) -> string {
	switch op {
	case .Run: return HELP_RUN
	case .Status: return HELP_STATUS
	case .Cancel: return HELP_CANCEL
	case .Resume: return HELP_RESUME
	}
	return HELP_RUN
}

// One-use launch permission. Minted privately only from an acknowledged
// Dispatch commit by this acquisition; spent before the physical start.
Right :: struct {
	key:               rs.Key,
	owner_token:       u64,
	slot_generation:   u64,
	dispatch_revision: u64,
	spent:             bool,
	present:           bool,
}

// Trusted observation for consume_start, sampled immediately before start.
Start_Observation :: struct {
	live_key:          rs.Key,
	has_live:          bool,
	dispatch_revision: u64,
	owner_ok:          bool,
	has_authority:     bool,
	cancelled:         bool,
	clock_ok:          bool,
	remaining_ok:      bool,
	terminal:          bool,
}

// Captured at issue; never reconstructed authority from a reply's slot.
Envelope :: struct {
	slot_generation:   u64,
	owner_token:       u64,
	key:               rs.Key,
	dispatch_revision: u64,
}

// Live slot view used by matches_reply (value comparison only).
Slot :: struct {
	generation:       u64,
	owner_token:      u64,
	right:            Right,
	reply_outstanding: bool,
	in_use:           bool,
}

View :: struct {
	identity:        rs.Identity,
	revision:        u64,
	digest:          st.Digest,
	used:            u32,
	highest_attempt: u64,
	active:          [2]rs.Active,
	active_count:    int,
	receipts:        [256]rs.Receipt,
	receipt_count:   int,
	terminal:        rs.Terminal,
	has_terminal:    bool,
}

Report_Kind :: enum u8 {
	None,
	Error,
	Pending_Cancel,
	View_Report,
	Structural_Report,
}

Report :: struct {
	kind:       Report_Kind,
	code:       [80]u8,
	code_len:   int,
	verb:       string,
	op:         Operation,
	view:       View,
	summary:    st.Summary, // Structural_Report only
	has_unknown: bool,
	unknown_id: u64,
	unknown_prev_rev: u64,
	unknown_prev_digest: st.Digest,
	unknown_has_prev: bool,
	unknown_prop_rev: u64,
	unknown_prop_digest: st.Digest,
	unknown_resolution: st.Resolution,
	has_resolution: bool,
}

// Named coordinator boundaries a test-only barrier may observe (or, in
// a crash driver, stop at). Production binds no barrier; barriers
// observe committed state and never select an outcome.
Barrier_Point :: enum u8 {
	After_Create,
	After_Reserve,
	After_Dispatch,
	After_Result_Sync,
	After_Receipt_Commit,
	Before_Initial_Receipt,
}

// Borrowed effect context. Production binds the native Darwin operations;
// tests inject deterministic clocks, writes and snapshots without selecting
// outcomes at any barrier.
Platform :: struct {
	ctx:        rawptr,
	snapshot:   proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot,
	write:      proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool,
	arm:        proc(ctx: rawptr) -> bool,
	disarm:     proc(ctx: rawptr),
	signalled:  proc(ctx: rawptr) -> bool,
	wait_ms:    proc(ctx: rawptr, ms: u64),
	now_ms:     proc(ctx: rawptr) -> (ms: u64, ok: bool),
	boot_uuid:  proc(ctx: rawptr) -> (uuid: [16]u8, ok: bool),
	barrier:    proc(ctx: rawptr, point: Barrier_Point),
}

report_error :: proc "contextless" (out: ^Report, code: string) {
	out.kind = .Error
	out.code_len = 0
	for i in 0 ..< min(len(code), len(out.code)) {
		out.code[i] = code[i]
		out.code_len += 1
	}
}

report_code :: proc(out: ^Report) -> string {
	if out == nil || out.code_len <= 0 {
		return "internal"
	}
	return string(out.code[:out.code_len])
}
