#+build darwin
package store

// Publication of signed session records through the same lock, reload,
// validation and atomic rename path as every other board edit. The shipped
// product reaches these writes only through odin/sessionhandover, which reads
// the run facts while it holds the run lock.

import wb ".."
import "core:mem"
import "core:strings"

// A caller-owned copy of one committed record. Release it with its reply.
Session_Receipt :: struct {
	action:    wb.Session_Action,
	request:   wb.Request_ID,
	task:      wb.Task_ID,
	attempt:   u64,
	reason:    string,
	sinks:     wb.Sinks,
	at:        u64,
	allocator: mem.Allocator,
}

Session_Reply :: struct {
	store:    wb.Reason,
	reason:   wb.Session_Reason,
	changed:  bool,
	replayed: bool,
	found:    bool,
	version:  u64,
	receipt:  Session_Receipt,
}

session_reply_release :: proc(r: ^Session_Reply) {
	if len(r.receipt.reason) > 0 {delete(r.receipt.reason, r.receipt.allocator)}
	r^ = {}
}

@(private)
copy_receipt :: proc(state: ^wb.State, index: int, reply: ^Session_Reply, allocator: mem.Allocator) {
	e := &state.handover.sessions[index]
	reason, err := strings.clone(e.intent.reason, allocator)
	if err != .None {
		reply.reason = .Out_Of_Memory
		return
	}
	reply.found = true
	reply.receipt = Session_Receipt {
		action    = e.intent.action,
		request   = wb.session_request_id(&e.intent, e.sig),
		task      = e.intent.task,
		attempt   = e.intent.attempt,
		reason    = reason,
		sinks     = e.intent.sinks,
		at        = e.at,
		allocator = allocator,
	}
}

@(private)
lock_and_load :: proc(s: ^Store, allocator: mem.Allocator) -> (state: wb.State, why: wb.Reason) {
	if s.needs_reload {return {}, .Indeterminate}
	if sys_flock(s.dir, 2 | 4) != 0 {
		if sys_errno()^ == EWOULDBLOCK {return {}, .Busy}
		return {}, .IO
	}
	state, why = load(s, allocator)
	if why != .None {sys_flock(s.dir, 8)}
	return
}

// The pinned binding entry is the one the caller resolved before it opened the
// run. It must be unchanged under the writer lock. A bind passes zero.
session_apply :: proc(s: ^Store, expected_version: u64, intent: wb.Session_Intent, sig: wb.Signature, run: wb.Run_Facts, pinned: wb.Digest, at: u64, allocator := context.allocator) -> (reply: Session_Reply) {
	state, why := lock_and_load(s, allocator)
	if why != .None {
		reply.store = why
		return
	}
	defer sys_flock(s.dir, 8)
	defer wb.state_release(&state)
	reply.version = state.version
	if intent.action != .Bind {
		count, b := wb.session_binding(&state.handover, run.run_id)
		if count > 1 {
			reply.reason = .Ambiguous
			return
		}
		if count != 1 || state.handover.sessions[b].id != pinned {
			reply.reason = .Unbound
			return
		}
	}
	result := wb.session_apply(&state, expected_version, intent, sig, run, at)
	reply.reason, reply.replayed = result.reason, result.replayed
	if result.reason != .None {return}
	if result.changed {
		image, ierr := encode_image(&state, allocator)
		if ierr != .None {
			reply.store = ierr
			return
		}
		defer delete(image, allocator)
		if pr := publish(s, image, state.version); pr != .None {
			reply.store = pr
			return
		}
		reply.changed = true
		reply.version = state.version
	}
	copy_receipt(&state, result.index, &reply, allocator)
	return
}

// Read the pending request of one session. No record is consumed or written.
session_pending :: proc(s: ^Store, run: wb.Run_Facts, pinned: wb.Digest, allocator := context.allocator) -> (reply: Session_Reply) {
	state, why := lock_and_load(s, allocator)
	if why != .None {
		reply.store = why
		return
	}
	defer sys_flock(s.dir, 8)
	defer wb.state_release(&state)
	reply.version = state.version
	count, b := wb.session_binding(&state.handover, run.run_id)
	if count == 1 && state.handover.sessions[b].id != pinned {
		reply.reason = .Unbound
		return
	}
	index, reason := wb.session_lookup(&state, run)
	reply.reason = reason
	if reason == .None && index >= 0 {copy_receipt(&state, index, &reply, allocator)}
	return
}
