package runhost

import rs "../runstate"

// Called only after a live append and receipt succeeded. A terminal head may
// receive later metadata, so the predecessor must have been nonterminal.
@(private)
note_terminal_commit :: proc(s: ^Session, before: rs.Cause, op: rs.Operation) {
	if before == .None && (op == .Complete || op == .Answer_True || op == .Answer_False) &&
	   (s.head.terminal.cause == .Succeeded || s.head.terminal.cause == .Failed || s.head.terminal.cause == .Step_Limit) {
		s.fresh_terminal = true
	}
}

// CLI callers supply an initially false bit and consume it after returning.
// The host never resets a caller's bit or performs post-run maintenance.
@(private)
publish_completion :: proc(completed: ^bool, out: ^Report) {
	if completed != nil && out.fresh_terminal {completed^ = true}
}
