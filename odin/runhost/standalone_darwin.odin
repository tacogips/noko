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
	plugin:  ^Standalone_Plugin_Run, // lifetime: the caller through execute and drain
}

@(private)
standalone_before_create :: proc(ctx: rawptr, device, inode: u64) -> bool {
	l := (^Launch_Run)(ctx)
	if l == nil || l.standalone == nil { return false }
	s := l.standalone
	if s.admit == nil { return false }
	req := l.intent.req
	return s.admit(s.ctx, {
		bytes_unchanged = launch_file_unchanged(l),
		root_unchanged = device == l.intent.device && inode == l.intent.inode,
		no_grant = standalone_native_request(&req),
		cancelled = fr.native_signalled(),
	})
}

@(private)
standalone_after_create :: proc(ctx: rawptr) {
	l := (^Launch_Run)(ctx)
	if l == nil || l.standalone == nil { return }
	l.standalone.started = true
	if plugin := l.standalone.plugin; plugin != nil && plugin.claimed != nil {
		plugin.claimed(plugin.ctx)
	}
}

@(private)
standalone_keep_armed :: proc(ctx: rawptr) -> bool { return true }

@(private)
standalone_keep_signals :: proc(ctx: rawptr) {}

// The caller arms and disarms signals.
@(private)
standalone_platform :: proc(run: ^Launch_Run) -> Platform {
	platform := launch_platform(run)
	platform.before_create = standalone_before_create
	platform.after_create = standalone_after_create
	platform.arm = standalone_keep_armed
	platform.disarm = standalone_keep_signals
	return platform
}

// The barrier of one invocation. Each call carries its own, so nested and
// concurrent invocations cannot reach each other's.
Standalone_Hooks :: struct {
	ctx:           rawptr, // lifetime: the caller's, borrowed for this call only
	// After the execution and before the receipt is read back. nil in production.
	after_execute: proc(ctx: rawptr),
	// After the plugin claim and before dispatch. nil in production.
	claimed:       proc(ctx: rawptr),
}

// The process-wide form of the same seam, kept for test builds only until its
// last user passes Standalone_Hooks. It is called only for an invocation that
// supplies no hook of its own. Product builds have no mutable seam.
when ODIN_TEST {
	standalone_after_execute: proc(ctx: rawptr)
	standalone_after_execute_ctx: rawptr // lifetime: the test that set it
}

@(private)
standalone_native_request :: proc(req: ^Request) -> bool {
	return request_given(req, false) == {} && !req.workflows && req.workflow_dir == "" &&
	       req.plugin_dir == "" && len(req.allow_model) == 0
}

standalone_execute :: proc(intent: ^Launch_Intent, admit: Standalone_Admit, ctx: rawptr, a: mem.Allocator, hooks := Standalone_Hooks{}) -> (report: Standalone_Report) {
	if intent == nil || intent.agents != 0 || !standalone_native_request(&intent.req) { return }
	own := Standalone_Run{admit = admit, ctx = ctx}
	run := Launch_Run{intent = intent, a = a, standalone = &own}
	return standalone_report(&run, standalone_platform(&run), hooks)
}

@(private)
standalone_report :: proc(run: ^Launch_Run, platform: Platform, hooks: Standalone_Hooks) -> (report: Standalone_Report) {
	intent, own := run.intent, run.standalone
	out: Report
	_ = execute(intent.req, platform, run.a, &out)
	report.started = own.started
	report.out_of_memory = out.kind == .Error && report_code(&out) == "out_of_memory"
	if !own.started || out.kind != .View_Report || !out.view.has_terminal { return }
	if hooks.after_execute != nil {
		hooks.after_execute(hooks.ctx)
	} else {
		when ODIN_TEST {
			if standalone_after_execute != nil { standalone_after_execute(standalone_after_execute_ctx) }
		}
	}
	receipt, reason := session_read(intent.req.root, intent.req.run_id)
	if reason != .None { return }
	header, _, seal, decoded := decode_binding(receipt.binding[:])
	if own.plugin != nil &&
	   (!standalone_plugin_receipt(decoded, seal, own.plugin.policy.seal, out.view.terminal.cause == .Ambiguous) || out.cleanup_failed) {
		return
	}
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
