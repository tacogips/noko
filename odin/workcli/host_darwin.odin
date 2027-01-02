#+build darwin
package workcli

// Synchronous Darwin host for `noko work`: descriptor acquisition, store
// lifetime and checked writes. No environment, config, HOME, database,
// subprocess, network or provider access. The selected directory is walked
// from "/" with directory-only, no-follow, close-on-exec opens at every
// component; nothing is created, repaired or followed.

import store "../workboard/store"
import wb "../workboard"
import wp "../workplan"
import wv "../workview"
import "core:c"
import "core:crypto"
import "core:sys/posix"

foreign import work_libc "system:c"

@(default_calling_convention = "c")
foreign work_libc {
	@(private, link_name = "__error")
	host_errno :: proc() -> ^i32 ---
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2

Open_Error :: enum u8 {
	None,
	Missing,
	Unsafe,
	IO,
}

host_prepare :: proc() {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
}

// All bytes or false; a closed pipe or any error fails and is never retried
// from the start.
host_write :: proc(fd: i32, data: string) -> bool {
	done, interrupted := 0, 0
	base := raw_data(data)
	for done < len(data) {
		remaining := len(data) - done
		n := posix.write(posix.FD(fd), base[done:], c.size_t(uint(remaining)))
		if n < 0 {
			if host_errno()^ == EINTR && interrupted < 64 {
				interrupted += 1
				continue
			}
			return false
		}
		if n == 0 || int(n) > remaining {return false}
		done += int(n)
	}
	return true
}

// Walk an already validated absolute path to a pinned directory descriptor.
@(private)
open_dir :: proc(path: string) -> (fd: i32, why: Open_Error) {
	if !path_ok(path) {return -1, .Unsafe}
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if cur < 0 {return -1, .IO}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		comp := path[start:i]
		start = i + 1
		name: [MAX_COMPONENT + 1]u8
		copy(name[:], comp)
		next := i32(posix.openat(posix.FD(cur), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		err := host_errno()^
		posix.close(posix.FD(cur))
		if next < 0 {
			if err == ENOENT {return -1, .Missing}
			return -1, .Unsafe
		}
		cur = next
	}
	return cur, .None
}

@(private)
set_reason :: proc(rep: ^Report, why: wb.Reason) {
	rep.outcome = outcome_of_reason(why)
	rep.reason = REASON_SLUGS[why]
}

@(private)
finish :: proc(rep: ^Report, json: bool, out: ^Buffer) -> int {
	render(rep, json, out)
	return exit_code(rep.outcome)
}

// Run one admitted request against the selected directory. The caller has
// already passed static admission; this procedure opens the store, takes one
// snapshot, asks workplan for the decision and dispatches at most one command.
run_store :: proc(p: ^Parsed, cap: wp.Capability, rep: ^Report, out: ^Buffer) -> int {
	dir, derr := open_dir(p.store)
	switch derr {
	case .None:
	case .Missing:
		rep.outcome, rep.reason = .Io, "store_missing"
		return finish(rep, p.json, out)
	case .Unsafe:
		rep.outcome, rep.reason = .Unsafe, "unsafe_store"
		return finish(rep, p.json, out)
	case .IO:
		rep.outcome, rep.reason = .Io, "io"
		return finish(rep, p.json, out)
	}
	st, owhy := store.open(dir, context.allocator)
	posix.close(posix.FD(dir))
	if owhy != .None {
		set_reason(rep, owhy)
		return finish(rep, p.json, out)
	}
	defer store.close(st)

	state, swhy := store.snapshot(st, context.allocator)
	if swhy != .None {
		set_reason(rep, swhy)
		return finish(rep, p.json, out)
	}
	rep.has_version, rep.version = true, state.version
	decision := wp.decide(p.request, cap, wp.facts_of(&state, p.request))

	switch d in decision {
	case wp.Reject:
		wb.state_release(&state)
		rep.outcome, rep.reason = outcome_of_refusal(d.why), REFUSAL_SLUGS[d.why]
		return finish(rep, p.json, out)
	case wp.Query:
		code := run_query(&state, d, p.request, rep, p.json, out)
		wb.state_release(&state)
		return code
	case wp.Dispatch:
		wb.state_release(&state)
		res := store.apply(st, d.expected, d.command, context.allocator)
		return report_apply(res, rep, p.json, out)
	case wp.Signed_Dispatch:
		wb.state_release(&state)
		// The store verifies the signature, identity, fences and evidence
		// again under its writer lock. Nothing is trusted from this snapshot.
		res := store.handover_apply(st, d.expected, d.req, d.sig, context.allocator)
		if res.reason == .None && res.changed {attach_fence(st, d, res, rep)}
		return report_apply(res, rep, p.json, out)
	}
	wb.state_release(&state)
	rep.outcome, rep.reason = .Rejected, "invalid"
	return finish(rep, p.json, out)
}

// The consumer of one list read. It borrows the view and the board version for
// the duration of the call only and must copy whatever it keeps. False fails
// the read.
List_Consumer :: #type proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool

// One typed synchronous committed list read for a caller-bound root and topic.
// It uses the same static admission, directory walk, store open, snapshot,
// decision and projection as `noko work list`. It builds only a List request
// with the local read capability, so no edit or dispatch path is reachable. It
// takes no writer lock and creates, repairs and writes nothing. The consumer
// runs once at most, only for a view with status Ok. Every missing, unsafe,
// unreadable, corrupt, empty-directory, unanchored or failed outcome is false.
// The view is released before the state, and the store and descriptors on every
// return.
read_list :: proc(root: string, topic: wb.Topic_ID, ctx: rawptr, consume: List_Consumer) -> bool {
	return read_query(root, wp.List_Req{topic}, .List, topic, 0, Guard{}, ctx, consume)
}

// An optional continuation guard. It can only test equality with the version
// of the one snapshot of the read.
Guard :: struct {
	present: bool,
	version: u64,
}

// The shared admitted acquisition behind every typed synchronous read. The
// request is built by the caller from one read tag only, admitted with the local
// read capability, then the directory walk, store open, one snapshot, decision
// and projection of that same state. The guard is tested against the version of
// that snapshot. The view is released before the state and the store and
// descriptors on every return. The consumer runs once at most and only for an Ok
// view whose version equals the snapshot.
@(private)
read_query :: proc(root: string, req: wp.Request, op: wp.Operation, topic: wb.Topic_ID, task: wb.Task_ID, guard: Guard, ctx: rawptr, consume: List_Consumer) -> bool {
	if consume == nil {return false}
	cap := wp.Capability{store = true, topic = topic}
	if wp.admit(req, cap) != .None {return false}
	dir, derr := open_dir(root)
	if derr != .None {return false}
	when READ_BARRIER {read_trace.dir_opens += 1}
	st, owhy := store.open(dir, context.allocator)
	posix.close(posix.FD(dir))
	when READ_BARRIER {read_trace.dir_closes += 1}
	if owhy != .None {return false}
	when READ_BARRIER {
		read_trace.store_opens += 1
		store.set_read_barrier(st, read_fire, read_ctx)
		read_fire, read_ctx = nil, nil
	}
	defer {
		store.close(st)
		when READ_BARRIER {read_trace.store_closes += 1}
	}
	when READ_BARRIER {read_trace.snapshots += 1}
	state, swhy := store.snapshot(st, context.allocator)
	if swhy != .None {return false}
	if guard.present && guard.version != state.version {
		wb.state_release(&state)
		when READ_BARRIER {read_trace.state_releases += 1}
		return false
	}
	decision := wp.decide(req, cap, wp.facts_of(&state, req))
	q, is_query := decision.(wp.Query)
	if !is_query || q.op != op || q.topic != topic || q.task != task {
		wb.state_release(&state)
		when READ_BARRIER {read_trace.state_releases += 1}
		return false
	}
	vq := wv.Query{topic = topic, task = task}
	#partial switch op {
	case .List: vq.kind = .List
	case .Lanes: vq.kind = .Lanes
	case .Show: vq.kind = .Detail
	case:
		wb.state_release(&state)
		when READ_BARRIER {read_trace.state_releases += 1}
		return false
	}
	view := wv.project(&state, vq, context.allocator)
	good := false
	if view.status == .Ok && view.version == state.version {
		when READ_BARRIER {read_trace.callbacks += 1}
		good = consume(ctx, &view, state.version)
	}
	wv.view_release(&view)
	when READ_BARRIER {read_trace.view_releases += 1}
	wb.state_release(&state)
	when READ_BARRIER {read_trace.state_releases += 1}
	return good
}

// Read the fences of a committed handover edit from a fresh snapshot. They are
// reported only when that snapshot is exactly the committed version and holds
// the committed history entry, so a newer writer never leaks into the result.
@(private)
attach_fence :: proc(st: ^store.Store, d: wp.Signed_Dispatch, res: wb.Result, rep: ^Report) {
	req := d.req
	entry := wb.entry_id(&req, d.sig)
	snap, why := store.snapshot(st, context.allocator)
	if why != .None {return}
	defer wb.state_release(&snap)
	if f, ok := fence_of(&snap, res.version, res.task, entry); ok {
		rep.has_fence, rep.fence = true, f
	}
}

// Report the signing inputs of one task. An unbound store gets a fresh random
// nonce offer that is never written.
@(private)
run_handover_show :: proc(state: ^wb.State, q: wp.Query, rep: ^Report, json: bool, out: ^Buffer) -> int {
	offer: [16]u8
	if !state.handover.bound {crypto.rand_bytes(offer[:])}
	view, ok := handover_view_make(state, q.task, offer)
	if !ok {
		rep.outcome, rep.reason = .Missing_Task, "missing_task"
		return finish(rep, json, out)
	}
	rep.outcome = .Ok
	rep.handover = &view
	code := finish(rep, json, out)
	rep.handover = nil
	return code
}

// One typed synchronous committed detail read of one task of the bound topic,
// the same owner and projection as `noko work show`. Only a Show request with
// the local read capability is built. A task outside the topic, a missing task
// and a stale guard are false.
read_show :: proc(root: string, topic: wb.Topic_ID, task: wb.Task_ID, guard: Guard, ctx: rawptr, consume: List_Consumer) -> bool {
	if task == 0 {return false}
	return read_query(root, wp.Show_Req{topic = topic, task = task}, .Show, topic, task, guard, ctx, consume)
}

// One typed synchronous committed lane read of the bound topic, the same owner
// and projection as `noko work lanes`. The view's rows exclude anchors.
read_lanes :: proc(root: string, topic: wb.Topic_ID, guard: Guard, ctx: rawptr, consume: List_Consumer) -> bool {
	return read_query(root, wp.Lanes_Req{topic}, .Lanes, topic, 0, guard, ctx, consume)
}

@(private)
run_query :: proc(state: ^wb.State, q: wp.Query, req: wp.Request, rep: ^Report, json: bool, out: ^Buffer) -> int {
	if q.op == .Handover_Show {return run_handover_show(state, q, rep, json, out)}
	vq := wv.Query{topic = q.topic, task = q.task}
	#partial switch q.op {
	case .List: vq.kind = .List
	case .Lanes: vq.kind = .Lanes
	case .Show: vq.kind = .Detail
	case .Tree: vq.kind, vq.depth = .Tree, q.depth
	case .Dependencies: vq.kind = .Dependencies
	case:
		rep.outcome, rep.reason = .Denied, "denied_operation"
		return finish(rep, json, out)
	}
	if sel, ok := req.(wp.Select_Req); ok {
		vq.parent, vq.children, vq.filter = sel.parent, sel.children, sel.status
	}
	view := wv.project(state, vq, context.allocator)
	defer wv.view_release(&view)
	switch view.status {
	case .Ok: rep.outcome = view.items == 0 ? Outcome.Empty : Outcome.Ok
	case .Missing_Topic: rep.outcome, rep.reason = .Missing_Topic, "missing_topic"
	case .No_Anchor: rep.outcome, rep.reason = .No_Anchor, "no_anchor"
	case .Missing_Task: rep.outcome, rep.reason = .Missing_Task, "missing_task"
	case .Scope_Mismatch: rep.outcome, rep.reason = .Rejected, "scope_mismatch"
	case .Failed: set_reason(rep, view.reason)
	}
	rep.view = &view
	code := finish(rep, json, out)
	rep.view = nil
	return code
}

// Map one store result without claiming more than was confirmed. Any
// Indeterminate result reports no version and no identifiers.
@(private)
report_apply :: proc(res: wb.Result, rep: ^Report, json: bool, out: ^Buffer) -> int {
	switch res.reason {
	case .None:
		rep.outcome = res.changed ? Outcome.Ok : Outcome.Unchanged
		rep.changed = res.changed
		rep.has_version, rep.version = true, res.version
		if res.changed {
			if res.task != 0 {
				rep.has_task, rep.task = true, u64(res.task)
				rep.has_rev, rep.revision = true, res.revision
			}
			if res.comment != 0 {rep.has_comment, rep.comment = true, u64(res.comment)}
			if res.link != 0 {rep.has_link, rep.link = true, u64(res.link)}
		}
	case .Indeterminate:
		rep.has_version = false
		set_reason(rep, .Indeterminate)
	case .Stale_Version, .Stale_Revision, .Invalid_Topic, .Invalid_Text, .Invalid_Kind, .Invalid_ID, .Invalid_Status, .Missing_Topic, .No_Anchor, .Missing_Task, .Missing_Comment, .Invalid_Parent, .Cycle, .Location_Cap, .Not_Located, .Illegal_Transition, .Self_Link, .Duplicate_Link, .Link_Cycle, .Scope_Mismatch, .Already_Promoted, .Table_Full, .Overflow, .Corrupt_Graph, .Out_Of_Memory, .Invalid, .IO, .Corrupt, .Unsupported, .Busy, .Unsafe_Path, .Stale_Generation, .Stale_Attempt, .Stale_History, .Not_Authorized, .Bad_Signature, .Bad_Evidence, .Foreign_Store, .Managed_Task, .Stale_Lease, .Lease_Expired, .Not_Interrupted, .Name_Busy, .Stale_Policy, .Inactive_Policy, .Bad_Predecessor, .Clock_Regressed, .Conflict, .Unsatisfied_Dependency, .Self_Dependency, .Duplicate_Dependency, .Dependency_Cycle, .Not_Linked, .Not_Dependent:
		rep.has_version, rep.version = true, res.version
		set_reason(rep, res.reason)
	}
	return finish(rep, json, out)
}
