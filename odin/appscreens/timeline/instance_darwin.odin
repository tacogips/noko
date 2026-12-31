#+build darwin
package timeline_screen

import "core:fmt"
import "core:mem"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import execution "../../instanceexecution"
import instances "../../instances"
import runhome "../../runhome"
import runhost "../../runhost"
import rs "../../runstate"
import runstore "../../runstore"

@(private)
INSTANCE_FOLDER :: "/instances"

@(private)
Instance_Evidence :: struct {
	binding: [runhost.BINDING_BYTES]u8,
	pin: [32]u8,
	receipt: [runhost.RECEIPT_BYTES]u8,
	has_receipt: bool,
	phase: execution.Phase,
}

@(private)
History_Read :: struct {
	ref: appmodel.Instance_Run,
	record: execution.Record,
}

@(private)
visit_history :: proc(user: rawptr, view: ^instances.Key_View) -> instances.Change {
	read := (^History_Read)(user)
	b := read.ref.binding
	if !view.live || view.row.binding.revision != b.birth.revision ||
	   view.row.binding.instance != b.birth.instance {return {}}
	for item in view.history {
		record := item.record
		if !item.retired && record.session == read.ref.session && record.revision == b.revision &&
		   record.revision == b.selection_revision && record.selected.revision == b.digests.revision &&
		   record.selected.instance == b.digests.instance {
			read.record = record
			break
		}
	}
	return {}
}

// Reopen the current image. The live selection may have advanced since this
// session was admitted. The historical row, not today's selection, must match.
@(private)
instance_history :: proc(home: string, ref: appmodel.Instance_Run, a: mem.Allocator) -> (execution.Record, bool) {
	path_buf: [approot.MAX_PATH + len(INSTANCE_FOLDER)]u8
	app, ok := approot.locate(home, .App, path_buf[:])
	if !ok {return {}, false}
	n := len(app) + copy(path_buf[len(app):], INSTANCE_FOLDER)
	b := ref.binding
	pin := instances.Root_Pin{b.root.device, b.root.inode}
	target := instances.Target{string(path_buf[:n]), appmodel.desktop_string(&b.profile), instances.Scope(b.scope)}
	read := History_Read{ref = ref}
	why := instances.execution_transact(target, appmodel.desktop_string(&b.identity), false, &pin, &read, visit_history, a)
	return read.record, why == .None && read.record.session != 0
}

// The instance root and session directory are opened relative to the app
// root. The returned descriptor pins the session through journal and output IO.
@(private)
open_instance_session :: proc(home: string, ref: appmodel.Instance_Run) -> (posix.FD, File_State) {
	calls := calls_of(nil)
	app, ready := approot.open(home, .App, false)
	if ready != .Ready {return -1, .Refused}
	root := posix.openat(posix.FD(app), "instances", FOLDER)
	state := released(calls, posix.FD(app), .Read if root >= 0 else .Refused)
	if state != .Read {
		if root >= 0 {_ = released(calls, root, state)}
		return -1, state
	}
	st: posix.stat_t
	pin := ref.binding.root
	if posix.fstat(root, &st) != .OK || u64(u32(st.st_dev)) != pin.device || u64(st.st_ino) != pin.inode {
		return -1, released(calls, root, .Refused)
	}
	name: [len("run-") + runhome.MAX_NAME + 1]u8
	digits: [runhome.MAX_NAME]u8
	copy(name[:], "run-")
	copy(name[len("run-"):], runhome.number_text(ref.session, &digits))
	fd := posix.openat(root, cstring(&name[0]), FOLDER)
	state = .Read if fd >= 0 else state_of_errno(posix.errno())
	state = released(calls, root, state)
	if state != .Read {
		if fd >= 0 {_ = released(calls, fd, state)}
		return -1, state
	}
	return fd, .Read
}

@(private)
instance_waiting :: proc(r: ^Reader, phase: execution.Phase) -> bool {
	return (phase == .Starting || phase == .Running) && !(r.published.recorded && r.published.instance == r.instance)
}

@(private)
read_instance :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	ref := r.instance
	if stopped(stop) {return .Unchanged}
	if !instance_stamp_current(r.desktop, r.instance_stamp, ref) {
		appmodel.problem_set(problem, "This instance session belongs to an earlier profile selection.")
		return .Failed
	}
	record, found := instance_history(r.home, ref, r.allocator)
	if !found {return selection_unreadable(r, problem, ref.session)}
	fd, state := open_instance_session(r.home, ref)
	status: appmodel.Read_Status
	switch state {
	case .Missing:
		if !instance_waiting(r, record.phase) {return journal_damaged(r, problem, ref.session)}
		status = publish_missing(r, ref.session, r.instance_attempt, full, draft, problem)
	case .Read:
		r.instance_fd, r.instance_phase = fd, record.phase
		status = read_selection(r, full, stop, draft, problem)
		if status == .Published {
			current := instance_folder_current(r, fd)
			if current && r.published.recorded {
				stamp, final_state := instance_stamp(r)
				current = final_state == .Read && stamp == r.kept_stamp && r.evidence == r.kept_evidence
			}
			if !current {status = selection_unreadable(r, problem, ref.session)}
		}
		r.instance_fd = -1
		if !native_close(nil, i32(fd)) {return selection_unreadable(r, problem, ref.session)}
	case .Failed, .Refused:
		return selection_unreadable(r, problem, ref.session)
	}
	if status == .Published {
		after, held := instance_history(r.home, ref, r.allocator)
		if !held || after != record || !instance_stamp_current(r.desktop, r.instance_stamp, ref) {
			return selection_unreadable(r, problem, ref.session)
		}
	}
	return status
}

@(private)
instance_stamp :: proc(r: ^Reader) -> (Stamp, File_State) {
	id := r.instance.session
	calls := calls_of(nil)
	stamp, state := stamp_below(calls, r.instance_fd, id)
	if state == .Missing && !instance_waiting(r, r.instance_phase) {return {}, .Refused}
	if state != .Read {return {}, state}
	evidence, material := instance_evidence(r)
	if material != .Read {return {}, .Refused if material == .Missing else material}
	r.evidence = evidence
	return stamp, .Read
}

@(private)
instance_folder_current :: proc(r: ^Reader, held: posix.FD) -> bool {
	current, state := open_instance_session(r.home, r.instance)
	if state != .Read {return false}
	before, after: posix.stat_t
	same := posix.fstat(held, &before) == .OK && posix.fstat(current, &after) == .OK &&
	        before.st_dev == after.st_dev && before.st_ino == after.st_ino
	return native_close(nil, i32(current)) && same
}

@(private)
instance_host :: proc(r: ^Reader) -> (posix.FD, File_State) {
	host, state := open_hex(r.instance_fd, "h-", r.instance.session)
	if state != .Read {return -1, state}
	parent, st: posix.stat_t
	ok := posix.fstat(r.instance_fd, &parent) == .OK && posix.fstat(host, &st) == .OK &&
	      st.st_dev == parent.st_dev && st.st_uid == posix.geteuid() &&
	      u32(transmute(posix._mode_t)st.st_mode) & 0o7777 == 0o700
	if !ok {return -1, released(calls_of(nil), host, .Refused)}
	return host, .Read
}

@(private)
instance_evidence :: proc(r: ^Reader) -> (Instance_Evidence, File_State) {
	calls := calls_of(nil)
	host, state := instance_host(r)
	if state != .Read {return {}, state}
	evidence := Instance_Evidence{phase = r.instance_phase}
	state = read_fixed(calls, host, "binding", evidence.binding[:])
	if state == .Read {state = read_fixed(calls, host, "instance", evidence.pin[:])}
	if state == .Read {
		receipt := read_fixed(calls, host, "receipt", evidence.receipt[:])
		evidence.has_receipt = receipt == .Read
		if receipt != .Missing || !execution.active(r.instance_phase) {state = receipt}
	}
	state = released(calls, host, state)
	return evidence if state == .Read else {}, state
}

@(private)
read_fixed :: proc(calls: Calls, fd: posix.FD, name: cstring, buf: []u8) -> File_State {
	n, state := read_private(calls, fd, name, buf)
	return .Refused if state == .Read && n != len(buf) else state
}

@(private)
instance_journal :: proc(r: ^Reader, slot: ^Slot) -> (rs.Header, runstore.Reason) {
	ref := r.instance
	evidence := r.evidence
	file, ok := runhost.decode_binding_info(evidence.binding[:])
	if !ok || file.version != .Plan_1 || file.header.identity.run_id != ref.session ||
	   file.header.identity.definition != ref.binding.digests.revision ||
	   evidence.pin != ref.binding.digests.instance || !runhost.binding_policy_ok(file, evidence.pin) {
		return {}, .Identity_Mismatch
	}

	header, summary, status := runstore.committed(i32(r.instance_fd), ref.session, observe = observe, observe_ctx = slot)
	if status.reason != .None {
		// The journal was present when stamped. Disappearance now is a race.
		return {}, .Ownership_Lost if status.reason == .Missing else status.reason
	}
	if header != file.header || summary.contract != .V1 || summary.mode != .Normal {return {}, .Identity_Mismatch}
	if summary.terminal.cause != .None || !execution.active(evidence.phase) {
		receipt, valid := runhost.decode_receipt(evidence.receipt[:])
		if !evidence.has_receipt || !valid || receipt.binding != evidence.binding || receipt.run_id != ref.session ||
		   receipt.terminal != summary.terminal || receipt.revision != summary.revision || receipt.chain != summary.digest ||
		   !phase_matches(evidence.phase, summary.terminal.cause) {
			return {}, .Bad_Result
		}
	}
	return header, .None
}

@(private)
phase_matches :: proc(phase: execution.Phase, cause: rs.Cause) -> bool {
	switch phase {
	case .Starting, .Running, .Cancelling: return true
	case .Completed: return cause == .Succeeded
	case .Failed: return cause != .None && cause != .Succeeded && cause != .Cancelled
	case .Cancelled: return cause == .Cancelled
	}
	return false
}

@(private)
selection_file :: proc(r: ^Reader, run: u64, name: string, buf: []u8) -> (int, File_State) {
	if r.instance.session == 0 {return r.store.file(r.store.user, r.home, run, name, buf)}
	text: [80]u8
	if len(name) == 0 || len(name) >= len(text) {return 0, .Refused}
	for c in transmute([]u8)name {
		if c == '/' || c == 0 {return 0, .Refused}
	}
	copy(text[:], name)
	host, state := instance_host(r)
	if state != .Read {return 0, state}
	calls := calls_of(nil)
	n, inner := read_private(calls, host, cstring(&text[0]), buf)
	inner = released(calls, host, inner)
	return n if inner == .Read else 0, inner
}

@(private)
selection_unreadable :: proc(r: ^Reader, problem: ^appmodel.Problem, run: u64) -> appmodel.Read_Status {
	if r.instance.session == 0 {return cannot_read(problem, run)}
	return failed_run(problem, "Instance session %d cannot be read.", run)
}

@(private)
journal_damaged :: proc(r: ^Reader, problem: ^appmodel.Problem, run: u64) -> appmodel.Read_Status {
	if r.instance.session == 0 {return damaged(problem, run)}
	text: [appmodel.MAX_PROBLEM]u8
	appmodel.problem_set(problem, fmt.bprintf(text[:], "The journal or receipt of instance session %d is damaged.", run))
	return .Damaged
}
