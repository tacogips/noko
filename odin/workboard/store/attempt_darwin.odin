#+build darwin
package store

// One attempt command under the directory writer lock, through the same reload,
// validation and publication path as every other board edit.

import wb ".."

attempt_apply :: proc(s: ^Store, cmd: ^wb.Attempt_Command, allocator := context.allocator) -> (r: wb.Attempt_Result) {
	if s.needs_reload {
		r.board = .Indeterminate
		return
	}
	if sys_flock(s.dir, 2 | 4) != 0 {
		r.board = .IO
		if sys_errno()^ == EWOULDBLOCK {r.board = .Busy}
		return
	}
	defer sys_flock(s.dir, 8)
	state, why := load(s, allocator)
	if why != .None {
		r.board = why
		return
	}
	defer wb.state_release(&state)
	r = wb.attempt_apply(&state, cmd)
	if r.board != .None || r.reason != .None || !r.changed {return}
	image, ierr := encode_image(&state, allocator)
	if ierr != .None {
		return wb.Attempt_Result{board = ierr}
	}
	defer delete(image, allocator)
	if pr := publish(s, image, state.version); pr != .None {
		// An indeterminate result carries no record. The caller inspects.
		return wb.Attempt_Result{board = pr, changed = pr == .Indeterminate}
	}
	return
}
