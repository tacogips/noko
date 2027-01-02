#+build darwin
package adapter

// The standalone local Cursor CLI route. Darwin only, like the shipped Miko
// drivers. Miko alone launches, frames, redacts and joins the child. This file
// builds the fixed options for one synchronous run from the frozen grant and
// composes cursor.driver with agent.run_turn through run_step_core. It adds no
// shell, decoder, retry, fallback or second launch.

import "core:mem"
import agent "../../vendor/miko/agent"
import cursor "../../vendor/miko/cursor"

CURSOR_MAX_TURN_MS :: 86_400_000

// Miko measures its budget from open. Hand it exactly what is left of the
// adapter deadline and never a zero, which Miko rejects. The adapter's own
// cancel poll has already latched an expired deadline in that case.
@(private)
configure_cursor_budget :: proc(ctx: rawptr, remaining: u64) {
	opts := (^cursor.Options)(ctx)
	opts.timeout_ms = clamp(remaining, 1, CURSOR_MAX_TURN_MS)
}

// True only when the launcher is a reviewed executable and the three
// directories are empty private directories, all paths clean and disjoint.
// Inspects only. It creates, changes and removes nothing.
validate_cursor_paths :: proc(executable, workdir, home, tmp_dir: string) -> bool {
	if !cursor_paths_clean(executable, workdir, home, tmp_dir) {
		return false
	}
	return reviewed_executable(executable) && private_empty_dir(workdir) && private_empty_dir(home) &&
	       private_empty_dir(tmp_dir)
}

// Runs one authorized Cursor turn. `auth` must come from authorize_cursor and is
// consumed once, even when admission refuses. The caller still releases the grant
// with free_cursor_authorization and the result with free_step_outcome, both with
// `a`. Options, the step and the grant stay alive and unchanged until return.
run_cursor_step :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> Step_Outcome {
	opts := cursor.Options {
		executable  = auth.cursor.executable,
		working_dir = auth.cursor.working_dir,
		home        = auth.cursor.home,
		tmp_dir     = auth.cursor.tmp_dir,
		effort_form = .Exact,
		timeout_ms  = CURSOR_MAX_TURN_MS, // replaced by configure_cursor_budget after admission
	}
	driver := cursor.driver(&opts)
	if step.route != .Cursor {
		driver = {}
	}
	return run_step_core(
		agent.run_turn, driver, step, auth, launch, limits, limits.clock, sink, cancel, a,
		configure_cursor_budget, &opts, Entry.Cursor,
	)
}
