#+build darwin
package runhost

// Typed entry for the local instance commands
// (docs/migration/noko-local-instance-execution.md). The caller supplies the
// saved selected bytes and their digests. Execution, cancellation and
// observation are the ordinary `workflow run`, `workflow cancel` and confirmed
// receipt paths over one private per-session store root. No agent, question,
// grant or second driver exists here.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"

Pinned_Run :: struct {
	root:               string,
	parent:             Instance_Root_Pin,
	run_id:             u64,
	source:             []u8, // borrowed for the call
	revision, instance: [32]u8,
	ctx:                rawptr,
	// Called once, after the journal and its first receipt are published and
	// before any dispatch.
	journaled:          proc(ctx: rawptr),
	live:               Launch_Live_Proc, // optional foreground custody check
}

// The private instance store that owns a per-session root. A zero value is
// for callers that supply a standalone run root.
Instance_Root_Pin :: struct {
	device, inode: u64,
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
	Failed, // also: the saved run is not the selected plan, nothing was written
}

// The selected plan of one instance.
Plan_Pin :: struct {
	revision, instance: [32]u8,
}

// Only the ordinary Plan_1 binding of exactly this run, definition and
// instance matches. The policy digest of that version binds the instance.
@(private)
selected_plan_matches :: proc(info: Binding_Info, run_id: u64, pin: Plan_Pin) -> bool {
	return info.version == .Plan_1 && info.header.identity.run_id == run_id &&
		info.header.identity.definition == pin.revision && binding_policy_ok(info, pin.instance)
}

// Whether a request may act on these binding bytes. A request without a
// selected plan acts on any.
@(private)
selected_binding_ok :: proc(req: Request, binding: []u8) -> bool {
	pin, selected := req.selected.?
	if !selected {return true}
	info, ok := decode_binding_info(binding)
	return ok && selected_plan_matches(info, req.run_id, pin)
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

@(private)
pinned_signalled :: proc(ctx: rawptr) -> bool {
	run := (^Pinned_Context)(ctx).run
	return (run.live != nil && !run.live(run.ctx)) || fr.native_signalled()
}

@(private)
pinned_before_create :: proc(ctx: rawptr, device, inode: u64) -> bool {
	return !pinned_signalled(ctx)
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
	if run.live != nil {
		platform.signalled = pinned_signalled
		platform.before_create = pinned_before_create
	}
	req := Request{op = .Run, verb = operation_name(.Run), root = run.root, run_id = run.run_id,
		file = "selected", max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	out: Report
	_ = execute_with_host(req, platform, nil, a, &out, nil, instance_parent = run.parent)
	return pinned_terminal(run.root, run.run_id, run.revision, run.instance, run.parent).end
}

// True when the journal directory of the run certainly or possibly exists.
@(private)
pinned_journal :: proc(root: string, run_id: u64, parent: Instance_Root_Pin = {}) -> (exists, uncertain: bool) {
	root_fd, _, _, reason := walk_instance_root(root, parent)
	if reason == .Missing { return false, false }
	if reason != .None { return false, true }
	defer close_fd(root_fd)
	name := id_hex(run_id)
	return entry_exists(root_fd, string(name[:]))
}

// True only when the journal directory certainly exists.
pinned_journaled :: proc(root: string, run_id: u64, parent: Instance_Root_Pin = {}) -> bool {
	exists, uncertain := pinned_journal(root, run_id, parent)
	return exists && !uncertain
}

// Every terminal fact of one run, all from the same confirmed receipt. cause,
// revision and chain are zero unless end is a terminal one.
Pinned_Terminal :: struct {
	end:      Pinned_End,
	cause:    rs.Cause,
	revision: u64,
	chain:    [32]u8,
}

@(private)
pinned_end :: proc(cause: rs.Cause) -> Pinned_End {
	#partial switch cause {
	case .None: return .Unconfirmed
	case .Succeeded: return .Completed
	case .Cancelled: return .Cancelled
	}
	return .Failed
}

// Read only. A terminal answer needs the receipt, the journal head and chain,
// the definition digest and the plan instance pin to agree. One confirmed read
// answers all of it, so a caller needs no second read for the receipt facts.
pinned_terminal :: proc(root: string, run_id: u64, revision, instance: [32]u8, parent: Instance_Root_Pin = {}) -> Pinned_Terminal {
	return pinned_confirm(root, run_id, {revision, instance}, nil, nil, parent = parent)
}

// The observer sees each frame of the one confirmed walk, as in session_read.
@(private)
pinned_confirm :: proc(root: string, run_id: u64, pin: Plan_Pin, observe: st.Observer, observe_ctx: rawptr, why: ^st.Reason = nil, parent: Instance_Root_Pin = {}) -> Pinned_Terminal {
	if why != nil {why^ = .None}
	exists, uncertain := pinned_journal(root, run_id, parent)
	if uncertain {
		if why != nil {why^ = .IO}
		return {end = .Unconfirmed}
	}
	if !exists {
		if why != nil {why^ = .Missing}
		return {end = .Unstarted}
	}
	receipt, reason := session_read_observed(root, run_id, observe, observe_ctx, instance_parent = parent)
	if reason != .None {
		if why != nil {why^ = .Bad_Result if reason == .Missing else reason}
		return {end = .Unconfirmed}
	}
	info, ok := decode_binding_info(receipt.binding[:])
	if !ok || !selected_plan_matches(info, run_id, pin) {
		if why != nil {why^ = .Identity_Mismatch}
		return {end = .Unconfirmed}
	}
	end := pinned_end(receipt.terminal.cause)
	if end == .Unconfirmed {
		if why != nil {why^ = .Incomplete}
		return {end = .Unconfirmed}
	}
	return {end, receipt.terminal.cause, receipt.revision, receipt.chain}
}

// pinned_terminal for callers that only need the end.
pinned_observe :: proc(root: string, run_id: u64, revision, instance: [32]u8) -> Pinned_End {
	return pinned_terminal(root, run_id, revision, instance).end
}

// Cancels whatever run the id names. Callers that selected a plan use
// pinned_cancel_checked.
pinned_cancel :: proc(root: string, run_id: u64, a: mem.Allocator) -> Pinned_Cancel {
	return cancel_request(root, run_id, nil, native_platform(), a)
}

// pinned_cancel bound to the selected plan. Both pins travel with the request
// and are compared with the binding under the owner and before the busy
// marker, so a run of another definition or instance under the same id is
// left untouched.
pinned_cancel_checked :: proc(root: string, run_id: u64, revision, instance: [32]u8, a: mem.Allocator, parent: Instance_Root_Pin = {}) -> Pinned_Cancel {
	return cancel_request(root, run_id, Plan_Pin{revision, instance}, native_platform(), a, parent)
}

// Acknowledge the checked marker without waiting for the live owner to exit.
// A free owner lock still takes the ordinary checked settlement path.
pinned_request_cancel :: proc(root: string, run_id: u64, revision, instance: [32]u8, a: mem.Allocator, parent: Instance_Root_Pin) -> Pinned_Cancel {
	if parent.inode == 0 {return .Unavailable}
	return cancel_request(root, run_id, Plan_Pin{revision, instance}, native_platform(), a, parent, request_only = true)
}

@(private)
cancel_request :: proc(root: string, run_id: u64, selected: Maybe(Plan_Pin), platform: Platform, a: mem.Allocator,
	parent: Instance_Root_Pin = {}, request_only := false) -> Pinned_Cancel {
	exists, uncertain := pinned_journal(root, run_id, parent)
	if uncertain || !exists { return .Unavailable }
	req := Request{op = .Cancel, verb = operation_name(.Cancel), root = root, run_id = run_id, selected = selected}
	out: Report
	_ = execute_with_host(req, platform, nil, a, &out, nil, instance_parent = parent, request_cancel_only = request_only)
	if request_only && out.cleanup_failed {return .Failed}
	#partial switch out.kind {
	case .Pending_Cancel: return .Requested
	case .View_Report: return .Settled if out.view.has_terminal else .Failed
	}
	code := report_code(&out)
	if len(code) >= 4 && code[:4] == "busy" { return .Unavailable }
	return .Failed
}

// Checked journal presence for a desktop link. A decoded, committed running
// journal can be shown while the terminal outcome remains unresolved.
desktop_pinned_receipt :: proc(root: string, id: u64, pin: Plan_Pin) -> (Pinned_Terminal, bool) {
	why: st.Reason
	terminal := pinned_confirm(root, id, pin, nil, nil, &why)
	return terminal, why == .None || why == .Incomplete
}
