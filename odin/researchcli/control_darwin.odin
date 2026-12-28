#+build darwin
package researchcli

import rs "../research"
import store "../research/store"
import "core:sync"

@(private)
attempt_problem :: proc(b: ^Binding) -> string {
	if sync.atomic_load(&interrupted) {return "cancelled"}
	run := b.active
	if run == nil {return ""}
	root := b.dirs[.Store].path
	state, err := store.poll_attempt(root, run.request, run.thread)
	if err != .None {return "research request failed"}
	#partial switch state {
	case .Live: return ""
	case .Cancelled: return "cancelled"
	case .Expired: return "research attempt expired"
	case .Missing:
		return receipt_replaced(root, run.request) ? "research request failed" : NOT_WRITABLE
	}
	return "research request failed"
}

@(private)
control_main :: proc(b: ^Binding, cmd: Command, ref: rs.Thread_Ref) -> int {
	root := b.dirs[.Store].path
	if cmd.op == .Pending {
		rows, err := store.pending_attempts(root, b.owner, ref, cmd.after)
		if err != .None {return fail(load_problem(err))}
		out := out_make(context.allocator)
		defer out_release(&out)
		put(&out, `{"attempts":[`)
		for &id, i in rows.items[:rows.count] {
			if i != 0 {put(&out, ",")}
			json_string(&out, string(id.bytes[:]))
		}
		put(&out, "]}\n")
		if out.failed {return fail("research output failed")}
		return write_fd(1, out_string(&out)) ? 0 : 1
	}

	id := new_ref()
	decision: rs.Thread_Ref
	err: store.Error
	operation: store.Operation
	if cmd.op == .Cancel {
		operation = .Cancel
		decision, err = store.cancel_attempt(root, b.owner, ref, cmd.attempt, id)
	} else {
		operation = .Remove
		decision, err = store.remove_thread(root, b.owner, ref, id)
	}
	#partial switch err {
	case .None:
	case .Conflict:
		return fail(cmd.op == .Cancel ? "research attempt already settled" : "research conversation is busy")
	case .Expired: return fail("research attempt expired")
	case: return fail(load_problem(err))
	}
	receipt, read_error := store.receipt(root, string(decision.bytes[:]))
	defer store.receipt_release(&receipt)
	thread := ref
	if read_error != .None || receipt.status != .Done || receipt.owner != b.owner ||
	   receipt.op != operation || receipt.thread != string(thread.bytes[:]) {
		return fail("research receipt could not be read")
	}
	return write_fd(1, receipt.json) && write_fd(1, "\n") ? 0 : 1
}
