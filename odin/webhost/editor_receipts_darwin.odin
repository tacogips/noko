#+build darwin
package webhost

import "core:strings"
import "core:sys/posix"
import fr "../flowrun"
import we "../webeditor"

@(private)
RECEIPT_STAGE :: ".editor-receipt.stage"

@(private)
Receipt_Owner :: struct {
	generation, run_id: u64,
	registry_slot: int,
	snapshot: we.Receipt,
	sum: we.Revision,
	work: Receipt_Work,
}

@(private)
Receipt_Work :: struct {
	bytes: [we.RECEIPT_LIMIT]u8,
	current, found: we.Receipt,
	keys: [we.RECEIPT_SLOTS]we.Small,
}

@(private)
Receipt_Cut :: enum {
	None,
	Intent_Staged,
	Intent_Renamed,
	Issue_Synced,
	Evaluated,
	Terminal_Renamed,
	Seal_Staged,
	Seal_Renamed,
}

when ODIN_TEST {
	@(private, thread_local)
	receipt_test_cut: Receipt_Cut
	@(private, thread_local)
	receipt_test_issues, receipt_test_evaluations: int
}

@(private)
receipt_cut :: proc(cut: Receipt_Cut) -> bool {
	when ODIN_TEST {return receipt_test_cut == cut}
	return false
}

@(private)
receipt_filename :: proc(buf: ^[32]u8, slot: int, seal: bool) -> cstring {
	buf^ = {}
	n := copy(buf[:], ".editor-receipt-")
	buf[n], buf[n + 1] = '0' + u8(slot / 10), '0' + u8(slot % 10)
	copy(buf[n + 2:], ".seal" if seal else ".rec")
	return cstring(&buf[0])
}

@(private)
receipt_project_current :: proc(e: ^Editor, project: i32) -> bool {
	device, inode, identified := identity(project)
	if !identified || device != e.device || inode != e.inode {return false}
	current := open_project(e.root, e.grant.profile)
	if current < 0 {return false}
	d, i, known := identity(current)
	closed := posix.close(posix.FD(current)) == .OK
	return known && closed && d == device && i == inode
}

@(private)
receipt_read_fd :: proc(fd: i32, out: []u8) -> (int, we.Status) {
	size, safe := entry_ok(fd, MODE_FILE_PRIVATE)
	if !safe || size < 0 || size > i64(len(out)) {return 0, .Corrupt}
	at := 0
	for at < int(size) {
		got := posix.read(posix.FD(fd), raw_data(out[at:]), uint(int(size) - at))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {return 0, .Corrupt}
		at += int(got)
	}
	extra: u8
	for {
		got := posix.read(posix.FD(fd), &extra, 1)
		if got < 0 && posix.errno() == .EINTR {continue}
		return at, .Ok if got == 0 else .Corrupt
	}
}

@(private)
receipt_file_read :: proc(project: i32, name: cstring, out: []u8) -> (int, we.Status) {
	fd := i32(posix.openat(posix.FD(project), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return 0, .Missing if posix.errno() == .ENOENT else .Corrupt}
	n, status := receipt_read_fd(fd, out)
	if posix.close(posix.FD(fd)) != .OK {return 0, .Corrupt}
	return n, status
}

@(private)
receipt_read_slot :: proc(e: ^Editor, project: i32, slot: int, w: ^Receipt_Work) -> (we.Status, we.Revision, bool) {
	name: [32]u8
	n, record := receipt_file_read(project, receipt_filename(&name, slot, false), w.bytes[:])
	seal: [we.RECEIPT_SEAL_LIMIT]u8
	m, marked := receipt_file_read(project, receipt_filename(&name, slot, true), seal[:])
	if record == .Missing && marked == .Missing {return .Missing, {}, false}
	if record != .Ok || (marked != .Ok && marked != .Missing) {return .Corrupt, {}, false}
	sum, parsed := we.receipt_decode(w.bytes[:n], &w.current)
	if !parsed || we.receipt_binding(&w.current, slot, e.grant.profile, e.device, e.inode) != .Ok {
		return .Corrupt, {}, false
	}
	if marked == .Ok && (w.current.end == .Open || !we.receipt_seal_matches(seal[:m], sum)) {
		return .Corrupt, {}, false
	}
	return .Ok, sum, marked == .Ok
}

@(private)
receipt_scan :: proc(e: ^Editor, project: i32, label: string, w: ^Receipt_Work) -> (status: we.Status, free_slot: int, sum: we.Revision, sealed: bool) {
	free_slot = -1
	status = .Missing
	used := 0
	for slot in 0 ..< we.RECEIPT_SLOTS {
		read, digest, confirmed := receipt_read_slot(e, project, slot, w)
		#partial switch read {
		case .Missing:
			if free_slot < 0 {free_slot = slot}
		case .Ok:
			key := we.text(&w.current.label)
			for i in 0 ..< used {
				if we.text(&w.keys[i]) == key {return .Corrupt, -1, {}, false}
			}
			w.keys[used] = w.current.label
			used += 1
			if key == label {
				w.found = w.current
				status, sum, sealed = .Ok, digest, confirmed
			}
		case: return read, -1, {}, false
		}
	}
	return
}

@(private)
receipt_recover_stage :: proc(project: i32) -> bool {
	fd := i32(posix.openat(posix.FD(project), RECEIPT_STAGE, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return posix.errno() == .ENOENT}
	size, valid := entry_ok(fd, MODE_FILE_PRIVATE)
	closed := posix.close(posix.FD(fd)) == .OK
	return valid && closed && size >= 0 && size <= we.RECEIPT_LIMIT &&
	       posix.unlinkat(posix.FD(project), RECEIPT_STAGE, {}) == .OK
}

@(private)
receipt_publish :: proc(e: ^Editor, project: i32, target: cstring, data: []u8, create: bool, before, after: Receipt_Cut) -> we.Status {
	if !receipt_recover_stage(project) {return .Corrupt}
	fd := i32(posix.openat(posix.FD(project), RECEIPT_STAGE, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK},
	                       transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Unavailable}
	written := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK &&
	           write_fd(fd, data) && posix.fsync(posix.FD(fd)) == .OK
	closed := close_stage(fd)
	if before != .None && receipt_cut(before) {return .Unavailable}
	renamed := false
	if written && closed && receipt_project_current(e, project) {
		if create {
			renamed = draft_renameatx(project, RECEIPT_STAGE, project, target, DRAFT_RENAME_EXCL) == 0
		} else {
			renamed = posix.renameat(posix.FD(project), RECEIPT_STAGE, posix.FD(project), target) == .OK
		}
	}
	if !renamed {
		_ = posix.unlinkat(posix.FD(project), RECEIPT_STAGE, {})
		return .Unavailable
	}
	if (after != .None && receipt_cut(after)) || posix.fsync(posix.FD(project)) != .OK ||
	   !receipt_project_current(e, project) {return .Uncertain}
	return .Ok
}

@(private)
receipt_publish_snapshot :: proc(e: ^Editor, project: i32, owner: ^Receipt_Owner, intent: bool) -> we.Status {
	r := &owner.snapshot
	n, sum, encoded := we.receipt_encode(r, owner.work.bytes[:])
	if !encoded {return .Corrupt}
	name: [32]u8
	before := Receipt_Cut.Intent_Staged if intent else Receipt_Cut.None
	after := Receipt_Cut.None
	if intent {after = .Intent_Renamed}
	if r.end != .Open {after = .Terminal_Renamed}
	status := receipt_publish(e, project, receipt_filename(&name, int(r.slot), false), owner.work.bytes[:n],
	                          intent, before, after)
	if status != .Ok {return status}
	owner.sum = sum
	if r.end != .Open {
		seal := we.receipt_seal(sum)
		return receipt_publish(e, project, receipt_filename(&name, int(r.slot), true), seal[:], true, .Seal_Staged, .Seal_Renamed)
	}
	return .Ok
}

@(private)
op_receipt :: proc(e: ^Editor, project: i32, label: string, out: ^strings.Builder) -> we.Status {
	w, err := new(Receipt_Work, e.allocator)
	if err != nil {return .Unavailable}
	defer free(w, e.allocator)
	status, _, sum, sealed := receipt_scan(e, project, label, w)
	if !receipt_project_current(e, project) {return .Unavailable}
	if status != .Ok {return status}
	active := false
	for &run in e.runs {
		owner := run.receipt
		if owner == nil {continue}
		if owner.generation == e.registry.generation && owner.snapshot.slot == w.found.slot &&
		   owner.sum == sum && !we.terminal(e.registry.sessions[owner.registry_slot].state) {
			active = true
			break
		}
	}
	if !receipt_reply_room(out, we.RECEIPT_REPLY_MAX) {return .Unavailable}
	we.receipt_body(out, &w.found, sealed, active)
	return .Ok
}

@(private)
receipt_reply_room :: proc(out: ^strings.Builder, needed: int) -> bool {
	used := strings.builder_len(out^)
	return we.fits(u64(used), u64(needed), we.REPLY_MAX) && strings.builder_grow(out, used + needed) == nil
}

@(private)
receipt_reserve :: proc(e: ^Editor, project: i32, label: string) -> (^Receipt_Owner, we.Status) {
	if !we.receipt_label(label) {return nil, .Invalid}
	owner, err := new(Receipt_Owner, e.allocator)
	if err != nil {return nil, .Unavailable}
	moved := false
	defer if !moved {free(owner, e.allocator)}
	status, slot, _, _ := receipt_scan(e, project, label, &owner.work)
	if status != .Ok && status != .Missing {return nil, status}
	if !receipt_project_current(e, project) {return nil, .Unavailable}
	admitted := we.receipt_admission(status == .Ok, slot, e.registry.count, e.registry.capacity)
	if admitted != .Ok {return nil, admitted}
	owner.snapshot = {slot = u8(slot), label = we.small(label), profile = we.small(e.grant.profile),
	                  device = e.device, inode = e.inode}
	moved = true
	return owner, .Ok
}

@(private)
receipt_prior :: proc(e: ^Editor, project: i32, owner: ^Receipt_Owner, slot: int) -> bool {
	if !receipt_project_current(e, project) || owner.generation != e.registry.generation ||
	   owner.registry_slot != slot || owner.run_id != e.runs[slot].sched.run_id {return false}
	status, sum, sealed := receipt_read_slot(e, project, int(owner.snapshot.slot), &owner.work)
	return status == .Ok && !sealed && owner.work.current.end == .Open && sum == owner.sum
}

@(private)
receipt_advance :: proc(e: ^Editor, run: ^Run, slot: int) -> bool {
	owner := run.receipt
	project, status := editor_lock(e)
	if status == .Conflict {return true}
	if status != .Ok {return false}
	advanced := receipt_advance_locked(e, project, run, slot, owner)
	closed := posix.close(posix.FD(project)) == .OK
	return advanced && closed
}

@(private)
receipt_advance_locked :: proc(e: ^Editor, project: i32, run: ^Run, slot: int, owner: ^Receipt_Owner) -> bool {
	r := &owner.snapshot
	if !receipt_prior(e, project, owner, slot) || r.end != .Open ||
	   !we.receipt_room(u64(r.count), u64(we.receipt_size(r) - we.REVISION_LEN)) {return false}
	id, minted := new_token()
	if !minted || !we.execution_token_available(e.registry, id) {return false}
	ticket, issued := fr.sched_issue(&run.sched)
	if !issued {return false}
	when ODIN_TEST {receipt_test_issues += 1}
	if ticket.run_id != owner.run_id || ticket.serial != u32(r.count) + 1 ||
	   ticket.wave != 0 || ticket.item != 0 || ticket.step >= u32(run.plan.n_steps) {return false}
	step, node := fr.plan_step_id(run.plan, ticket.step), fr.plan_node_id(run.plan, ticket.step)
	live, owned := we.issue(e.registry, slot, id, step, node)
	if !owned || live.generation != owner.generation || live.slot != slot || live.serial != int(ticket.serial) ||
	   !we.receipt_issue(r, ticket.serial, ticket.step, step, node) {return false}
	if receipt_publish_snapshot(e, project, owner, false) != .Ok || receipt_cut(.Issue_Synced) {return false}
	when ODIN_TEST {receipt_test_evaluations += 1}
	succeeded := evaluate_run(run, ticket.step)
	if receipt_cut(.Evaluated) {return false}
	ended := we.Receipt_End.Open
	outcome := we.Outcome.Succeeded
	if succeeded {
		route := fr.plan_route(run.plan, ticket.step, transmute([]u8)run.output)
		if !fr.sched_settle_success(&run.sched, ticket, route) {return false}
		if fr.sched_terminal(&run.sched) {
			if !run.sched.has_final || run.sched.cause != .Succeeded {return false}
			ended = .Succeeded
		}
	} else {
		if !fr.sched_settle_fail(&run.sched, ticket, .Failed) ||
		   !fr.sched_terminal(&run.sched) || run.sched.cause != .Failed {return false}
		outcome, ended = .Failed, .Failed
	}
	if !we.settle(e.registry, live, succeeded, ended == .Succeeded) {return false}
	session := &e.registry.sessions[slot]
	if session.live || session.count != int(ticket.serial) ||
	   session.executions[live.serial - 1].outcome != outcome ||
	   we.terminal(session.state) != (ended != .Open) {return false}
	if !receipt_prior(e, project, owner, slot) || !we.receipt_settle(r, ticket.serial, outcome, ended) {return false}
	return receipt_publish_snapshot(e, project, owner, false) == .Ok
}

@(private)
receipt_release :: proc(e: ^Editor, run: ^Run) {
	if run.receipt != nil {
		free(run.receipt, e.allocator)
		run.receipt = nil
	}
}

@(private)
receipt_cancelled :: proc(e: ^Editor, slot: int) {
	run := &e.runs[slot]
	owner := run.receipt
	if owner == nil {return}
	fr.sched_stop(&run.sched, .Cancelled)
	defer receipt_release(e, run)
	project, status := editor_lock(e)
	if status != .Ok {return}
	if receipt_prior(e, project, owner, slot) && we.receipt_stop(&owner.snapshot) {
		_ = receipt_publish_snapshot(e, project, owner, false)
	}
	// A close error cannot undo an already published cancellation.
	_ = posix.close(posix.FD(project))
}
