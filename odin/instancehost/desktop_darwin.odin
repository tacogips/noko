#+build darwin
package instancehost

import x "../instanceexecution"
import ins "../instances"

// The profile, scope and identity are the execution_transact lookup key.
// Keep the complete birth and selection beside that key.
Desktop_Binding :: struct {
	root: ins.Root_Pin,
	birth: x.Digests,
	row: u64,
	selection: x.Selection,
}

Desktop_Run :: struct {
	binding: Desktop_Binding,
	next: u64,
	sessions: [x.MAX_CONCURRENT]u64,
	count: int,
	concurrent: bool,
	user: rawptr,
	alive: proc(user: rawptr) -> bool,
	prepare, reserved: proc(user: rawptr, record: x.Record) -> bool,
}

desktop_birth_matches :: proc(binding: Desktop_Binding, view: ^ins.Key_View) -> bool {
	return view.live && binding.birth == (x.Digests{view.row.binding.revision, view.row.binding.instance})
}

desktop_matches :: proc(binding: Desktop_Binding, view: ^ins.Key_View) -> bool {
	return desktop_birth_matches(binding, view) && view.row.revision == binding.row && view.selection == binding.selection
}

active_cohort :: proc(view: ^ins.Key_View) -> (out: x.Cohort) {
	for &item in view.history {
		x.cohort_add(&out, item.record, item.retired, view.row.revision, view.next)
	}
	return
}

@(private)
desktop_alive :: proc(guard: ^Desktop_Run) -> bool {
	return guard.alive != nil && guard.alive(guard.user)
}

// prepare is inside the writer before publication. reserved is after a
// successful writing transaction and before any directory or Start.
run_desktop :: proc(target: ins.Target, identity: string, desktop: ^Desktop_Run,
	fit_ctx: rawptr, fit: Fit, agent: Drive_Agent, hooks: Hooks) -> Result {
	if desktop == nil || desktop.binding.root.inode == 0 || desktop.next == 0 ||
	   desktop.prepare == nil || desktop.reserved == nil || !desktop_alive(desktop) {
		return {failure = "Denied"}
	}
	call := Run_Call{target = target, identity = identity, expected = desktop.binding.row,
		pin = desktop.binding.root, desktop = desktop, fit_ctx = fit_ctx, fit = fit, hooks = hooks}
	drive(&call, agent)
	return call.result
}
