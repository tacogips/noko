#+build darwin
package runhost

// Narrow local execution of one prepared, grant-free intent for
// `noko node run` (docs/migration/noko-single-node-execution.md). It reuses the
// launch snapshot check and the before-create hook of the ordinary execute()
// path. It is not an authenticated GraphQL borrow and uses no launch gate.
// The caller arms and disarms signals, so a signal received before the run
// starts stays observed.

import fr "../flowrun"
import "core:mem"

// Measured under the live store owner, after both entries were found absent.
Standalone_Facts :: struct {
	bytes_unchanged, root_unchanged, no_grant, cancelled: bool,
}

// The one-use decision of the caller. False creates nothing.
Standalone_Admit :: #type proc(ctx: rawptr, facts: Standalone_Facts) -> bool

Standalone_Report :: struct {
	started:    bool,   // the durable create claimed the run entry
	confirmed:  bool,   // the saved receipt was read back and matches
	revision:   u64,
	cause:      string, // static CLI cause name of the confirmed terminal
	// The receipt that was read back, meaningful only when confirmed. The export
	// and the last read must find this very one.
	receipt:    Receipt_Data,
	// same_revision covers the chain digest of that revision.
	same_run, same_definition, same_revision, same_terminal: bool,
	out_of_memory: bool,
}

@(private)
Standalone_Run :: struct {
	admit:   Standalone_Admit,
	ctx:     rawptr,
	started: bool,
}

@(private)
standalone_active: ^Standalone_Run

@(private)
standalone_before_create :: proc(ctx: rawptr, device, inode: u64) -> bool {
	l := launch_active
	s := standalone_active
	if l == nil || s == nil || s.admit == nil { return false }
	req := l.intent.req
	return s.admit(s.ctx, {
		bytes_unchanged = launch_file_unchanged(l),
		root_unchanged = device == l.intent.device && inode == l.intent.inode,
		no_grant = !req.has_grant && !req.profile_mode && len(req.allow_model) == 0,
		cancelled = fr.native_signalled(),
	})
}

@(private)
standalone_after_create :: proc(ctx: rawptr) {
	if standalone_active != nil { standalone_active.started = true }
}

@(private)
standalone_keep_armed :: proc(ctx: rawptr) -> bool { return true }

@(private)
standalone_keep_signals :: proc(ctx: rawptr) {}

// Test seam. It runs after the execution and before the reload, nil in
// production, so tests can remove or replace saved state at that moment.
standalone_after_execute: proc(ctx: rawptr)
standalone_after_execute_ctx: rawptr

standalone_execute :: proc(intent: ^Launch_Intent, admit: Standalone_Admit, ctx: rawptr, a: mem.Allocator) -> (report: Standalone_Report) {
	if intent == nil || intent.agents != 0 || intent.req.has_grant || intent.req.profile_mode { return }
	run := Launch_Run{intent = intent, a = a}
	own := Standalone_Run{admit = admit, ctx = ctx}
	launch_active, standalone_active = &run, &own
	defer {
		launch_active = nil
		standalone_active = nil
	}
	platform := native_platform()
	platform.snapshot = launch_snapshot
	platform.signalled = launch_signalled
	platform.before_create = standalone_before_create
	platform.after_create = standalone_after_create
	platform.arm = standalone_keep_armed
	platform.disarm = standalone_keep_signals
	out: Report
	_ = execute(intent.req, platform, a, &out)
	report.started = own.started
	report.out_of_memory = out.kind == .Error && report_code(&out) == "out_of_memory"
	if !own.started || out.kind != .View_Report || !out.view.has_terminal { return }
	if standalone_after_execute != nil { standalone_after_execute(standalone_after_execute_ctx) }
	receipt, reason := session_read(intent.req.root, intent.req.run_id)
	if reason != .None { return }
	header, _, _, decoded := decode_binding(receipt.binding[:])
	status := session_status(receipt)
	report.receipt = receipt
	report.confirmed = decoded && status.terminal
	report.revision = receipt.revision
	report.cause = status.cause
	report.same_run = receipt.run_id == intent.req.run_id && status.session_id == intent.req.run_id
	report.same_definition = decoded && header.identity.definition == intent.digest && out.view.identity.definition == intent.digest
	report.same_revision = receipt.revision == out.view.revision && receipt.chain == out.view.digest
	report.same_terminal = receipt.terminal == out.view.terminal
	return
}
