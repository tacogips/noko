#+build darwin
package runhost

// Typed entry for the local instance commands
// (docs/migration/noko-local-instance-execution.md). The caller supplies the
// saved selected bytes and their digests. Execution, cancellation and
// observation are the ordinary `workflow run`, `workflow cancel` and confirmed
// receipt paths over one private per-session store root. No agent, question,
// grant or second driver exists here.

import fr "../flowrun"
import "core:mem"

Pinned_Run :: struct {
	root:               string,
	run_id:             u64,
	source:             []u8, // borrowed for the call
	revision, instance: [32]u8,
	ctx:                rawptr,
	// Called once, after the journal and its first receipt are published and
	// before any dispatch.
	journaled:          proc(ctx: rawptr),
}

// What the saved state of one run confirms.
Pinned_End :: enum u8 {
	Unstarted, // no journal exists
	Unconfirmed, // a journal exists without confirmed terminal evidence
	Completed,
	Failed,
	Cancelled,
}

Pinned_Cancel :: enum u8 {
	Requested, // a live owner holds the run and the marker is placed
	Settled, // the saved state is terminal, read it with pinned_observe
	Unavailable, // no journal or a busy store, nothing was written
	Failed,
}

// The digests of a source these commands can run. Agents, questions and every
// other admission the ordinary compute path refuses answer false.
pinned_digests :: proc(source: []u8, a: mem.Allocator) -> (revision, instance: [32]u8, ok: bool) {
	ad, qplan, code := admit_or_question(source, false, a)
	defer {
		admitted_release(&ad)
		question_release(&qplan)
	}
	if len(code) != 0 || qplan != nil || admitted_plan(&ad).agents != 0 { return }
	return ad.revision, ad.instance, true
}

@(private)
Pinned_Context :: struct {
	run: Pinned_Run,
}

@(private)
pinned_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	source := (^Pinned_Context)(ctx).run.source
	buffer, err := make([]u8, len(source), a)
	if err != nil { return {status = .Out_Of_Memory} }
	copy(buffer, source)
	return {status = .Ok, bytes = buffer, backing = buffer}
}

@(private)
pinned_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
	run := (^Pinned_Context)(ctx).run
	if point == .After_Create && run.journaled != nil { run.journaled(run.ctx) }
}

// Run the saved bytes to a settled state and report only confirmed evidence.
pinned_execute :: proc(run: Pinned_Run, a: mem.Allocator) -> Pinned_End {
	revision, instance, ok := pinned_digests(run.source, a)
	if !ok || revision != run.revision || instance != run.instance { return .Unstarted }
	state := Pinned_Context{run = run}
	platform := native_platform()
	platform.ctx = &state
	platform.snapshot = pinned_snapshot
	platform.barrier = pinned_barrier
	req := Request{op = .Run, verb = operation_name(.Run), root = run.root, run_id = run.run_id,
		file = "selected", max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	out: Report
	_ = execute(req, platform, a, &out)
	return pinned_observe(run.root, run.run_id, run.revision, run.instance)
}

// True when the journal directory of the run certainly or possibly exists.
@(private)
pinned_journal :: proc(root: string, run_id: u64) -> (exists, uncertain: bool) {
	root_fd, _, _, reason := walk_root(root)
	if reason == .Missing { return false, false }
	if reason != .None { return false, true }
	defer close_fd(root_fd)
	name := id_hex(run_id)
	return entry_exists(root_fd, string(name[:]))
}

// True only when the journal directory certainly exists.
pinned_journaled :: proc(root: string, run_id: u64) -> bool {
	exists, uncertain := pinned_journal(root, run_id)
	return exists && !uncertain
}

// Read only. A terminal answer needs the receipt, the journal head and chain,
// the definition digest and the plan instance pin to agree.
pinned_observe :: proc(root: string, run_id: u64, revision, instance: [32]u8) -> Pinned_End {
	exists, uncertain := pinned_journal(root, run_id)
	if uncertain { return .Unconfirmed }
	if !exists { return .Unstarted }
	receipt, reason := session_read(root, run_id)
	if reason != .None { return .Unconfirmed }
	info, ok := decode_binding_info(receipt.binding[:])
	if !ok || info.version != .Plan_1 || info.header.identity.definition != revision || !binding_policy_ok(info, instance) {
		return .Unconfirmed
	}
	#partial switch receipt.terminal.cause {
	case .None: return .Unconfirmed
	case .Succeeded: return .Completed
	case .Cancelled: return .Cancelled
	}
	return .Failed
}

pinned_cancel :: proc(root: string, run_id: u64, a: mem.Allocator) -> Pinned_Cancel {
	exists, uncertain := pinned_journal(root, run_id)
	if uncertain || !exists { return .Unavailable }
	req := Request{op = .Cancel, verb = operation_name(.Cancel), root = root, run_id = run_id}
	out: Report
	_ = execute(req, native_platform(), a, &out)
	#partial switch out.kind {
	case .Pending_Cancel: return .Requested
	case .View_Report: return .Settled if out.view.has_terminal else .Failed
	}
	code := report_code(&out)
	if len(code) >= 4 && code[:4] == "busy" { return .Unavailable }
	return .Failed
}
