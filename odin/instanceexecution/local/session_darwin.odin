#+build darwin
package instance_local

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import app "../../appmodel"
import host "../../instancehost"
import ins "../../instances"
import rh "../../runhost"
import st "../../runstore"
import x ".."

Session_State :: enum u8 {Unknown, Stale, Pending, Ready, Requested, Settled, Busy, Indeterminate}

Session_View :: struct {
	record: x.Record,
	receipt: rh.Receipt_Data,
}

// Read-only callback borrows the pinned run-S descriptor for this call.
// Results staged in the callback count only if observe_session returns Ready.
Session_Read :: #type proc(user: rawptr, fd: i32, view: ^Session_View) -> bool

Session_Guard :: struct {
	user: rawptr, // lifetime: borrowed through the synchronous transaction
	current: proc(user: rawptr) -> bool, // cached check, never takes the writer
}

@(private)
Session_Op :: enum {Read, Stop, Request_Stop, Reconcile, Recover}

@(private)
Session_Call :: struct {
	run: app.Instance_Run,
	root: string,
	path: string,
	op: Session_Op,
	user: rawptr,
	read: Session_Read,
	exited: Exited_Owner,
	guard: Session_Guard,
	state: Session_State,
	record: x.Record,
}

@(private)
matches_run :: proc(call: ^Session_Call, p: ^ins.Key_View, record: x.Record, retired: bool) -> bool {
	bind := locked_binding(call.run.binding)
	return !retired && host.desktop_birth_matches(bind, p) && record.session == call.run.session &&
	   record.revision == bind.row && bind.selection.revision == record.revision &&
	   record.selected == bind.selection.digests
}

@(private)
session_same :: proc(p: ^ins.Key_View, session: u64, fd: i32) -> bool {
	again, why := ins.open_execution_dir(p, session)
	if why != .None {return false}
	first, second: posix.stat_t
	same := posix.fstat(posix.FD(fd), &first) == .OK && posix.fstat(posix.FD(again), &second) == .OK &&
		first.st_dev == second.st_dev && first.st_ino == second.st_ino
	return posix.close(posix.FD(again)) == .OK && same
}

@(private)
read_session :: proc(call: ^Session_Call, p: ^ins.Key_View, record: x.Record) -> Session_State {
	fd, why := ins.open_execution_dir(p, record.session)
	if why != .None {
		return .Pending if why == .Not_Found && (record.phase == .Starting || record.phase == .Running) else .Indeterminate
	}
	status := read_session_at(call, p, record, fd)
	return status if posix.close(posix.FD(fd)) == .OK else .Indeterminate
}

@(private)
read_session_at :: proc(call: ^Session_Call, p: ^ins.Key_View, record: x.Record, fd: i32) -> Session_State {
	receipt, why := rh.session_read(call.path, record.session)
	if why != .None {
		return .Pending if x.active(record.phase) && (why == .Missing || why == .Incomplete) else .Indeterminate
	}
	info, decoded := rh.decode_binding_info(receipt.binding[:])
	if !decoded || info.version != .Plan_1 || info.header.identity.run_id != record.session ||
	   info.header.identity.definition != record.selected.revision || !rh.binding_policy_ok(info, record.selected.instance) {
		return .Indeterminate
	}
	// The receipt read by name and the journal under the borrowed descriptor
	// must describe the same committed head.
	header, summary, journal := st.committed(fd, record.session)
	if journal.reason != .None || header != info.header || summary.revision != receipt.revision ||
	   summary.digest != receipt.chain || summary.terminal != receipt.terminal {
		return .Indeterminate
	}
	if !x.active(record.phase) {
		terminal := rh.pinned_terminal(call.path, record.session, record.selected.revision, record.selected.instance)
		phase, ok := host.end_phase(terminal.end)
		if !ok || phase != record.phase || terminal.revision != receipt.revision || terminal.chain != receipt.chain {
			return .Indeterminate
		}
	}
	view := Session_View{record, receipt}
	if call.read != nil && !call.read(call.user, fd, &view) {return .Indeterminate}
	return .Ready if session_same(p, record.session, fd) else .Indeterminate
}

@(private)
visit_session :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Session_Call)(ctx)
	c, retired := host.decision_context(p, call.run.session)
	record := c.target
	if !matches_run(call, p, record, retired) {
		// The child may have already abandoned its confirmed reservation.
		// Only this exact exited owner can account for a missing advanced row.
		pin := locked_binding(call.run.binding)
		if call.op == .Recover && record.session == 0 && host.desktop_birth_matches(pin, p) &&
		   (p.next == 0 || p.next > call.run.session) && call.exited(call.user, call.run) &&
		   recovery_absent(call, p) {
			call.state = .Settled
			return {}
		}
		call.state = .Stale
		return {}
	}
	call.record = record
	if call.op == .Read {
		call.state = read_session(call, p, record)
		return {}
	}
	pin := locked_binding(call.run.binding).root
	if !ins.root_is(call.root, pin) || (call.guard.current != nil && !call.guard.current(call.guard.user)) {
		call.state = .Stale
		return {}
	}
	if !x.active(record.phase) {
		call.state = .Settled if read_session(call, p, record) == .Ready else .Indeterminate
		return {}
	}
	parent := rh.Instance_Root_Pin{pin.device, pin.inode}
	before := rh.pinned_terminal(call.path, record.session, record.selected.revision, record.selected.instance, parent)
	if call.op == .Recover && before.end == .Unstarted && record.phase != .Cancelling &&
	   call.exited != nil && call.exited(call.user, call.run) &&
	   recovery_absent(call, p) {
		call.record, call.state = {}, .Settled
		return {effect = .Release, record = record}
	}
	stopping := call.op == .Stop || call.op == .Request_Stop
	_, already_terminal := host.end_phase(before.end)
	if stopping && !(call.op == .Request_Stop && already_terminal) {
		request := x.Request{op = .Cancel, expected = record.revision, session = record.session,
			journaled = rh.pinned_journaled(call.path, record.session, parent)}
		d := x.decide(c, request)
		if d.reason != .None {call.state = .Indeterminate; return {}}
		cancel := rh.pinned_cancel_checked
		if call.op == .Request_Stop {cancel = rh.pinned_request_cancel}
		switch cancel(call.path, record.session, record.selected.revision, record.selected.instance, context.allocator, parent) {
		case .Requested:
			if !ins.root_is(call.root, pin) {call.state = .Indeterminate; return {}}
			call.state = .Requested
			return {effect = d.effect, record = d.record}
		case .Settled:
		case .Unavailable, .Failed:
			call.state = .Indeterminate
			return {}
		}
	}
	terminal := rh.pinned_terminal(call.path, record.session, record.selected.revision, record.selected.instance, parent)
	phase, confirmed := host.end_phase(terminal.end)
	if !confirmed || (!stopping && terminal != before) ||
	   read_session(call, p, record) != .Ready || !ins.root_is(call.root, pin) ||
	   terminal != rh.pinned_terminal(call.path, record.session, record.selected.revision, record.selected.instance, parent) {
		call.state = .Indeterminate
		return {}
	}
	record.phase = phase
	call.record, call.state = record, .Settled
	return {effect = .Update, record = record}
}

@(private)
run_session_call :: proc(call: ^Session_Call, allocator: mem.Allocator) -> Session_State {
	if !app.run_reference_valid(app.Run_Reference(call.run)) {return .Stale}
	t := Target{root = call.root, binding = call.run.binding}
	pin := locked_binding(t.binding).root
	buf: [host.PATH_CAP]u8
	if len(call.root) > len(buf) - 26 {return .Stale}
	call.path = fmt.bprintf(buf[:], "%s/run-%d", call.root, call.run.session)
	context.allocator = allocator
	why := ins.execution_transact(target_of(&t), app.desktop_string(&t.binding.identity), call.op != .Read, &pin, call, visit_session, allocator)
	#partial switch why {
	case .None:
		return call.state if ins.root_is(call.root, pin) else .Indeterminate
	case .Not_Found, .Stale, .Unsafe:
		return .Stale
	case .Busy:
		return .Busy
	case:
		return .Indeterminate
	}
}

observe_session :: proc(root: string, run: app.Instance_Run, reader: Session_Read, user: rawptr,
	allocator := context.allocator) -> (x.Record, Session_State) {
	call := Session_Call{run = run, root = root, op = .Read, read = reader, user = user}
	status := run_session_call(&call, allocator)
	if status != .Ready && status != .Pending {return {}, status}
	// A retirement or replacement published while the descriptor was read
	// invalidates the observation, including any data staged by the callback.
	probe := call
	probe.state = .Unknown
	pin := locked_binding(run.binding).root
	target := Target{root = root, binding = run.binding}
	why := ins.execution_transact(target_of(&target), app.desktop_string(&target.binding.identity), false,
		&pin, &probe, visit_session_fence, allocator)
	if why != .None || !ins.root_is(root, pin) || probe.state != .Ready {return {}, .Stale}
	return call.record, status
}

@(private)
visit_session_fence :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Session_Call)(ctx)
	c, retired := host.decision_context(p, call.run.session)
	if matches_run(call, p, c.target, retired) {call.state = .Ready}
	return {}
}

stop_session :: proc(root: string, run: app.Instance_Run, allocator := context.allocator, guard := Session_Guard{}) -> Session_State {
	call := Session_Call{run = run, root = root, op = .Stop, guard = guard}
	return run_session_call(&call, allocator)
}

// Explicit desktop Stop reports a live request once its marker is published.
// A run already settled keeps its confirmed terminal outcome.
request_session_stop :: proc(root: string, run: app.Instance_Run, allocator := context.allocator, guard := Session_Guard{}) -> Session_State {
	call := Session_Call{run = run, root = root, op = .Request_Stop, guard = guard}
	return run_session_call(&call, allocator)
}

reconcile_session :: proc(root: string, run: app.Instance_Run, allocator := context.allocator) -> (x.Record, Session_State) {
	call := Session_Call{run = run, root = root, op = .Reconcile}
	state := run_session_call(&call, allocator)
	return call.record if state == .Settled else {}, state
}


@(private)
recovery_absent :: proc(call: ^Session_Call, p: ^ins.Key_View) -> bool {
	b := call.run.binding
	id := call.run.session
	pin := locked_binding(b).root
	fd, why := ins.open_execution_dir(p, id)
	if why != .None && why != .Not_Found {return false}
	same := ins.root_is(call.root, pin) &&
		rh.pinned_terminal(call.path, id, b.digests.revision, b.digests.instance).end == .Unstarted &&
		ins.root_is(call.root, pin)
	if why == .Not_Found {
		again, next := ins.open_execution_dir(p, id)
		if again >= 0 {_ = posix.close(posix.FD(again))}
		return same && next == .Not_Found
	}
	// Require the session directory to stay at the pinned instance root
	// throughout the definitive no-journal read.
	same = same && session_same(p, id, fd)
	return posix.close(posix.FD(fd)) == .OK && same
}

// Process supplies this only while holding the exact exited incarnation's
// lifetime lock and with a durable Confirmed record. A Prepared cut is never
// eligible. The proof is checked while the execution image writer is held.
Exited_Owner :: #type proc(user: rawptr, run: app.Instance_Run) -> bool

recover_session :: proc(root: string, run: app.Instance_Run, proof: Exited_Owner, user: rawptr,
	allocator := context.allocator) -> Session_State {
	_, state := recover_session_record(root, run, proof, user, allocator)
	return state
}

// A settled zero record represents definitive unjournaled abandonment.
recover_session_record :: proc(root: string, run: app.Instance_Run, proof: Exited_Owner, user: rawptr,
	allocator := context.allocator) -> (x.Record, Session_State) {
	if proof == nil {return {}, .Indeterminate}
	call := Session_Call{run = run, root = root, op = .Recover, exited = proof, user = user}
	state := run_session_call(&call, allocator)
	return call.record if state == .Settled else {}, state
}
