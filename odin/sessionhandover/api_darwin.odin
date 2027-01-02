#+build darwin
// Local session handover requests across the board store and the run store.
// The order is: read the board and resolve one binding, release that read, lock
// the run, then take the board writer lock and resolve again. Only the board is
// ever written. Nothing here signs, holds a key, delivers or executes.
package sessionhandover

import wb "../workboard"
import store "../workboard/store"
import wp "../workplan"
import "core:mem"
import "core:sys/posix"
import "core:time"

// Absolute, already joined directories and the topic the caller was granted.
Paths :: struct {
	store:     string,
	run_store: string,
	topic:     wb.Topic_ID,
}

Run_Identity :: struct {
	run_id:             u64,
	definition, policy: wb.Digest,
}

Receipt :: store.Session_Receipt

Reply :: store.Session_Reply

Outcome :: struct {
	fault: Fault,
	why:   wb.Session_Reason,
	store: wb.Reason,
}

succeeded :: proc "contextless" (o: Outcome) -> bool {
	return o.fault == .None && o.why == .None && o.store == .None
}

reply_release :: proc(r: ^Reply) {
	store.session_reply_release(r)
}

@(private)
outcome_of :: proc "contextless" (r: ^Reply) -> Outcome {
	o := Outcome{why = r.reason, store = r.store}
	if r.store == .Busy {o.fault = .Busy}
	if r.store == .Indeterminate {o.fault = .Indeterminate}
	if r.store != .None && o.fault == .None {o.fault = .Board}
	return o
}

@(private)
Board :: struct {
	handle: ^store.Store,
	state:  wb.State,
	loaded: bool,
}

@(private)
board_open :: proc(b: ^Board, path: string, allocator: mem.Allocator) -> Outcome {
	dir, ok := walk_directory(path)
	if !ok {return {fault = .Unsafe_Store}}
	defer posix.close(posix.FD(dir))
	handle, why := store.open(dir, allocator)
	if why != .None {return {fault = .Unsafe_Store, store = why}}
	b.handle = handle
	state, swhy := store.snapshot(handle, allocator)
	if swhy != .None {return {fault = .Board, store = swhy}}
	b.state = state
	b.loaded = true
	return {}
}

// Drop the board read and keep the handle.
@(private)
board_release :: proc(b: ^Board) {
	if b.loaded {wb.state_release(&b.state)}
	b.loaded = false
}

@(private)
board_close :: proc(b: ^Board) {
	board_release(b)
	store.close(b.handle)
	b.handle = nil
}

// The single binding of a run identifier, copied out of the board read.
@(private)
Binding :: struct {
	intent: wb.Session_Intent,
	id:     wb.Digest,
}

@(private)
resolve_binding :: proc(state: ^wb.State, run_id: u64) -> (out: Binding, why: wb.Session_Reason) {
	count, index := wb.session_binding(&state.handover, run_id)
	if count == 0 {return {}, .Unbound}
	if count > 1 {return {}, .Ambiguous}
	out.intent = state.handover.sessions[index].intent
	out.id = state.handover.sessions[index].id
	return out, .None
}

@(private)
identity_of :: proc "contextless" (in_: ^wb.Session_Intent) -> Run_Identity {
	return {in_.run_id, in_.definition, in_.policy}
}

// Fill the current fences of one task and run into an unsigned intent.
@(private)
fill_fences :: proc(state: ^wb.State, facts: ^wb.Run_Facts, in_: ^wb.Session_Intent) -> wb.Session_Reason {
	ti := wb.find_task(state, in_.task)
	if ti < 0 {return .Missing_Task}
	t := &state.tasks[ti]
	if t.kind != .Task || t.topic != in_.topic {return .Scope_Mismatch}
	mi := wb.managed_index(&state.handover, in_.task)
	if mi < 0 {return .Inactive}
	m := &state.handover.tasks[mi]
	if m.delegated {return .Delegated}
	in_.nonce, in_.device, in_.inode = state.handover.nonce, state.handover.device, state.handover.inode
	in_.run_device, in_.run_inode = facts.device, facts.inode
	in_.version, in_.revision, in_.edit_version = state.version, t.revision, t.edit_version
	in_.content = wb.task_content(t)
	in_.head, in_.generation, in_.attempt = m.head, m.generation, m.attempt
	in_.run_id, in_.definition, in_.policy = facts.run_id, facts.definition, facts.policy
	in_.run_revision, in_.run_digest = facts.revision, facts.digest
	return .None
}

// Read-only signing inputs of a binding. The task owner signs them outside.
bind_inputs :: proc(paths: Paths, task: wb.Task_ID, identity: Run_Identity, actor: wb.Key, allocator := context.allocator) -> (in_: wb.Session_Intent, o: Outcome) {
	board: Board
	defer board_close(&board)
	if o = board_open(&board, paths.store, allocator); !succeeded(o) {return}
	run: Run
	defer run_close(&run)
	facts, ro := run_open(&run, paths.run_store, identity, 0, 0)
	if !succeeded(ro) {return {}, ro}
	in_ = wb.Session_Intent{action = .Bind, topic = paths.topic, task = task, actor = actor}
	o.why = fill_fences(&board.state, &facts, &in_)
	return
}

// Read-only signing inputs of a request or withdrawal. The task comes from the
// binding alone. The reason is borrowed from the caller.
session_inputs :: proc(paths: Paths, action: wb.Session_Action, run_id: u64, actor: wb.Key, reason: string = "", sinks: wb.Sinks = {}, allocator := context.allocator) -> (in_: wb.Session_Intent, o: Outcome) {
	if action != .Request && action != .Withdraw {return {}, {why = .Invalid}}
	board: Board
	defer board_close(&board)
	if o = board_open(&board, paths.store, allocator); !succeeded(o) {return}
	binding, why := resolve_binding(&board.state, run_id)
	if why != .None {return {}, {why = why}}
	run: Run
	defer run_close(&run)
	facts, ro := run_open(&run, paths.run_store, identity_of(&binding.intent), binding.intent.run_device, binding.intent.run_inode)
	if !succeeded(ro) {return {}, ro}
	in_ = wb.Session_Intent{action = action, topic = paths.topic, task = binding.intent.task, actor = actor, reason = reason, sinks = sinks}
	if o.why = fill_fences(&board.state, &facts, &in_); o.why != .None {return}
	if action == .Withdraw {
		index, lwhy := wb.session_lookup(&board.state, facts)
		if lwhy != .None {return in_, {why = lwhy}}
		if index < 0 {return in_, {why = .No_Pending}}
		e := &board.state.handover.sessions[index]
		in_.target = wb.session_request_id(&e.intent, e.sig)
	}
	return
}

// Commit one signed record. The returned receipt is caller owned.
submit :: proc(paths: Paths, request: wp.Session_Req, allocator := context.allocator) -> (reply: Reply, o: Outcome) {
	signed := request.signed
	if signed.topic != paths.topic {return {}, {why = .Scope_Mismatch}}
	if !wb.session_shape_ok(&signed) {return {}, {why = .Invalid}}
	board: Board
	defer board_close(&board)
	if o = board_open(&board, paths.store, allocator); !succeeded(o) {return}

	identity := identity_of(&signed)
	pin_device, pin_inode: u64
	pinned: wb.Digest
	if signed.action != .Bind {
		binding, why := resolve_binding(&board.state, signed.run_id)
		if why != .None {return {}, {why = why}}
		if task, asserted := request.task.?; asserted && task != binding.intent.task {return {}, {why = .Wrong_Task}}
		identity = identity_of(&binding.intent)
		pin_device, pin_inode = binding.intent.run_device, binding.intent.run_inode
		pinned = binding.id
	}
	// The board read is finished. The run lock is taken before the writer lock.
	board_release(&board)

	run: Run
	defer run_close(&run)
	facts, ro := run_open(&run, paths.run_store, identity, pin_device, pin_inode)
	if !succeeded(ro) {return {}, ro}
	seconds := time.to_unix_nanoseconds(time.now()) / 1_000_000_000
	if seconds <= 0 {return {}, {fault = .Clock}}
	reply = store.session_apply(board.handle, request.expected, signed, request.sig, facts, pinned, u64(seconds), allocator)
	o = outcome_of(&reply)
	return
}

bind :: proc(paths: Paths, request: wp.Session_Req, allocator := context.allocator) -> (reply: Reply, o: Outcome) {
	if request.signed.action != .Bind {return {}, {why = .Invalid}}
	return submit(paths, request, allocator)
}

request_handover :: proc(paths: Paths, request: wp.Session_Req, allocator := context.allocator) -> (reply: Reply, o: Outcome) {
	if request.signed.action != .Request {return {}, {why = .Invalid}}
	return submit(paths, request, allocator)
}

withdraw :: proc(paths: Paths, request: wp.Session_Req, allocator := context.allocator) -> (reply: Reply, o: Outcome) {
	if request.signed.action != .Withdraw {return {}, {why = .Invalid}}
	return submit(paths, request, allocator)
}

// Read the pending request of a session under both locks. A valid absence has
// no reason and found false. Nothing is consumed.
pending :: proc(paths: Paths, run_id: u64, allocator := context.allocator) -> (reply: Reply, o: Outcome) {
	board: Board
	defer board_close(&board)
	if o = board_open(&board, paths.store, allocator); !succeeded(o) {return}
	binding, why := resolve_binding(&board.state, run_id)
	if why != .None {return {}, {why = why}}
	if binding.intent.topic != paths.topic {return {}, {why = .Scope_Mismatch}}
	board_release(&board)
	run: Run
	defer run_close(&run)
	facts, ro := run_open(&run, paths.run_store, identity_of(&binding.intent), binding.intent.run_device, binding.intent.run_inode)
	if !succeeded(ro) {return {}, ro}
	reply = store.session_pending(board.handle, facts, binding.id, allocator)
	o = outcome_of(&reply)
	return
}
