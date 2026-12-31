#+build darwin
package cli

// Darwin composition for validate and run: the flowrun host surface
// (snapshot, stream, signals) plus the explicit worker bridge between
// flowrun jobs and flowplan/local slots (planhost design.md 4 and 6).
// A driver start receives a stable ^local.Slot; the projected
// slot.effect is handed to the flowrun worker record, whose prompt is
// the projection, never the original job input. Completion maps the
// flowrun status back to a local disposition exactly once before the
// worker frees its outcome; no generic failure is Recoverable here.

import "core:c"
import "core:mem"
import local "../../flowplan/local"
import fr "../../flowrun"
import fp "../../flowplan"

foreign import libc "system:c"

@(private) SIGPIPE :: 13
@(private) SIG_IGN :: uintptr(1)

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
}

@(private)
ignore_sigpipe :: proc() {
	act := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &act, nil)
}

// Two stable invocation-owned records indexed by the borrowed slot,
// separate from Job.owner.host.ctx (that is now the local bridge).
Bridge_Rec :: struct {
	agent: fr.Agent_Rec,
	slot:  ^local.Slot,
}

Darwin_Ctx :: struct {
	a:     mem.Allocator,
	grant: ^fr.Grant,
	recs:  [2]Bridge_Rec,
	conversation: ^fr.Call_Agent_Conversation,
}

@(private)
bridge_complete :: proc(ctx: rawptr, status: fr.Status, data: []u8) {
	slot := (^local.Slot)(ctx)
	disp := local.Disposition.Internal
	switch status {
	case .Ok:           disp = .Ok
	case .Failed:       disp = .Failed
	case .Cancelled:    disp = .Cancelled
	case .Timed_Out:    disp = .Timed_Out
	case .Out_Of_Memory: disp = .Out_Of_Memory
	case .Internal:     disp = .Internal
	}
	local.complete(slot, disp, data)
}

@(private)
driver_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
	d := (^Darwin_Ctx)(ctx)
	for &rec in d.recs {
		if rec.slot != nil { continue }
		rec.slot = slot
		rec.agent = {
			job      = slot.job,
			effect   = slot.effect,
			grant    = d.grant,
			a        = d.a,
			complete = bridge_complete,
			ctx      = rawptr(slot),
		}
		if !fr.bind_call_worker(d.conversation,&rec.agent) || !fr.start_agent_worker(&rec.agent) {
			rec.agent = {}
			rec.slot = nil
			return false
		}
		return true
	}
	return false
}

@(private)
driver_join :: proc(ctx: rawptr, slot: ^local.Slot) {
	d := (^Darwin_Ctx)(ctx)
	for &rec in d.recs {
		if rec.slot == slot {
			fr.join_agent_worker(&rec.agent)
			fr.collect_call_event(d.conversation,&rec.agent)
			rec.agent = {}
			rec.slot = nil
			return
		}
	}
}

@(private)
make_driver :: proc(ctx: rawptr, grant: ^fr.Grant) -> local.Driver {
	d := (^Darwin_Ctx)(ctx)
	d.grant = grant
	d.recs = {}
	return {
		ctx       = ctx,
		start     = driver_start,
		join      = driver_join,
		wait      = fr.darwin_wait,
		now_ms    = fr.darwin_now_ms,
		cancelled = fr.darwin_cancelled,
	}
}

@(private)
darwin_check_grant :: proc(ctx: rawptr, grant: ^fr.Grant) -> bool {
	return fr.standalone_paths_ok(grant)
}

@(private)
darwin_host :: proc(d: ^Darwin_Ctx) -> Host {
	return {
		ctx             = rawptr(d),
		snapshot_plain  = fr.darwin_snapshot_plain,
		snapshot_strict = fr.darwin_snapshot_strict,
		write           = fr.darwin_write,
		arm             = fr.darwin_arm,
		disarm          = fr.darwin_disarm,
		driver          = make_driver,
		check_grant     = darwin_check_grant,
	}
}

// Entry for `noko workflow run ...`; `tail` is argv after `workflow run`.
run_main :: proc(tail: []string, completed: ^bool = nil) -> int {
	ignore_sigpipe()
	dctx := Darwin_Ctx{a = context.allocator}
	return execute_run_windows(darwin_host(&dctx), tail, context.allocator, completed)
}

// Entry for `noko workflow validate ...`; `tail` is argv after
// `workflow validate`.
validate_main :: proc(tail: []string) -> int {
	ignore_sigpipe()
	dctx := Darwin_Ctx{a = context.allocator}
	return execute_validate_windows(darwin_host(&dctx), tail, context.allocator)
}

// Execute the caller-owned admitted plan synchronously through the normal host.
run_admitted_main :: proc(plan: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, completed: ^bool = nil) -> int {
 ignore_sigpipe()
 dctx := Darwin_Ctx{a = context.allocator}
 return execute_admitted(darwin_host(&dctx), plan, caps, cfg, false, context.allocator, completed)
}
