#+build darwin
package appservice

import "core:fmt"
import "core:mem"
import "core:os"
import "base:runtime"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import approot "../approot"
import lc "../localconfig"
import link "../../tests/deskproof/transport/link"

@(private)
Owner_Call :: struct($T: typeid) {
	entry, completed: u32,
	value: T,
	status: File_State,
	operand, native_error: i64,
	native_set: bool,
}

@(private)
Owner_Operand :: struct {
	dir: posix.FD,
	name: [42]u8,
}

@(private)
Owner_Retirement :: struct {
	entry, completed: u32,
	operand: Owner_Operand,
	found: Owner_Call(File_State),
	pin: Desktop_Pin,
	mode, uid, links: u32,
	size: i64,
	unlink, sync: Owner_Call(bool),
	sync_attempts: u32,
	result: bool,
}

@(private)
Owner_Read :: struct {
	entry, completed: u32,
	operand: Owner_Operand,
	kind: u8,
	length, total, attempts: int,
	fd: posix.FD,
	open_error: i64,
	checked, size_ok, post_checked, stable, closed, decoded: Owner_Call(bool),
	before, after: posix.stat_t,
	image: [RECORD_SIZE]u8,
	raw_status, result: File_State,
	value: Rendezvous,
}

@(private)
Owner_Write :: struct {
	entry, completed: u32,
	operand, rename_from, rename_to: Owner_Operand,
	temp: [42]u8,
	kind: u8,
	length, total, attempts: int,
	image: [RECORD_SIZE]u8,
	value: Rendezvous,
	fd: posix.FD,
	mode, checked, closed, moved: Owner_Call(bool),
	destination: Owner_Call(File_State),
	file_sync, dir_sync: Owner_Sync,
	cleanup: Owner_Retirement,
	result: bool,
}

@(private)
Owner_Sync :: struct {
	sync: Owner_Call(bool),
	sync_attempts: u32,
}

@(private)
Owner_Close :: struct {
	entry, completed: u32,
	fault, freed, result: bool,
	fds: [3]Owner_Call(bool),
}

@(private)
Owner_Election :: struct {
	order: u32,
	duplicate: bool,
	allocation, app_meta, run_meta, lock_meta, first_chain, second_chain,
	root_match, lock_match, selection: Owner_Call(bool),
	app_open: Owner_Call(approot.Status),
	run_open, lock_open: Owner_Call(posix.FD),
	flock: Owner_Call(i32),
	busy: bool,
	attach_count: int,
	attach_open: Owner_Call(posix.FD),
	attach_close: Owner_Call(bool),
	attach_outcome: Desktop_Election,
	attach_deadline: i64,
	prior: Owner_Call(Rendezvous),
	prior_record: Owner_Read,
	root_pins, lock_pins: [2]Desktop_Pin,
	retire: [3]Owner_Retirement,
	open_check: [2]Owner_Call(File_State),
	open_operands: [2]Owner_Operand,
	owner_id, incarnation: [32]u8,
	draw_owner, draw_incarnation, transferred: u32,
	close: Owner_Close,
}

@(private)
Owner_Service_State :: struct {
	stamp: Desktop_Stamp,
	ready, pending, accepted: Rendezvous,
	attached, stopping, fault: bool,
}

@(private)
Owner_Cut :: struct {
	order: u32,
	duplicate: bool,
	client_deadline, client_chain, client_pin, client_submit,
	client_echo_live, client_confirm_chain, client_confirm_live: Owner_Call(bool),
	client_app_lock, client_serial_lock: Owner_Call(i32),
	client_ready, client_reply, client_confirm_ready: Owner_Call(Rendezvous),
	app_contended, serial_contended: bool,
	submission, submitted_wire: Rendezvous,

	poll_chain, poll_stopping, poll_selection, ready_retire, ready_publish,
	ack_live, ack_stopping, ack_publish, process_pre_retire, process_sync,
	process_retire, claim_live, rotation_publish, rotation_live: Owner_Call(bool),
	ready_reread, process_read: Owner_Call(Rendezvous),
	ready_read, process_image, client_ready_image, client_reply_image, client_confirm_image: Owner_Read,
	ready_write, rotation_write, ack_write, client_write: Owner_Write,
	ready_removal, process_pre_removal, process_removal, exit_removal: Owner_Retirement,
	rename_source, rename_target: Owner_Operand,
	rename_sync: Owner_Sync,
	exit_chain: Owner_Call(bool),
	exit_retired, exit_fault_before, exit_fault_after: bool,
	poll_failed, loop_stopped, failure_signal_before, failure_signal_after: bool,
	failure_before, failure_after, exit_before, exit_after: Owner_Service_State,
	drop: Owner_Close,
	delivery_calls: u32,
	delivery_return: bool,
	delivery_input: Rendezvous,
	fixture_submit: Owner_Write,
	open_stat: Owner_Call(File_State),
	process_rename: Owner_Call(i32),
	attached, rotation_attached, rotation_stopping: bool,
	captured_stamp, rotation_stamp: Desktop_Stamp,
	accepted_before, captured_ack, accepted_after, ready_before, ready_drawn, draining,
	rotation_before, rotation_drawn, pending_before, pending_after: Rendezvous,
}

@(private)
Owner_Stage :: enum {Idle, Taken, Drained, Renamed, Read, Claimed}

@(private)
Owner_Op :: enum u16 {
	Init = 0, Lock = 2, Probe_Lock = 3, Host_Attach = 4, Ready = 5, Freeze = 6,
	Submit = 7, Rename_Open = 8, Read_Process = 9, Consume = 10, Rotate = 11,
	Deliver = 12, Take_Ack = 13, Publish_Ack = 14, Reply = 15, Read = 16,
	Select = 17, Generation_Boundary = 18, Expire = 19, Stop = 20, Crash = 21,
	Replace_Lock = 22, Shutdown = 23,
}

@(private)
Owner_Result :: enum u16 {
	None = 1, Elected = 2, Held = 3, Host_Attached = 4, Detached = 5, Ready = 6,
	Refused = 7, Frozen = 8, Submitted = 9, Claimed = 10, Pending = 11,
	Delivered = 12, Replied = 13, Attached = 14, Invalidated = 15, Selected = 16,
	Max = 17, Cut = 18, History_Limit = 19, Acquired = 20, Contended = 21,
	Renamed = 22, Read = 23, In_Flight = 24, Fault = 25, Waiting = 26, Retired = 27,
}

@(private)
Owner_Status :: enum u8 {Observed = 1, Unavailable = 2, Failed = 3}
@(private)
Owner_Field :: enum u16 {
	None, Schedule, Chain, Election_Retirements, Setup, Ready, Claim, Rotation, Ack, Client, Shutdown, Cleanup,
}

@(private)
Owner_Step :: struct {
	status: Owner_Status,
	field: Owner_Field,
	result: Owner_Result,
	arg: i64,
	input, echoed: Rendezvous,
	called: bool,
}

@(private)
Owner_Client_Trial :: struct {
	cut: Owner_Cut,
	result: Owner_Result,
}

@(private)
Owner_History :: struct {
	home, profiles: string,
	profile_path: [approot.MAX_PATH]u8,
	app, dir, serial: posix.FD,
	o: ^Desktop_Owner,
	// Independent descriptions retained across death and replacement.
	client: Desktop_Owner,
	stage: Owner_Stage,
	physical, expired, logical_read, exited, retired, last_fault: bool,
	who, epoch, lock_epoch, submitted_at: u64,
	challenge: u64,
	deadline, expired_at: i64,
	named_ready, frozen_projection: Owner_Projection_Stamp,
	named_record: Rendezvous,
	lock_pins: [2]Desktop_Pin,
	identities: [2]Owner_Identity,
	selected: Desktop_Stamp,
	last_owner, last_incarnation: [32]u8,
	submission, submitted_wire: Rendezvous,
	frozen, claim, ack, decoded: Rendezvous,
	decoded_as: File_State,
	captured: Desktop_Stamp,
	probe: Owner_Cut,
	election: Owner_Election,
	client_trials: [dynamic]Owner_Client_Trial,
	attach_trials: []Owner_Cut,
	// Logical reads finish one client loop. Physical reads share only fixture custody.
	logical_client_terminal: bool,
	client_head: Owner_Result,
}

@(private)
owner_history :: proc(home: string, physical: bool) -> Owner_History {
	return {
		home = home, app = -1, dir = -1, serial = -1,
		physical = physical, lock_epoch = 1,
		client = {app = -1, dir = -1, lock = -1},
	}
}

@(private)
owner_prepare :: proc(h: ^Owner_History) -> bool {
	fd, status := approot.open(h.home, .Profiles, true)
	if status != .Ready || posix.close(posix.FD(fd)) != .OK {return false}
	path, located := approot.locate(h.home, .Profiles, h.profile_path[:])
	if !located {return false}
	h.profiles = path
	locator, why := lc.resolve(path, "default")
	if why != .None {return false}
	if _, reason := lc.init(&locator); reason != .None {return false}
	catalog: lc.Catalog
	if lc.catalog_change(path, {op = .Create, expected_revision = 0, expected_profile = "default", name = "other"}, &catalog) != .None {
		return false
	}
	app_fd, app_status := approot.open(h.home, .App, true)
	if app_status != .Ready {return false}
	h.app = posix.FD(app_fd)
	h.dir = open_run(h.app)
	st: posix.stat_t
	if h.dir < 0 || !dir_meta(h.dir, &st) {return false}
	lock := open_lock(h.dir, APP_LOCK)
	return lock >= 0 && posix.close(lock) == .OK
}

@(private)
owner_release_poll :: proc(h: ^Owner_History) {
	if h.stage != .Idle {
		sync.mutex_unlock(&h.o.selection)
		h.stage = .Idle
	}
	h.ack, h.claim, h.decoded = {}, {}, {}
	h.captured, h.decoded_as = {}, .Unsafe
}

@(private)
owner_drop :: proc(h: ^Owner_History) -> bool {
	owner_release_poll(h)
	if h.o == nil {return true}
	o := h.o
	h.o = nil
	h.last_fault = o.fault
	slot := &h.probe.drop
	_ = owner_close(o, &h.probe, slot)
	if !slot.freed || slot.completed <= slot.entry {return false}
	for fd in slot.fds {
		if fd.entry != 0 && (!fd.value || fd.completed <= fd.entry) {return false}
	}
	return true
}

@(private)
owner_cleanup :: proc(h: ^Owner_History) -> (errors, live: u32) {
	delete(h.client_trials)
	h.client_trials = {}
	delete(h.attach_trials)
	h.attach_trials = nil
	for closed in h.election.close.fds {
		if closed.entry != 0 && (!closed.value || closed.completed <= closed.entry) {errors += 1; live += 1}
	}
	if h.election.attach_close.entry != 0 && (!h.election.attach_close.value ||
	   h.election.attach_close.completed <= h.election.attach_close.entry) {errors += 1; live += 1}
	if !owner_drop(h) {
		errors += 1
		for fd in h.probe.drop.fds {
			if fd.entry != 0 && (!fd.value || fd.completed <= fd.entry) {live += 1}
		}
	}
	for fd in ([?]^posix.FD{&h.serial, &h.client.lock, &h.client.dir, &h.client.app, &h.dir, &h.app}) {
		if fd^ < 0 {continue}
		if posix.close(fd^) != .OK {errors += 1; live += 1}
		fd^ = -1
	}
	return
}

@(private)
owner_probe_lock :: proc(h: ^Owner_History) -> (Owner_Result, bool) {
	fd := posix.openat(h.dir, APP_LOCK, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {return .None, false}
	st: posix.stat_t
	pinned := checked_file(h.dir, APP_LOCK, fd, &st)
	got: i32 = -1
	busy := false
	if pinned {
		got = log_flock(i32(fd), 2 | 4)
		busy = got != 0 && contended()
	}
	closed := posix.close(fd) == .OK
	return .Contended if busy else .Acquired, closed && pinned && (got == 0 || busy)
}

@(private)
Owner_Name :: struct {
	state: File_State,
	image: [RECORD_SIZE]u8,
	pin: Desktop_Pin,
}

@(private)
owner_names :: proc(h: ^Owner_History) -> (named: [4]Owner_Name, ok: bool) {
	for name, i in ([4]cstring{READY_FILE, PROCESS_FILE, REPLY_FILE, OPEN_FILE}) {
		st: posix.stat_t
		named[i].state = file_at(h.dir, name, &st)
		switch named[i].state {
		case .Missing:
		case .Unsafe:
			// A name observed by fstatat can be unsafe; a failed lookup
			// other than ENOENT cannot establish a comparable witness.
			if st.st_ino == 0 {return {}, false}
			named[i].pin = pin_of(&st)
		case .Private:
			if read_record(h.dir, name, named[i].image[:]) != .Private {return {}, false}
			named[i].pin = pin_of(&st)
		}
	}
	return named, true
}

@(private)
owner_retirement_agrees :: proc(slot: ^Owner_Retirement, dir: posix.FD, name: cstring,
	before, after: Owner_Name) -> bool {
	if slot.entry == 0 {return slot^ == {} && before == after}
	if slot.operand.dir != dir || slot.operand.name != owner_name_bytes(name) ||
	   !(slot.entry < slot.found.entry && slot.found.entry < slot.found.completed &&
	   slot.found.completed < slot.completed) || slot.found.value != before.state {return false}
	switch before.state {
	case .Missing, .Unsafe:
		return slot.result == (before.state == .Missing) && slot.unlink == {} && slot.sync == {} &&
			slot.sync_attempts == 0 && before == after
	case .Private:
		if slot.pin != before.pin || !(slot.found.completed < slot.unlink.entry &&
		   slot.unlink.entry < slot.unlink.completed && slot.unlink.completed < slot.completed) {return false}
		if !slot.unlink.value {
			return !slot.result && slot.sync == {} && slot.sync_attempts == 0 && before == after
		}
		return after.state == .Missing && slot.sync_attempts >= 1 && slot.sync_attempts <= 32 &&
			slot.sync.operand == i64(dir) && slot.unlink.completed < slot.sync.entry &&
			slot.sync.entry < slot.sync.completed && slot.sync.completed < slot.completed &&
			slot.sync.value == slot.result
	}
	return false
}

@(private)
owner_election_agrees :: proc(h: ^Owner_History, before, after: [4]Owner_Name) -> bool {
	e := &h.election
	if e.duplicate || e.allocation.entry == 0 || before[3] != after[3] ||
	   (e.attach_close.entry != 0 && !e.attach_close.value) {return false}
	prior := &e.prior_record
	if prior.entry != 0 {
		if e.second_chain.completed >= e.prior.entry || !e.second_chain.value ||
		   e.prior.entry >= prior.entry || prior.completed >= e.prior.completed ||
		   prior.operand.dir != e.run_open.value || prior.operand.name != owner_name_bytes(READY_FILE) ||
		   prior.kind != 1 || prior.length != RECORD_SIZE || prior.result != e.prior.status ||
		   prior.value != e.prior.value {return false}
		if before[0].state == .Private &&
		   (prior.raw_status != .Private || prior.total != RECORD_SIZE || prior.image != before[0].image ||
		    pin_of(&prior.before) != before[0].pin || prior.decoded.entry == 0) {return false}
	}
	wants_retire := e.prior.completed != 0 && (e.prior.status != .Private || e.root_match.value && e.lock_match.value)
	previous := e.prior.completed
	if e.lock_match.completed != 0 {previous = e.lock_match.completed}
	for name, i in ([3]cstring{READY_FILE, PROCESS_FILE, REPLY_FILE}) {
		slot := &e.retire[i]
		if wants_retire != (slot.entry != 0) ||
		   (wants_retire && slot.entry <= previous) ||
		   !owner_retirement_agrees(slot, e.run_open.value, name, before[i], after[i]) {return false}
		wants_retire = wants_retire && slot.result
		previous = slot.completed
	}
	if (e.open_check[0].entry != 0) != wants_retire {return false}
	if (e.open_check[1].entry != 0) != (wants_retire && e.open_check[0].value != .Unsafe) {return false}
	if e.transferred != 0 {
		return e.selection.value && e.selection.completed < e.transferred && e.close == {}
	}
	if !e.allocation.value {return e.close == {}}
	if !e.close.freed || e.close.completed <= e.close.entry {return false}
	for close in e.close.fds {
		if close.entry != 0 && (!close.value || close.completed <= close.entry) {return false}
	}
	return true
}

@(private)
owner_lock :: proc(h: ^Owner_History, who: u64) -> Owner_Step {
	probe, probed := owner_probe_lock(h)
	if !probed {return {status = .Failed, field = .Chain, result = .None, arg = i64(who)}}
	if h.o != nil {
		if probe != .Contended {return {status = .Failed, field = .Chain, result = .None, arg = i64(who)}}
		return {status = .Observed, field = .None, result = .Held, arg = i64(who)}
	}
	if probe != .Acquired {return {status = .Failed, field = .Chain, result = .None, arg = i64(who)}}
	if h.epoch == 2 {
		return {status = .Observed, field = .None, result = .History_Limit if h.physical else .Held, arg = i64(who)}
	}
	before, read_before := owner_names(h)
	if !read_before {return {status = .Failed, field = .Chain}}
	if h.attach_trials == nil {
		// A real continuation waits 15 ms under one five-second deadline.
		// Overflow is still checked inside the observer without changing Open.
		capacity :: int(OPEN_LIMIT / (15 * time.Millisecond)) + 3
		trials, err := make([]Owner_Cut, capacity)
		if err != nil {return {status = .Failed, field = .Setup}}
		h.attach_trials = trials
	}
	o, elected := owner_open(h.home, context.allocator, &h.election, h.attach_trials)
	h.o = o
	after, read_after := owner_names(h)
	if !read_after {return {status = .Failed, field = .Chain}}
	if !owner_election_agrees(h, before, after) {return {status = .Failed, field = .Election_Retirements}}
	result := Owner_Result.Refused
	if elected == .Elected && o != nil {
		selected := desktop_owner_observe(o)
		custody, checked := owner_probe_lock(h)
		if !checked || custody != .Contended || !desktop_stamp_valid(selected) ||
		   selected.selection_generation != 1 || o.ready != {} ||
		   o.owner_id == h.last_owner || o.incarnation == h.last_incarnation ||
		   after[0].state != .Missing || after[1].state != .Missing || after[2].state != .Missing ||
		   after[3] != before[3] {return {status = .Failed, field = .Chain}}
		h.last_owner, h.last_incarnation = o.owner_id, o.incarnation
		h.lock_pins[h.lock_epoch - 1] = o.lock_pin
		h.identities[h.epoch] = {who, o.owner_id, o.incarnation, o.pin}
		h.challenge = 1
		h.who, h.selected = who, selected
		h.epoch += 1
		h.logical_read, h.exited, h.retired, h.last_fault = false, false, false, false
		result = .Elected
	} else if o != nil || elected != .Refused {
		return {status = .Failed, field = .Chain, result = .None, arg = i64(who)}
	} else {
		custody, checked := owner_probe_lock(h)
		if !checked || custody != .Acquired {return {status = .Failed, field = .Chain}}
	}
	return {status = .Observed, field = .None, result = result, arg = i64(who)}
}

@(private)
owner_prepare_client :: proc(h: ^Owner_History) -> bool {
	o := h.o
	if o == nil || h.serial >= 0 {return false}
	client := &h.client
	client.home, client.pin, client.lock_pin = h.home, o.pin, o.lock_pin
	client.app = posix.openat(o.app, ".", {.CLOEXEC, .DIRECTORY, .NOFOLLOW})
	if client.app < 0 {return false}
	client.dir = posix.openat(client.app, "run", {.CLOEXEC, .DIRECTORY, .NOFOLLOW})
	if client.dir < 0 {return false}
	client.lock = posix.openat(client.dir, APP_LOCK, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if client.lock < 0 || !owner_chain(client) {return false}
	h.serial = open_lock(client.dir, OPEN_LOCK)
	return h.serial >= 0 && log_flock(i32(h.serial), 2 | 4) == 0
}

@(private)
owner_service_state :: proc(o: ^Desktop_Owner) -> Owner_Service_State {
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	return {o.stamp, o.ready, o.pending, o.accepted, o.attached, o.stopping, o.fault}
}

// Selection is held by the staged caller, just as in the service loop.
@(private)
owner_record_poll_failure :: proc(h: ^Owner_History) {
	h.probe.failure_before = owner_service_state(h.o)
	owner_poll_failed(h.o, &h.o.signal, &h.probe)
	h.probe.failure_after = owner_service_state(h.o)
}

@(private)
owner_ready_step :: proc(h: ^Owner_History, target: i64) -> Owner_Step {
	if h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
	o := h.o
	custody, probed := owner_probe_lock(h)
	if !probed || custody != (.Acquired if o == nil else .Contended) {return {status = .Failed, field = .Chain}}
	before, measured := owner_names(h)
	if !measured {return {status = .Failed, field = .Ready}}
	result := Owner_Step{status = .Observed, result = .Refused, arg = target}
	if o == nil || u64(abs(target)) != h.who {return owner_check_ready_effect(h, before, result)}
	sync.mutex_lock(&o.selection)
	defer sync.mutex_unlock(&o.selection)
	h.probe.loop_stopped = signal_stopped(&o.signal)
	if h.probe.loop_stopped || o.fault || owner_stopping(o) {
		h.probe.failure_before = owner_service_state(o)
		if !h.probe.loop_stopped {return {status = .Failed, field = .Ready}}
		return owner_check_ready_effect(h, before, result)
	}
	more, ok := poll_prefix(o, &h.probe)
	if !ok {
		owner_record_poll_failure(h)
		return owner_check_ready_effect(h, before, result)
	}
	if !more {return owner_check_ready_effect(h, before, result)}
	stamp: Desktop_Stamp
	{
		sync.mutex_lock(&o.state)
		defer sync.mutex_unlock(&o.state)
		h.probe.attached = poll_attached_stamp(o, &stamp)
		h.probe.captured_stamp = stamp
	}
	publish, refresh, prepared := poll_ready_prepare(o, stamp, &h.probe)
	if publish && target < 0 {return {status = .Unavailable, field = .Ready}}
	if refresh {more, ok = poll_ready_finish(o, publish, &h.probe)}
	else {more, ok = false, prepared}
	if !ok {owner_record_poll_failure(h)}
	if more && ok {
		if target < 0 && !h.physical {return {status = .Unavailable, field = .Ready}}
		result.result = .Ready
	}
	return owner_check_ready_effect(h, before, result)
}

@(private)
owner_check_ready_effect :: proc(h: ^Owner_History, before: [4]Owner_Name, step: Owner_Step) -> Owner_Step {
	after, checked := owner_names(h)
	cut := &h.probe
	if !checked || before[1] != after[1] || before[2] != after[2] || before[3] != after[3] ||
	   (cut.ready_write.entry != 0 && cut.ready_removal.entry != 0) {return {status = .Failed, field = .Ready}}
	if cut.ready_write.entry != 0 {
		w := &cut.ready_write
		if w.operand.name != owner_name_bytes(READY_FILE) || w.operand.dir != h.o.dir ||
		   w.kind != 1 || w.length != RECORD_SIZE || w.value != h.o.ready {return {status = .Failed, field = .Ready}}
		if w.moved.value {
			if after[0].state != .Private || after[0].image != w.image {return {status = .Failed, field = .Ready}}
		} else if before[0] != after[0] {return {status = .Failed, field = .Ready}}
		if w.cleanup.entry != 0 && !w.cleanup.result {return {status = .Failed, field = .Cleanup}}
	} else {
		dir := h.dir if h.o == nil else h.o.dir
		if !owner_retirement_agrees(&cut.ready_removal, dir, READY_FILE, before[0], after[0]) {
			return {status = .Failed, field = .Ready}
		}
	}
	if step.result == .Ready && (h.o == nil || cut.ready_read.entry == 0 ||
	   after[0].state != .Private || cut.ready_read.image != after[0].image ||
	   cut.ready_read.result != .Private || cut.ready_read.value != h.o.ready ||
	   cut.captured_stamp != h.o.ready.stamp) {return {status = .Failed, field = .Ready}}
	return step
}

@(private)
owner_shutdown :: proc(h: ^Owner_History, allow: bool) -> Owner_Step {
	o := h.o
	if o == nil || h.stage != .Idle || h.exited {return {status = .Unavailable, field = .Schedule}}
	sync.mutex_lock(&o.selection)
	defer sync.mutex_unlock(&o.selection)
	h.probe.loop_stopped = signal_stopped(&o.signal)
	if !h.probe.loop_stopped {return {status = .Unavailable, field = .Schedule}}
	// No approved stimulus forces an unlink to fail against intact private READY.
	if !allow {return {status = .Unavailable, field = .Shutdown}}
	before, measured := owner_names(h)
	if !measured {return {status = .Failed, field = .Shutdown}}
	h.probe.exit_before = owner_service_state(o)
	reason := owner_exit(o, &h.probe)
	h.exited, h.retired = true, h.probe.exit_retired
	h.probe.exit_after = owner_service_state(o)
	after, checked := owner_names(h)
	custody, probed := owner_probe_lock(h)
	if !checked || !probed || custody != .Contended ||
	   reason != ("desktop-owner" if o.fault else "") || h.probe.exit_after.stamp != {} ||
	   !owner_retirement_agrees(&h.probe.exit_removal, o.dir, READY_FILE, before[0], after[0]) ||
	   before[1] != after[1] || before[2] != after[2] || before[3] != after[3] {
		return {status = .Failed, field = .Shutdown}
	}
	return {status = .Observed, result = .Retired if h.retired else .Fault, arg = 1}
}

@(private)
owner_begin_poll :: proc(h: ^Owner_History) -> bool {
	if h.o == nil || h.stage != .Idle {return false}
	sync.mutex_lock(&h.o.selection)
	h.stage = .Taken
	more, ok := poll_take(h.o, &h.captured, &h.ack, &h.probe)
	if !ok {owner_record_poll_failure(h)}
	if !more {owner_release_poll(h)}
	return more && ok
}

@(private)
owner_drain :: proc(h: ^Owner_History, allow: bool) -> Owner_Step {
	if h.stage != .Taken {return {status = .Unavailable, field = .Schedule}}
	ack := h.ack
	more, ok := poll_ready(h.o, h.captured, &h.probe)
	if !ok {
		owner_record_poll_failure(h)
		owner_release_poll(h)
		return {status = .Failed, field = .Ready}
	}
	if !more {
		owner_release_poll(h)
		return {status = .Observed, field = .None, result = .Refused, input = ack}
	}
	if poll_ack_eligible(h.o, h.captured, ack, &h.probe) {
		// An eligible ack needs a real failure against an intact private target.
		if !allow {return {status = .Unavailable, field = .Ack}}
		if !poll_ack_publish(h.o, ack, &h.probe) {
			owner_record_poll_failure(h)
			owner_release_poll(h)
			return {status = .Observed, result = .Fault, input = ack}
		}
	}
	h.ack = {}
	h.stage = .Drained
	if h.probe.ack_publish.entry != 0 {return {status = .Observed, field = .None, result = .Replied, input = ack, echoed = ack}}
	return {status = .Observed, field = .None, result = .Refused, input = ack}
}

@(private)
owner_rename_step :: proc(h: ^Owner_History) -> Owner_Step {
	if h.stage == .Idle {
		o := h.o
		if o == nil {return {status = .Unavailable, field = .Schedule}}
		sync.mutex_lock(&o.state)
		outstanding := o.accepted != {}
		sync.mutex_unlock(&o.state)
		// A whole poll would drain this mailbox before claiming. In the
		// historical isolated claim that effect is forbidden.
		if outstanding {return {status = .Unavailable, field = .Ack}}
		if !owner_begin_poll(h) {return {status = .Failed, field = .Claim}}
		drain := owner_drain(h, true)
		if drain.status != .Observed {return drain}
	}
	if h.stage != .Drained {return {status = .Unavailable, field = .Schedule}}
	more, ok := poll_rename(h.o, &h.probe)
	if !more || !ok {
		if !ok {owner_record_poll_failure(h)}
		owner_release_poll(h)
		return {status = .Failed, field = .Claim}
	}
	h.stage = .Renamed
	return {status = .Observed, field = .None, result = .Renamed, arg = i64(h.submitted_at), input = h.submitted_wire}
}

@(private)
owner_read_process :: proc(h: ^Owner_History) -> Owner_Step {
	if h.stage != .Renamed {return {status = .Unavailable, field = .Schedule}}
	h.decoded, h.decoded_as = poll_read(h.o, &h.probe)
	h.stage = .Read
	if h.decoded_as != .Private {return {status = .Failed, field = .Claim}}
	return {status = .Observed, field = .None, result = .Read, arg = i64(h.submitted_at), input = h.decoded}
}

@(private)
owner_consume :: proc(h: ^Owner_History) -> Owner_Step {
	read_error: Owner_Step
	if !h.physical {
		rename := owner_rename_step(h)
		if rename.status != .Observed {return rename}
		// Even a bad decode still reaches PROCESS retirement.
		read := owner_read_process(h)
		if read.status != .Observed {read_error = read}
	}
	if h.stage != .Read {return {status = .Unavailable, field = .Schedule}}
	request := h.decoded
	valid, ok := poll_consume(h.o, h.captured, request, h.decoded_as, &h.probe)
	h.decoded, h.decoded_as = {}, .Unsafe
	if !ok {
		owner_record_poll_failure(h)
		owner_release_poll(h)
		if read_error.status != {} {return read_error}
		return {status = .Failed, field = .Claim}
	}
	if !valid {
		owner_release_poll(h)
		if read_error.status != {} {return read_error}
		return {status = .Observed, field = .None, result = .Refused, arg = i64(h.submitted_at), input = request}
	}
	h.stage, h.claim = .Claimed, request
	return {status = .Observed, field = .None, result = .Claimed, arg = i64(h.submitted_at), input = request}
}

@(private)
owner_rotate_step :: proc(h: ^Owner_History, allow: bool) -> Owner_Step {
	if h.stage != .Claimed {return {status = .Unavailable, field = .Schedule}}
	request := h.claim
	prepared := poll_rotate_prepare(h.o, request, &h.probe)
	if prepared && !allow {return {status = .Unavailable, field = .Rotation}}
	if !prepared || !poll_rotate_finish(h.o, request, &h.probe) {
		owner_record_poll_failure(h)
		owner_release_poll(h)
		return {status = .Observed, result = .Refused, arg = i64(allow), input = request}
	}
	h.challenge = 2
	owner_release_poll(h)
	return {status = .Observed, field = .None, result = .Pending if h.probe.pending_after == request else .Refused, arg = 1, input = request}
}

@(private)
Owner_Callback :: struct {
	calls: u32,
	accept: bool,
	path, profile: string,
}

@(private)
owner_accept :: proc(user: rawptr) -> bool {
	call := (^Owner_Callback)(user)
	call.calls += 1
	return call.accept
}

@(private)
owner_select_catalog :: proc(user: rawptr) -> bool {
	call := (^Owner_Callback)(user)
	call.calls += 1
	catalog: lc.Catalog
	if lc.catalog_observe(call.path, &catalog) != .None {return false}
	current := lc.name_string(&catalog.active)
	if current == call.profile {return true}
	return lc.catalog_change(call.path, {
		op = .Switch, expected_revision = catalog.revision, expected_profile = current, name = call.profile,
	}, &catalog) == .None
}

@(private)
owner_select_step :: proc(h: ^Owner_History, profile: i64) -> Owner_Step {
	if h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
	o := h.o
	if o == nil {return {status = .Failed, field = .Chain}}
	stamp := desktop_owner_observe(o)
	check := Owner_Callback{accept = true}
	if !desktop_owner_select(o, stamp, &check, owner_accept) || check.calls != 1 {return {status = .Failed, field = .Chain}}
	change := Owner_Callback{path = h.profiles, profile = "default" if profile == 1 else "other"}
	if !desktop_owner_change(o, &change, owner_select_catalog) || change.calls != 1 {return {status = .Failed, field = .Chain}}
	selected := desktop_owner_observe(o)
	if selected == {} {
		catalog: lc.Catalog
		if o.generation != max(u64) || lc.catalog_observe(h.profiles, &catalog) != .None {
			return {status = .Failed, field = .Chain}
		}
		member, found := lc.catalog_find(&catalog, lc.name_string(&catalog.active))
		if !found {return {status = .Failed, field = .Chain}}
		h.selected.profile, h.selected.profile_n = catalog.active.buf, catalog.active.n
		h.selected.catalog_revision, h.selected.member_generation = catalog.revision, catalog.members[member].generation
		h.selected.selection_generation = 0
	} else {h.selected = selected}
	return {status = .Observed, field = .None, result = .Invalidated if selected == {} else .Selected, arg = profile}
}

@(private)
owner_submit_step :: proc(h: ^Owner_History, fault: i64) -> Owner_Step {
	if h.frozen == {} || h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
	if h.submission.nonce == {} {
		h.submission = h.frozen
		h.submission.nonce[0] = 1
		if h.deadline == 0 {h.deadline = time.tick_add(time.tick_now(), OPEN_LIMIT)._nsec}
		h.submission.expiry = h.deadline
	}
	request := h.submission
	// The serialized deadline and the fault on this submission are separate.
	request.lock.device ~= u64(fault == 1)
	if fault == 2 {request.materialized = !request.materialized}
	if fault == 3 {request.expiry = 1}
	st: posix.stat_t
	if file_at(h.dir, OPEN_FILE, &st) != .Missing ||
	   !publish_rendezvous_sample(h.dir, OPEN_FILE, 2, request, &h.probe, &h.probe.fixture_submit) {
		return {status = .Failed, field = .Claim}
	}
	h.submitted_at, h.submitted_wire = h.epoch, request
	return {status = .Observed, field = .None, result = .Submitted, arg = fault, input = request}
}

@(private)
owner_probe_client :: proc(h: ^Owner_History, deadline: time.Tick,
	request: ^Rendezvous, cut: ^Owner_Cut) -> (result: Owner_Result, closed: bool) {
	held := true
	done, election, echo := attach_attempt(&h.client, h.serial, deadline, &held, request, cut)
	if cut.client_app_lock.entry != 0 && cut.client_app_lock.value == 0 &&
	   log_flock(i32(h.client.lock), 8) != 0 {return .None, false}
	if echo.nonce != {} {election = attach_confirm(&h.client, request^, echo, cut)}
	if !done {return .Waiting, true}
	return .Attached if election == .Attached else .Refused, true
}

@(private)
owner_client_step :: proc(h: ^Owner_History, nonce: i64) -> Owner_Step {
	if !h.physical && h.logical_client_terminal {return {status = .Unavailable, field = .Client}}
	if h.serial < 0 || h.submission == {} {return {status = .Failed, field = .Client}}
	reply, state := read_rendezvous(h.dir, REPLY_FILE, 3)
	if state != .Private {return {status = .Failed, field = .Client}}
	request := h.submission
	request.nonce[0] = u8(nonce)
	deadline := time.Tick{_nsec = h.submission.expiry}
	result, ok := owner_probe_client(h, deadline, &request, &h.probe)
	h.client_head = result
	stored := true
	for ok && !h.physical && result == .Waiting {
		time.sleep(15 * time.Millisecond)
		retry: Owner_Client_Trial
		result, ok = owner_probe_client(h, deadline, &request, &retry.cut)
		retry.result = result
		if stored {
			_, err := append(&h.client_trials, retry)
			stored = err == nil
		}
	}
	if !ok || !stored {return {status = .Failed, field = .Client}}
	if !h.physical {
		h.logical_client_terminal = result != .Waiting
		h.logical_read = true
	}
	return {status = .Observed, field = .None, result = result, arg = nonce, input = reply}
}

@(private)
owner_dispatch :: proc(h: ^Owner_History, op: Owner_Op, arg: i64) -> Owner_Step {
	clear(&h.client_trials)
	h.client_head = .None
	for i in 0 ..< h.election.attach_count {h.attach_trials[i] = {}}
	h.probe = {}
	h.election = {}
	o := h.o
	switch op {
	case .Init:
		return {status = .Observed, field = .None, result = .None}
	case .Lock:
		if h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
		return owner_lock(h, u64(arg))
	case .Probe_Lock:
		result, ok := owner_probe_lock(h)
		return {status = .Observed if ok else .Failed, field = .Chain, result = result, arg = arg}
	case .Host_Attach:
		if o == nil {return {status = .Failed, field = .Chain}}
		desktop_owner_attached(o, arg == 1)
		return {status = .Observed, field = .None, result = .Host_Attached if arg == 1 else .Detached, arg = arg}
	case .Ready:
		return owner_ready_step(h, arg)
	case .Freeze:
		if o == nil || h.frozen != {} || h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
		r, found := read_rendezvous(h.dir, READY_FILE, 1)
		stamp := desktop_owner_observe(o)
		if found != .Private || r != o.ready || r.stamp != stamp {return {status = .Failed, field = .Ready}}
		if _, ok := desktop_owner_launch(o, stamp); !ok || !owner_prepare_client(h) {return {status = .Failed, field = .Client}}
		h.frozen = r
		return {status = .Observed, field = .None, result = .Frozen}
	case .Submit:
		return owner_submit_step(h, arg)
	case .Rename_Open:
		return owner_rename_step(h)
	case .Read_Process:
		return owner_read_process(h)
	case .Consume:
		return owner_consume(h)
	case .Rotate:
		return owner_rotate_step(h, arg == 1)
	case .Deliver:
		if o == nil {return {status = .Failed, field = .Chain}}
		sync.mutex_lock(&o.state)
		pending := o.pending
		sync.mutex_unlock(&o.state)
		call := Owner_Callback{accept = arg == 1}
		desktop_owner_deliver(o, &call, owner_accept)
		if call.calls > 1 {return {status = .Failed, field = .Claim}}
		h.probe.delivery_calls = u32(call.calls)
		if call.calls != 0 {
			h.probe.delivery_return = call.accept
			h.probe.delivery_input = pending
		}
		return {status = .Observed, field = .None, result = .Delivered if call.calls == 1 && call.accept else .Refused,
			arg = arg, input = pending, called = call.calls == 1}
	case .Take_Ack:
		if h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
		if !owner_begin_poll(h) || h.ack == {} {return {status = .Failed, field = .Ack}}
		return {status = .Observed, field = .None, result = .In_Flight, input = h.ack}
	case .Publish_Ack:
		step := owner_drain(h, arg == 1)
		step.arg = arg
		if step.status == .Observed && h.stage == .Drained {
			st: posix.stat_t
			switch file_at(h.o.dir, OPEN_FILE, &st) {
			case .Missing:
				more, ok := poll_rename(h.o, &h.probe)
				if !ok {owner_record_poll_failure(h)}
				owner_release_poll(h)
				if more || !ok {return {status = .Failed, field = .Claim}}
			case .Unsafe: return {status = .Failed, field = .Claim}
			case .Private: // The queued OPEN belongs to a subsequent claim cut.
			}
		}
		return step
	case .Reply:
		if h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
		if !owner_begin_poll(h) {return {status = .Failed, field = .Ack}}
		step := owner_drain(h, true)
		if step.status == .Observed {owner_release_poll(h)}
		return step
	case .Read:
		return owner_client_step(h, arg)
	case .Select:
		return owner_select_step(h, arg)
	case .Generation_Boundary:
		if o == nil || h.stage != .Idle {return {status = .Unavailable, field = .Schedule}}
		if o.fault || owner_stopping(o) {
			call: Owner_Callback
			ok := desktop_owner_change(o, &call, owner_accept)
			return {status = .Observed if !ok && call.calls == 0 else .Failed, field = .Chain, result = .Refused}
		}
		sync.mutex_lock(&o.selection)
		defer sync.mutex_unlock(&o.selection)
		sync.mutex_lock(&o.state)
		defer sync.mutex_unlock(&o.state)
		if o.generation != 1 || o.stamp.selection_generation != 1 || h.frozen != {} {return {status = .Unavailable, field = .Schedule}}
		o.generation, o.stamp.selection_generation = max(u64), max(u64)
		h.selected = o.stamp
		return {status = .Observed, field = .None, result = .Max}
	case .Expire:
		if h.deadline == 0 {h.deadline = time.tick_now()._nsec}
		for {
			now := time.tick_now()._nsec
			if now >= h.deadline {h.expired_at = now; break}
			time.sleep(time.Millisecond)
		}
		h.expired = true
		return {status = .Observed, field = .None, result = .Cut}
	case .Stop:
		if o == nil {return {status = .Failed, field = .Chain}}
		desktop_owner_stop(o)
		return {status = .Observed, field = .None, result = .Cut}
	case .Crash:
		if !owner_drop(h) {return {status = .Failed, field = .Cleanup}}
		return {status = .Observed, field = .None, result = .Cut}
	case .Replace_Lock:
		if h.lock_epoch != 1 || !owner_drop(h) {return {status = .Failed, field = .Cleanup}}
		if log_renameat(i32(h.dir), APP_LOCK, i32(h.dir), "deskproof-old.lock") != 0 {return {status = .Failed, field = .Chain}}
		fd := open_lock(h.dir, APP_LOCK)
		if fd < 0 || posix.close(fd) != .OK || !sync_record(h.dir) {return {status = .Failed, field = .Chain}}
		h.lock_epoch = 2
		return {status = .Observed, field = .None, result = .Cut}
	case .Shutdown:
		return owner_shutdown(h, arg == 1)
	}
	return {status = .Failed, field = .Schedule}
}

@(private)
owner_request :: proc(request: link.Request) -> (Owner_Op, i64, bool) {
	cur := link.Cursor{data = request.frame.body}
	action := link.get_be(&cur, u8)
	code := link.get_be(&cur, u16)
	if request.index == 0 {
		return .Init, 0, action == 1 && code == 0 && link.exact(&cur)
	}
	if action != 2 || code < 2 || code > 23 {return .Init, 0, false}
	op := Owner_Op(code)
	arg: i64
	valid := true
	switch op {
	case .Init: valid = false
	case .Lock, .Probe_Lock, .Read, .Select:
		arg = i64(link.get_be(&cur, u16))
		valid = arg == 1 || arg == 2
	case .Ready:
		arg = link.get_i64(&cur)
		valid = arg >= -2 && arg <= 2 && arg != 0
	case .Host_Attach, .Rotate, .Deliver, .Publish_Ack, .Shutdown:
		arg = i64(link.get_bool(&cur))
	case .Submit:
		arg = i64(link.get_be(&cur, u16)) - 1
		valid = arg >= 0 && arg <= 3
	case .Freeze, .Rename_Open, .Read_Process, .Consume, .Take_Ack, .Reply,
	     .Generation_Boundary, .Expire, .Stop, .Crash, .Replace_Lock:
	}
	return op, arg, valid && link.exact(&cur)
}

@(private)
Owner_Projection_Stamp :: struct {who, epoch, lock, generation, profile, challenge: u64}

@(private)
Owner_Projection_Request :: struct {
	stamp: Owner_Projection_Stamp,
	nonce: u64,
	chain, materialized, live: bool,
}

@(private)
Owner_Projection :: struct {
	stamp, ready: Owner_Projection_Stamp,
	frozen, wire, claimed, pending, accepted, reply: Owner_Projection_Request,
	host_attached: bool,
	submitted_at: u64,
	expired, accepting, physical: bool,
	ready_bytes: Owner_Projection_Stamp,
	ack: Owner_Projection_Request,
	fault, retired: bool,
	process_bytes: Owner_Projection_Request,
	decoded: bool,
}

@(private)
Owner_Identity :: struct {
	who: u64,
	owner, incarnation: [32]u8,
	root: Desktop_Pin,
}

@(private)
owner_profile_symbol :: proc(stamp: Desktop_Stamp) -> u64 {
	stamp := stamp
	if int(stamp.profile_n) > len(stamp.profile) {return 0}
	switch string(stamp.profile[:stamp.profile_n]) {
	case "default": return 1
	case "other": return 2
	}
	return 0
}

@(private)
owner_record_symbol :: proc(h: ^Owner_History, r: Rendezvous) -> (Owner_Projection_Stamp, bool) {
	if r == {} {return {}, true}
	lock: u64
	for pin, i in h.lock_pins {
		if pin != {} && r.lock == pin {lock = u64(i + 1)}
	}
	for identity, i in h.identities {
		if identity.who == 0 || r.stamp.owner != identity.owner ||
		   r.incarnation != identity.incarnation || r.stamp.root != identity.root {continue}
		profile := owner_profile_symbol(r.stamp)
		if profile == 0 || lock == 0 || r.challenge == {} {return {}, false}
		return {identity.who, u64(i + 1), lock, r.stamp.selection_generation, profile, h.challenge}, true
	}
	return {}, false
}

@(private)
owner_request_symbol :: proc(h: ^Owner_History, r: Rendezvous) -> (Owner_Projection_Request, bool) {
	if r == {} {return {}, true}
	frozen := h.frozen
	if frozen == {} || r.stamp != frozen.stamp || r.incarnation != frozen.incarnation ||
	   r.challenge != frozen.challenge || r.nonce != h.submission.nonce || r.nonce == {} ||
	   (r.expiry != 1 && r.expiry != h.submission.expiry) {return {}, false}
	return {h.frozen_projection, 1, r.lock == frozen.lock,
		r.profiles == frozen.profiles && r.materialized == frozen.materialized,
		r.expiry != 1 && r.expiry == h.submission.expiry}, true
}

// The observed cache, live stamp and named file remain separate values.
@(private)
owner_project :: proc(h: ^Owner_History, names: [4]Owner_Name) -> (p: Owner_Projection, live: Owner_Service_State, ok: bool) {
	p.stamp.lock, p.stamp.epoch, p.stamp.challenge = h.lock_epoch, h.epoch, h.challenge
	p.stamp.profile = owner_profile_symbol(h.selected)
	p.stamp.generation = h.selected.selection_generation
	p.physical, p.accepting, p.expired = h.physical, h.epoch == 0, h.expired
	p.submitted_at, p.fault, p.retired = h.submitted_at, h.last_fault, h.retired
	for name in names {
		if name.state == .Unsafe {return {}, {}, false}
	}
	if names[0].state == .Private {
		image := names[0].image
		record, decoded := record_decode(&image, 1)
		if !decoded {return {}, {}, false}
		if record != h.named_record {
			// Only a recorded native move can bind a fresh publication.
			write := &h.probe.ready_write
			if h.probe.rotation_write.entry != 0 {write = &h.probe.rotation_write}
			if !write.moved.value || write.value != record || write.image != image {return {}, {}, false}
			bound, known := owner_record_symbol(h, record)
			if !known {return {}, {}, false}
			h.named_record, h.named_ready = record, bound
		}
		if h.physical {p.ready_bytes = h.named_ready}
	} else {
		h.named_record, h.named_ready = {}, {}
	}
	if h.o != nil {
		live = owner_service_state(h.o)
		p.stamp.who = h.who
		p.host_attached, p.accepting, p.fault = live.attached, !live.stopping && !live.fault, live.fault
		if live.stamp != {} && !live.stopping {
			if live.stamp.owner != h.o.owner_id || live.stamp.root != h.o.pin ||
			   live.stamp.selection_generation != h.o.generation {return {}, {}, false}
			h.selected = live.stamp
			p.stamp.generation, p.stamp.profile = live.stamp.selection_generation, owner_profile_symbol(live.stamp)
		}
		if p.accepting && live.stamp != {} && h.named_record != {} && live.ready == h.named_record &&
		   live.stamp == h.named_record.stamp {
			p.ready = h.named_ready
		}
	}
	if h.frozen != {} {
		if h.frozen_projection == {} {
			if h.frozen != h.named_record || h.named_ready == {} {return {}, {}, false}
			h.frozen_projection = h.named_ready
		}
		p.frozen = {h.frozen_projection, 1, true, h.frozen.materialized, true}
	}
	ok = true
	records := [4]Rendezvous{h.claim, live.pending, live.accepted, h.ack}
	projections := [4]^Owner_Projection_Request{&p.claimed, &p.pending, &p.accepted, &p.ack}
	for record, i in records {
		part, valid := owner_request_symbol(h, record)
		if !valid {return {}, {}, false}
		projections[i]^ = part
	}
	file_projections := [3]^Owner_Projection_Request{&p.process_bytes, &p.reply, &p.wire}
	for i in 0 ..< len(file_projections) {
		name := names[i+1]
		if name.state == .Missing {continue}
		image := name.image
		record, decoded := record_decode(&image, 3 if i == 1 else 2)
		if !decoded || (i != 1 && record != h.submitted_wire) ||
		   (i == 1 && record != h.submission) {return {}, {}, false}
		part, valid := owner_request_symbol(h, record)
		if !valid {return {}, {}, false}
		file_projections[i]^ = part
	}
	if !h.physical && h.logical_read {p.reply = {}}
	p.decoded = h.stage == .Read && h.decoded_as == .Private
	return
}

@(private)
owner_put_stamp :: proc(cur: ^link.Cursor, stamp: Owner_Projection_Stamp) {
	for v in ([6]u64{stamp.who, stamp.epoch, stamp.lock, stamp.generation, stamp.profile, stamp.challenge}) {
		link.put_be(cur, v)
	}
}

@(private)
owner_put_request :: proc(cur: ^link.Cursor, request: Owner_Projection_Request) {
	owner_put_stamp(cur, request.stamp)
	link.put_be(cur, request.nonce)
	link.put_bool(cur, request.chain)
	link.put_bool(cur, request.materialized)
	link.put_bool(cur, request.live)
}

@(private)
owner_put_projection :: proc(cur: ^link.Cursor, p: Owner_Projection) {
	owner_put_stamp(cur, p.stamp)
	owner_put_stamp(cur, p.ready)
	for r in ([6]Owner_Projection_Request{p.frozen, p.wire, p.claimed, p.pending, p.accepted, p.reply}) {
		owner_put_request(cur, r)
	}
	link.put_bool(cur, p.host_attached)
	link.put_be(cur, p.submitted_at)
	link.put_bool(cur, p.expired)
	link.put_bool(cur, p.accepting)
	link.put_bool(cur, p.physical)
	owner_put_stamp(cur, p.ready_bytes)
	owner_put_request(cur, p.ack)
	link.put_bool(cur, p.fault)
	link.put_bool(cur, p.retired)
	owner_put_request(cur, p.process_bytes)
	link.put_bool(cur, p.decoded)
}

@(private)
owner_put_pin :: proc(cur: ^link.Cursor, pin: Desktop_Pin) {
	link.put_be(cur, pin.device)
	link.put_be(cur, pin.inode)
}

@(private)
owner_put_image :: proc(cur: ^link.Cursor, record: Rendezvous, kind: u8) {
	image: [RECORD_SIZE]u8
	if record != {} {record_encode(record, kind, &image)}
	link.put_bytes(cur, image[:])
}

@(private)
owner_put_file :: proc(cur: ^link.Cursor, file: Owner_Name) {
	file := file
	link.put_be(cur, u8(file.state) + 1)
	if file.state != .Missing {owner_put_pin(cur, file.pin)}
	if file.state == .Private {link.put_bytes(cur, file.image[:])}
}

// Site numbers are grouped by responsibility. Within each group every field
// is present, including zero-entry slots for calls that were skipped.
@(private)
owner_put_call :: proc(cur: ^link.Cursor, site: u16, call: Owner_Call($T)) {
	link.put_be(cur, site)
	link.put_be(cur, call.entry)
	link.put_be(cur, call.completed)
	if call.entry == 0 {return}
	link.put_i64(cur, call.operand)
	link.put_bool(cur, call.native_set)
	if call.native_set {link.put_i64(cur, call.native_error)}
	when T == bool {link.put_bool(cur, call.value)}
	else when T == Rendezvous {
		link.put_be(cur, u8(call.status) + 1)
		owner_put_image(cur, call.value, 0)
	} else {link.put_i64(cur, i64(call.value))}
}

@(private)
owner_put_site :: proc(cur: ^link.Cursor, site: u16, entry, completed: u32) {
	link.put_be(cur, site)
	link.put_be(cur, entry)
	link.put_be(cur, completed)
}

@(private)
owner_put_operand :: proc(cur: ^link.Cursor, arg: Owner_Operand) {
	arg := arg
	link.put_i64(cur, i64(arg.dir))
	link.put_bytes(cur, arg.name[:])
}

@(private)
owner_put_retirement :: proc(cur: ^link.Cursor, site: u16, r: ^Owner_Retirement) {
	owner_put_site(cur, site, r.entry, r.completed)
	if r.entry == 0 {return}
	owner_put_operand(cur, r.operand)
	owner_put_call(cur, site+1, r.found)
	owner_put_pin(cur, r.pin)
	link.put_be(cur, r.mode)
	link.put_be(cur, r.uid)
	link.put_be(cur, r.links)
	link.put_i64(cur, r.size)
	owner_put_call(cur, site+2, r.unlink)
	owner_put_call(cur, site+3, r.sync)
	link.put_be(cur, r.sync_attempts)
	link.put_bool(cur, r.result)
}

@(private)
owner_put_record_meta :: proc(cur: ^link.Cursor, meta: ^posix.stat_t) {
	owner_put_pin(cur, pin_of(meta))
	link.put_be(cur, u32(transmute(posix._mode_t)meta.st_mode))
	link.put_be(cur, u32(meta.st_uid))
	link.put_be(cur, u32(meta.st_nlink))
	link.put_i64(cur, i64(meta.st_size))
	link.put_i64(cur, i64(meta.st_ctim.tv_sec))
	link.put_i64(cur, i64(meta.st_ctim.tv_nsec))
	link.put_i64(cur, i64(meta.st_mtim.tv_sec))
	link.put_i64(cur, i64(meta.st_mtim.tv_nsec))
}

@(private)
owner_put_read :: proc(cur: ^link.Cursor, site: u16, r: ^Owner_Read) {
	owner_put_site(cur, site, r.entry, r.completed)
	if r.entry == 0 {return}
	owner_put_operand(cur, r.operand)
	link.put_be(cur, r.kind)
	link.put_i64(cur, i64(r.length))
	link.put_i64(cur, i64(r.fd))
	link.put_i64(cur, r.open_error)
	owner_put_call(cur, site+1, r.checked)
	owner_put_record_meta(cur, &r.before)
	owner_put_call(cur, site+2, r.size_ok)
	link.put_i64(cur, i64(r.total))
	link.put_i64(cur, i64(r.attempts))
	if r.total < 0 || r.total > len(r.image) {cur.bad = true; return}
	link.put_bytes(cur, r.image[:r.total])
	owner_put_call(cur, site+3, r.post_checked)
	owner_put_record_meta(cur, &r.after)
	owner_put_call(cur, site+4, r.stable)
	owner_put_call(cur, site+5, r.closed)
	link.put_be(cur, u8(r.raw_status)+1)
	owner_put_call(cur, site+6, r.decoded)
	link.put_be(cur, u8(r.result)+1)
	owner_put_image(cur, r.value, 0)
}

@(private)
owner_put_write :: proc(cur: ^link.Cursor, site: u16, w: ^Owner_Write) {
	owner_put_site(cur, site, w.entry, w.completed)
	if w.entry == 0 {return}
	owner_put_operand(cur, w.operand)
	link.put_bytes(cur, w.temp[:])
	link.put_be(cur, w.kind)
	link.put_i64(cur, i64(w.length))
	link.put_bytes(cur, w.image[:])
	owner_put_image(cur, w.value, 0)
	link.put_i64(cur, i64(w.fd))
	owner_put_call(cur, site+1, w.mode)
	link.put_i64(cur, i64(w.total))
	link.put_i64(cur, i64(w.attempts))
	owner_put_call(cur, site+2, w.checked)
	owner_put_call(cur, site+3, w.file_sync.sync)
	link.put_be(cur, w.file_sync.sync_attempts)
	owner_put_call(cur, site+4, w.closed)
	owner_put_call(cur, site+5, w.destination)
	owner_put_call(cur, site+6, w.moved)
	if w.moved.entry != 0 {
		owner_put_operand(cur, w.rename_from)
		owner_put_operand(cur, w.rename_to)
	}
	owner_put_call(cur, site+7, w.dir_sync.sync)
	link.put_be(cur, w.dir_sync.sync_attempts)
	owner_put_retirement(cur, site+8, &w.cleanup)
	link.put_bool(cur, w.result)
}

@(private)
owner_put_close :: proc(cur: ^link.Cursor, code: u16, slot: ^Owner_Close) {
	owner_put_site(cur, code, slot.entry, slot.completed)
	if slot.entry == 0 {return}
	link.put_bool(cur, slot.fault)
	for fd, i in slot.fds {owner_put_call(cur, code+1+u16(i), fd)}
	link.put_bool(cur, slot.freed)
	link.put_bool(cur, slot.result)
}

@(private)
owner_put_service_state :: proc(cur: ^link.Cursor, state: Owner_Service_State) {
	owner_put_image(cur, {stamp = state.stamp}, 0)
	owner_put_image(cur, state.ready, 1)
	owner_put_image(cur, state.pending, 2)
	owner_put_image(cur, state.accepted, 2)
	link.put_bool(cur, state.attached)
	link.put_bool(cur, state.stopping)
	link.put_bool(cur, state.fault)
}

@(private)
owner_serial_probe :: proc(h: ^Owner_History, expected: Desktop_Pin) -> (Owner_Result, bool) {
	fd := posix.openat(h.dir, OPEN_LOCK, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {return .None, h.serial < 0 && posix.errno() == .ENOENT && expected == {}}
	st: posix.stat_t
	pinned := checked_file(h.dir, OPEN_LOCK, fd, &st) && pin_of(&st) == expected
	got: i32 = -1
	busy := false
	if pinned {
		got = log_flock(i32(fd), 2 | 4)
		busy = got != 0 && contended()
	}
	closed := posix.close(fd) == .OK
	return .Contended if busy else .Acquired, closed && pinned && (got == 0 || busy) && busy == (h.serial >= 0)
}

@(private)
owner_put_witness :: proc(cur: ^link.Cursor, h: ^Owner_History, live: Owner_Service_State,
	names: [4]Owner_Name) -> bool {
	e, c := &h.election, &h.probe
	if e.duplicate || c.duplicate {return false}
	// Group 1. Keep independent lock descriptions distinct from election.
	app_meta, run_meta, lock_meta, serial_meta: posix.stat_t
	if !dir_meta(h.app, &app_meta) || !dir_meta(h.dir, &run_meta) ||
	   file_at(h.dir, APP_LOCK, &lock_meta) != .Private ||
	   file_at(h.dir, OPEN_LOCK, &serial_meta) == .Unsafe {return false}
	app_lock, app_checked := owner_probe_lock(h)
	serial_lock, serial_checked := owner_serial_probe(h, pin_of(&serial_meta))
	if !app_checked || !serial_checked || (app_lock == .Contended) != (h.o != nil) {return false}
	link.put_be(cur, u16(1))
	link.put_be(cur, e.order)
	link.put_be(cur, c.order)
	owner_put_pin(cur, pin_of(&app_meta))
	owner_put_pin(cur, pin_of(&run_meta))
	link.put_i64(cur, i64(h.dir))
	link.put_i64(cur, i64(h.o.dir) if h.o != nil else -1)
	link.put_i64(cur, i64(h.client.dir))
	link.put_be(cur, u16(app_lock))
	owner_put_pin(cur, pin_of(&lock_meta))
	link.put_be(cur, u16(serial_lock))
	owner_put_pin(cur, pin_of(&serial_meta))
	owner_put_image(cur, {stamp = h.selected}, 0)
	owner_put_image(cur, {stamp = h.captured}, 0)
	incarnation: [32]u8
	profiles: Desktop_Pin
	generation: u64
	materialized, loop_stopped: bool
	if h.o != nil {
		incarnation, profiles = h.o.incarnation, h.o.profiles
		generation, materialized = h.o.generation, h.o.materialized
		loop_stopped = signal_stopped(&h.o.signal)
	}
	link.put_bytes(cur, incarnation[:])
	owner_put_pin(cur, profiles)
	link.put_be(cur, generation)
	link.put_bool(cur, materialized)
	link.put_bool(cur, loop_stopped)
	owner_put_call(cur, 101, e.allocation)
	owner_put_call(cur, 102, e.app_open)
	owner_put_call(cur, 103, e.app_meta)
	owner_put_call(cur, 104, e.run_open)
	owner_put_call(cur, 105, e.run_meta)
	owner_put_call(cur, 106, e.lock_open)
	owner_put_call(cur, 107, e.lock_meta)
	owner_put_call(cur, 108, e.first_chain)
	owner_put_call(cur, 109, e.flock)
	owner_put_call(cur, 110, e.second_chain)
	owner_put_call(cur, 111, e.prior)
	owner_put_call(cur, 112, e.root_match)
	owner_put_call(cur, 113, e.lock_match)
	owner_put_call(cur, 114, e.selection)
	link.put_bool(cur, e.busy)
	owner_put_call(cur, 128, e.attach_open)
	owner_put_call(cur, 129, e.attach_close)
	link.put_i64(cur, e.attach_deadline)
	link.put_be(cur, u8(e.attach_outcome)+1)
	for pin in e.root_pins {owner_put_pin(cur, pin)}
	for pin in e.lock_pins {owner_put_pin(cur, pin)}
	link.put_be(cur, e.draw_owner)
	link.put_be(cur, e.draw_incarnation)
	link.put_be(cur, e.transferred)
	link.put_bytes(cur, e.owner_id[:])
	link.put_bytes(cur, e.incarnation[:])
	owner_put_close(cur, 120, &e.close)
	owner_put_close(cur, 124, &c.drop)

	// Group 2. The pinned names are an independent stopped observation.
	link.put_be(cur, u16(2))
	for file in names {owner_put_file(cur, file)}
	owner_put_read(cur, 201, &e.prior_record)
	for &slot, n in e.retire {owner_put_retirement(cur, 210+4*u16(n), &slot)}
	for slot, n in e.open_check {
		owner_put_call(cur, 222+u16(n), slot)
		if slot.entry != 0 {owner_put_operand(cur, e.open_operands[n])}
	}

	// Group 3. Private poll regions and actual exit.
	link.put_be(cur, u16(3))
	owner_put_service_state(cur, live)
	owner_put_image(cur, h.frozen, 1)
	owner_put_image(cur, h.submission, 2)
	owner_put_image(cur, h.submitted_wire, 2)
	owner_put_image(cur, h.claim, 2)
	owner_put_image(cur, h.ack, 2)
	owner_put_image(cur, h.decoded, 2)
	link.put_be(cur, u8(h.stage)+1)
	link.put_be(cur, u8(h.decoded_as)+1)
	link.put_be(cur, h.submitted_at)
	link.put_i64(cur, h.deadline)
	link.put_i64(cur, h.expired_at)
	link.put_bool(cur, h.expired)
	link.put_bool(cur, h.exited)
	link.put_bool(cur, h.retired)
	link.put_bool(cur, h.last_fault)
	owner_put_call(cur, 301, c.poll_chain)
	owner_put_call(cur, 302, c.poll_stopping)
	owner_put_call(cur, 303, c.poll_selection)
	owner_put_call(cur, 304, c.ready_retire)
	owner_put_call(cur, 305, c.ready_publish)
	owner_put_call(cur, 306, c.ready_reread)
	owner_put_call(cur, 307, c.ack_live)
	owner_put_call(cur, 308, c.ack_stopping)
	owner_put_call(cur, 309, c.ack_publish)
	owner_put_call(cur, 310, c.open_stat)
	owner_put_call(cur, 311, c.process_pre_retire)
	owner_put_call(cur, 312, c.process_rename)
	owner_put_call(cur, 313, c.process_sync)
	owner_put_call(cur, 314, c.process_read)
	owner_put_call(cur, 315, c.process_retire)
	owner_put_call(cur, 316, c.claim_live)
	owner_put_call(cur, 317, c.rotation_publish)
	owner_put_call(cur, 318, c.rotation_live)
	owner_put_call(cur, 319, c.exit_chain)
	owner_put_retirement(cur, 320, &c.ready_removal)
	owner_put_retirement(cur, 324, &c.process_pre_removal)
	owner_put_retirement(cur, 328, &c.process_removal)
	owner_put_retirement(cur, 332, &c.exit_removal)
	owner_put_read(cur, 340, &c.ready_read)
	owner_put_read(cur, 347, &c.process_image)
	owner_put_write(cur, 354, &c.ready_write)
	owner_put_write(cur, 366, &c.rotation_write)
	owner_put_write(cur, 378, &c.ack_write)
	owner_put_call(cur, 390, c.rename_sync.sync)
	link.put_be(cur, c.rename_sync.sync_attempts)
	if c.process_rename.entry != 0 {
		owner_put_operand(cur, c.rename_source)
		owner_put_operand(cur, c.rename_target)
	}
	for flag in ([?]bool{c.attached, c.rotation_attached, c.rotation_stopping, c.exit_retired,
		c.exit_fault_before, c.exit_fault_after, c.poll_failed, c.loop_stopped,
		c.failure_signal_before, c.failure_signal_after}) {
		link.put_bool(cur, flag)
	}
	owner_put_image(cur, {stamp = c.captured_stamp}, 0)
	owner_put_image(cur, {stamp = c.rotation_stamp}, 0)
	for record in ([?]Rendezvous{c.accepted_before, c.captured_ack, c.accepted_after, c.ready_before, c.ready_drawn,
		c.draining, c.rotation_before, c.rotation_drawn, c.pending_before, c.pending_after}) {
		owner_put_image(cur, record, 0)
	}
	owner_put_service_state(cur, c.failure_before)
	owner_put_service_state(cur, c.failure_after)
	owner_put_service_state(cur, c.exit_before)
	owner_put_service_state(cur, c.exit_after)

	// Group 4. Only the callback reached by delivery can set called.
	link.put_be(cur, u16(4))
	link.put_be(cur, c.delivery_calls)
	link.put_bool(cur, c.delivery_return)
	owner_put_image(cur, c.delivery_input, 2)

	// Group 5. Client observations distinguish lookup from test setup.
	link.put_be(cur, u16(5))
	link.put_be(cur, u16(h.client_head))
	owner_put_client(cur, c)
	owner_put_write(cur, 553, &c.fixture_submit)
	if u64(len(h.client_trials)) > u64(max(u32)) {return false}
	link.put_be(cur, u32(len(h.client_trials)))
	for &trial in h.client_trials {
		if trial.cut.duplicate {return false}
		link.put_be(cur, u16(trial.result))
		link.put_be(cur, trial.cut.order)
		owner_put_client(cur, &trial.cut)
	}
	if e.attach_count < 0 || e.attach_count > len(h.attach_trials) {return false}
	link.put_be(cur, u32(e.attach_count))
	for i in 0 ..< e.attach_count {
		trial := &h.attach_trials[i]
		if trial.duplicate {return false}
		link.put_be(cur, trial.order)
		owner_put_client(cur, trial)
	}
	return !cur.bad
}

@(private)
owner_put_client :: proc(cur: ^link.Cursor, c: ^Owner_Cut) {
	owner_put_call(cur, 501, c.client_deadline)
	owner_put_call(cur, 502, c.client_chain)
	owner_put_call(cur, 503, c.client_app_lock)
	owner_put_call(cur, 504, c.client_serial_lock)
	owner_put_call(cur, 505, c.client_pin)
	owner_put_call(cur, 506, c.client_ready)
	owner_put_call(cur, 507, c.client_submit)
	owner_put_call(cur, 508, c.client_reply)
	owner_put_call(cur, 509, c.client_echo_live)
	owner_put_call(cur, 510, c.client_confirm_ready)
	owner_put_call(cur, 511, c.client_confirm_chain)
	owner_put_call(cur, 512, c.client_confirm_live)
	link.put_bool(cur, c.app_contended)
	link.put_bool(cur, c.serial_contended)
	owner_put_read(cur, 520, &c.client_ready_image)
	owner_put_read(cur, 527, &c.client_reply_image)
	owner_put_read(cur, 534, &c.client_confirm_image)
	owner_put_write(cur, 541, &c.client_write)
}

@(private)
owner_initial_projection :: proc(h: ^Owner_History, cur: ^link.Cursor) {
	empty_stamp: [6*8]u8
	// The lock symbol is allocated only after creating and checking the
	// descriptor and proving actual free custody.
	for value in ([6]u64{0, 0, h.lock_epoch, 0, 0, 0}) {link.put_be(cur, value)}
	link.put_bytes(cur, empty_stamp[:])
	absent: [6*8+8+3]u8
	for _ in 0 ..< 6 {link.put_bytes(cur, absent[:])}
	link.put_bool(cur, false)
	link.put_be(cur, h.submitted_at)
	link.put_bool(cur, h.expired)
	link.put_bool(cur, true)
	link.put_bool(cur, h.physical)
	link.put_bytes(cur, empty_stamp[:])
	link.put_bytes(cur, absent[:])
	link.put_bool(cur, false)
	link.put_bool(cur, false)
	link.put_bytes(cur, absent[:])
	link.put_bool(cur, false)
}

@(private)
owner_init_witness :: proc(h: ^Owner_History, cur: ^link.Cursor, result: Owner_Result) -> bool {
	st: posix.stat_t
	lock := result
	if result == .None {
		probed: bool
		lock, probed = owner_probe_lock(h)
		if !probed {return false}
	}
	if lock != .Acquired || file_at(h.dir, APP_LOCK, &st) != .Private {return false}
	lock_pin := link.Pin{u64(st.st_dev), u64(st.st_ino), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}
	link.put_be(cur, u32(5))
	link.put_be(cur, u16(1))
	link.put_be(cur, u32(1))
	link.put_be(cur, u32(1))
	link.put_be(cur, u32(1))
	link.put_i64(cur, 0)
	link.put_be(cur, u16(lock))
	link.put_be(cur, lock_pin.device)
	link.put_be(cur, lock_pin.inode)
	link.put_be(cur, lock_pin.uid)
	link.put_be(cur, lock_pin.mode)
	for name, index in ([4]cstring{READY_FILE, PROCESS_FILE, REPLY_FILE, OPEN_FILE}) {
		status := file_at(h.dir, name, &st)
		if status != .Missing {return false}
		link.put_be(cur, u16(index + 2))
		link.put_be(cur, u32(1))
		link.put_be(cur, u32(1))
		link.put_be(cur, u32(1))
		link.put_i64(cur, 0)
		link.put_be(cur, u16(1)) // Missing, under the proven run parent.
		link.put_be(cur, u32(0))
	}
	link.put_be(cur, u32(0))
	return !cur.bad
}

@(private)
owner_send_failure :: proc(server: ^link.Server, req: link.Request,
	status: Owner_Status, field: Owner_Field, cleanup: u32) {
	req := req
	reply: [50]u8
	cur := link.Cursor{data = reply[:]}
	link.put_bytes(&cur, req.frame.hash[:])
	link.put_bytes(&cur, req.frame.body[:3])
	link.put_be(&cur, u8(status))
	link.put_be(&cur, u16(field))
	link.put_i64(&cur, 0) // These cuts do not expose a native errno.
	link.put_be(&cur, cleanup)
	if link.exact(&cur) {_ = link.reply(server, reply[:])}
}

@(private)
owner_path_text :: proc(path: ^link.Path) -> string {
	return string(cstring(raw_data(path[:])))
}

@(private)
owner_child_path :: proc(root, leaf: string) -> (path: link.Path) {
	if len(root) < 2 || len(root) >= len(path) || len(leaf) >= len(path)-len(root)-1 {return {}}
	n := copy(path[:], root)
	path[n] = '/'
	copy(path[n+1:], leaf)
	return
}

@(private)
owner_home :: proc(server: ^link.Server, path: ^link.Path) -> bool {
	root := owner_path_text(&server.p.root.path)
	path^ = owner_child_path(root, "home")
	home := posix.getenv("HOME")
	return path^ != {} && home != nil && string(home) == owner_path_text(path)
}

// Called only by the staged appservice entry. All mutable state belongs to
// this invocation, including selection across split poll regions.
deskproof_serve :: proc() -> bool {
	server: link.Server
	defer link.abort_server(&server)
	if link.accept(&server, .Owner) != .None {return false}
	id := link.server_identity(&server)
	if id.schema != .Current || (id.start != .Init && id.start != .Physical) ||
	   server.p.wait_budget != 0 || server.p.worker != {} {return false}
	home: link.Path
	if !owner_home(&server, &home) {return false}
	h := owner_history(owner_path_text(&home), id.start == .Physical)
	cleaned := false
	defer if !cleaned {
		errors, live := owner_cleanup(&h)
		if errors != 0 || live != 0 {fmt.eprintln("owner abort cleanup", errors, live)}
	}
	response, allocated := make([]u8, link.MAX_BODY)
	if allocated != nil {return false}
	defer delete(response)
	previous: Owner_Projection
	for {
		req, err := link.next(&server)
		if err != .None {return false}
		if req.closing {
			errors, live := owner_cleanup(&h)
			cleaned = true
			return link.closed(&server, errors, live) == .None
		}
		op, arg, valid := owner_request(req)
		if !valid ||
		   (!h.physical && (op == .Probe_Lock || op == .Rename_Open || op == .Read_Process ||
		                    op == .Take_Ack || op == .Publish_Ack || op == .Shutdown)) ||
		   (h.physical && op == .Reply) {return false}
		step := Owner_Step{}
		if op == .Init && !owner_prepare(&h) {
			step = {status = .Failed, field = .Setup}
		} else {
			step = owner_dispatch(&h, op, arg)
		}
		if step.status == .Observed && (op == .Init || (op == .Probe_Lock && h.epoch == 0 && previous.accepting)) {
			reply: [2048]u8
			cur := link.Cursor{data = reply[:]}
			link.put_bytes(&cur, req.frame.hash[:])
			link.put_bytes(&cur, req.frame.body[:3])
			link.put_be(&cur, u8(Owner_Status.Observed))
			link.put_bool(&cur, op != .Init)
			if op != .Init {owner_initial_projection(&h, &cur)}
			link.put_be(&cur, u16(1) if op == .Init else u16(op))
			link.put_i64(&cur, arg)
			absent: [6*8+8+3]u8
			link.put_bytes(&cur, absent[:])
			link.put_be(&cur, u16(step.result))
			link.put_bytes(&cur, absent[:])
			link.put_bool(&cur, false)
			owner_initial_projection(&h, &cur)
			if owner_init_witness(&h, &cur, step.result) {
				if link.reply(&server, reply[:cur.offset]) != .None {return false}
				previous = {stamp = {lock = h.lock_epoch}, accepting = true, physical = h.physical}
				continue
			}
			step = {status = .Failed, field = .Setup}
		}
		if step.status == .Observed {
			cur := link.Cursor{data = response}
			names, measured := owner_names(&h)
			post, live, projected := owner_project(&h, names)
			input, input_ok := owner_request_symbol(&h, step.input)
			echo, echo_ok := owner_request_symbol(&h, step.echoed)
			if measured && projected && input_ok && echo_ok {
				link.put_bytes(&cur, req.frame.hash[:])
				link.put_bytes(&cur, req.frame.body[:3])
				link.put_be(&cur, u8(Owner_Status.Observed))
				link.put_bool(&cur, true)
				owner_put_projection(&cur, previous)
				link.put_be(&cur, u16(op))
				link.put_i64(&cur, step.arg)
				owner_put_request(&cur, input)
				link.put_be(&cur, u16(step.result))
				owner_put_request(&cur, echo)
				link.put_bool(&cur, step.called)
				owner_put_projection(&cur, post)
				if owner_put_witness(&cur, &h, live, names) {
					if link.reply(&server, response[:cur.offset]) != .None {return false}
					previous = post
					continue
				}
			}
			step = {status = .Failed, field = .Chain}
		}
		errors, live := owner_cleanup(&h)
		cleaned = true
		if live != 0 {fmt.eprintln("owner uncertain releases", live)}
		owner_send_failure(&server, req, step.status, step.field, errors)
		return false
	}
}

@(test)
deskproof_owner_serve_abi :: proc(t: ^testing.T) {
	serve: proc() -> bool = deskproof_serve
	testing.expect(t, serve != nil)
}

@(private)
owner_test_home :: proc(buffer: ^link.Path) -> bool {
	base := posix.getenv("TMPDIR")
	if base == nil {return false}
	resolved: link.Path
	if posix.realpath(base, raw_data(resolved[:])) == nil {return false}
	buffer^ = owner_child_path(owner_path_text(&resolved), "deskproof-owner-cuts.XXXXXX")
	return buffer^ != {} && posix.mkdtemp(raw_data(buffer[:])) != nil
}

@(private)
owner_test_boot :: proc(t: ^testing.T, h: ^Owner_History) -> bool {
	if !testing.expect(t, owner_prepare(h)) {return false}
	step := owner_dispatch(h, .Lock, 1)
	if !testing.expect(t, step.status == .Observed && step.result == .Elected) {return false}
	_ = owner_dispatch(h, .Host_Attach, 1)
	step = owner_dispatch(h, .Ready, 1)
	if !testing.expect(t, step.status == .Observed && step.result == .Ready &&
		h.probe.ready_publish.completed < h.probe.ready_reread.entry &&
		h.probe.ready_publish.entry != 0 && h.probe.open_stat.entry == 0) {return false}
	step = owner_dispatch(h, .Freeze, 0)
	return testing.expect(t, step.status == .Observed && step.result == .Frozen)
}

@(test)
deskproof_owner_split_drain_then_claim :: proc(t: ^testing.T) {
	for split in ([2]bool{true, false}) {
		path: link.Path
		if !testing.expect(t, owner_test_home(&path)) {return}
		h := owner_history(owner_path_text(&path), true)
		defer {
			errors, live := owner_cleanup(&h)
			testing.expect(t, errors == 0 && live == 0)
			testing.expect(t, os.remove_all(h.home) == nil)
		}
		if !owner_test_boot(t, &h) {return}
		step := owner_dispatch(&h, .Submit, 0)
		if !testing.expect(t, step.result == .Submitted) {return}
		step = owner_dispatch(&h, .Rename_Open, 0)
		if !testing.expect(t, step.result == .Renamed &&
			h.probe.process_rename.completed < h.probe.process_sync.entry &&
			h.probe.process_rename.entry != 0) {return}
		step = owner_dispatch(&h, .Read_Process, 0)
		if !testing.expect(t, step.result == .Read && step.input == h.submitted_wire) {return}
		step = owner_dispatch(&h, .Consume, 0)
		if !testing.expect(t, step.result == .Claimed && step.arg == 1) {return}
		step = owner_dispatch(&h, .Rotate, 1)
		if !testing.expect(t, step.result == .Pending && h.probe.rotation_publish.completed < h.probe.rotation_live.entry) {return}
		step = owner_dispatch(&h, .Deliver, 1)
		if !testing.expect(t, step.result == .Delivered && step.called) {return}
		step = owner_dispatch(&h, .Submit, 0)
		if !testing.expect(t, step.result == .Submitted) {return}
		wire, wire_state := read_rendezvous(h.dir, OPEN_FILE, 2)
		if !testing.expect(t, wire_state == .Private && wire == h.submitted_wire) {return}
		if split {
			step = owner_dispatch(&h, .Take_Ack, 0)
			if !testing.expect(t, step.result == .In_Flight && h.probe.accepted_before == wire &&
				h.probe.accepted_after == {} && h.probe.captured_ack == wire && h.probe.ready_reread.entry == 0) {return}
			step = owner_dispatch(&h, .Publish_Ack, 1)
			queued, queued_state := read_rendezvous(h.dir, OPEN_FILE, 2)
			if !testing.expect(t, step.result == .Replied && step.echoed == wire &&
				h.probe.ready_reread.completed < h.probe.ack_publish.entry &&
				h.probe.open_stat.entry == 0 && queued_state == .Private && queued == wire) {return}
			step = owner_dispatch(&h, .Rename_Open, 0)
			if !testing.expect(t, step.result == .Renamed && h.probe.poll_chain.entry == 0) {return}
			step = owner_dispatch(&h, .Read_Process, 0)
			if !testing.expect(t, step.result == .Read) {return}
			step = owner_dispatch(&h, .Consume, 0)
			if !testing.expect(t, step.result == .Refused && h.probe.process_retire.value && h.probe.claim_live.entry == 0) {return}
		} else {
			sync.mutex_lock(&h.o.selection)
			ok := poll_owner(h.o)
			sync.mutex_unlock(&h.o.selection)
			if !testing.expect(t, ok) {return}
		}
		current, current_state := read_rendezvous(h.dir, READY_FILE, 1)
		echo, echo_state := read_rendezvous(h.dir, REPLY_FILE, 3)
		_, queued := read_rendezvous(h.dir, OPEN_FILE, 2)
		_, process := read_rendezvous(h.dir, PROCESS_FILE, 2)
		if !testing.expect(t, current_state == .Private && current.stamp == wire.stamp &&
			current.challenge != wire.challenge && echo_state == .Private && echo == wire &&
			queued == .Missing && process == .Missing && h.o.pending == {} && h.o.accepted == {}) {return}
		step = owner_dispatch(&h, .Read, 2)
		if !testing.expect(t, step.result == .Waiting && h.probe.client_reply.entry != 0 &&
			h.probe.client_echo_live.entry == 0 && h.probe.client_confirm_ready.entry == 0) {return}
		step = owner_dispatch(&h, .Read, 1)
		testing.expect(t, step.result == .Attached && h.probe.client_reply.value == wire &&
			h.probe.client_echo_live.completed < h.probe.client_confirm_ready.entry &&
			h.probe.client_confirm_ready.completed < h.probe.client_confirm_chain.entry &&
			h.probe.client_confirm_chain.completed < h.probe.client_confirm_live.entry &&
			h.probe.client_confirm_live.value && !h.probe.duplicate)
	}
}

@(private)
Owner_Test_Action :: struct {op: Owner_Op, arg: i64, result: Owner_Result}

@(private)
owner_test_actions :: proc(t: ^testing.T, h: ^Owner_History, actions: []Owner_Test_Action, first: int) -> bool {
	for action, index in actions {
		step := owner_dispatch(h, action.op, action.arg)
		if !testing.expectf(t, step.status == .Observed && step.result == action.result,
			"row %d %v(%d): expected %v, got %v/%v (%v)", first + index,
			action.op, action.arg, action.result, step.status, step.result, step.field) {return false}
		if action.op == .Deliver &&
		   !testing.expect(t, step.called && step.input == h.submission && h.probe.delivery_calls == 1) {return false}
		if (action.op == .Rename_Open || action.op == .Read_Process || action.op == .Consume) &&
		   !testing.expect(t, step.arg == 1 && step.input == h.submission && !step.called) {return false}
		if (action.op == .Publish_Ack || action.op == .Reply) &&
		   !testing.expect(t, step.input == h.submission && step.echoed == h.submission && h.stage == .Idle) {return false}
		names, measured := owner_names(h)
		_, _, projected := owner_project(h, names)
		if !testing.expect(t, measured && projected) {return false}
	}
	return true
}

@(private)
owner_test_replied :: proc(t: ^testing.T, h: ^Owner_History) -> (Owner_Test_Client_Pins, bool) {
	if !testing.expect(t, owner_prepare(h)) {return {}, false}
	opening := [?]Owner_Test_Action{
		{.Init, 0, .None}, {.Lock, 1, .Elected}, {.Host_Attach, 1, .Host_Attached},
		{.Ready, 1, .Ready}, {.Freeze, 0, .Frozen},
	}
	if !owner_test_actions(t, h, opening[:], 0) {return {}, false}
	pins, pinned := owner_test_client_pins(t, h)
	if !pinned {return {}, false}
	if h.physical {
		actions := [?]Owner_Test_Action{
			{.Submit, 0, .Submitted}, {.Rename_Open, 0, .Renamed}, {.Read_Process, 0, .Read}, {.Consume, 0, .Claimed},
			{.Rotate, 1, .Pending}, {.Deliver, 1, .Delivered}, {.Take_Ack, 0, .In_Flight},
			{.Publish_Ack, 1, .Replied},
		}
		return pins, owner_test_actions(t, h, actions[:], 5)
	}
	actions := [?]Owner_Test_Action{
		{.Submit, 0, .Submitted}, {.Consume, 0, .Claimed}, {.Rotate, 1, .Pending}, {.Deliver, 1, .Delivered}, {.Reply, 0, .Replied},
	}
	return pins, owner_test_actions(t, h, actions[:], 5)
}

@(private)
Owner_Test_Client_Pins :: struct {
	fds: [4]posix.FD,
	pins: [4]Desktop_Pin,
}

@(private)
owner_test_client_pins :: proc(t: ^testing.T, h: ^Owner_History) -> (snapshot: Owner_Test_Client_Pins, ok: bool) {
	snapshot.fds = {h.client.app, h.client.dir, h.client.lock, h.serial}
	for fd, index in snapshot.fds {
		st: posix.stat_t
		if !testing.expect(t, posix.fstat(fd, &st) == .OK) {return {}, false}
		snapshot.pins[index] = pin_of(&st)
	}
	app, run, serial: posix.stat_t
	if !testing.expect(t, dir_meta(h.app, &app) && dir_meta(h.dir, &run) &&
	   checked_file(h.dir, OPEN_LOCK, h.serial, &serial) &&
	   snapshot.pins == [4]Desktop_Pin{pin_of(&app), pin_of(&run), h.client.lock_pin, pin_of(&serial)}) {
		return {}, false
	}
	fd := posix.openat(h.dir, OPEN_LOCK, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if !testing.expect(t, fd >= 0) {return {}, false}
	pinned := checked_file(h.dir, OPEN_LOCK, fd, &serial)
	busy := log_flock(i32(fd), 2 | 4) != 0 && contended()
	closed := posix.close(fd) == .OK
	return snapshot, testing.expect(t, pinned && busy && closed)
}

@(private)
Owner_Test_Read_Path :: enum {Expired, Replaced, Dead, Missing_Ready, Stale, Wrong_Nonce, Confirmed}

@(private)
owner_test_read_image :: proc(t: ^testing.T, h: ^Owner_History, read: ^Owner_Read,
	file: Owner_Name, kind: u8, name: cstring) -> bool {
	if !testing.expect(t, read.entry != 0 && read.entry < read.completed &&
	   read.operand.dir == h.client.dir && read.operand.name == owner_name_bytes(name) &&
	   read.kind == kind && read.length == RECORD_SIZE && read.raw_status == file.state && read.result == file.state) {
		return false
	}
	if file.state == .Missing {return testing.expect(t, read.total == 0 && read.decoded.entry == 0)}
	return testing.expect(t, file.state == .Private && read.total == RECORD_SIZE &&
		read.image == file.image && pin_of(&read.before) == file.pin && pin_of(&read.after) == file.pin &&
		read.closed.value && read.decoded.value)
}

@(private)
owner_test_read_path :: proc(t: ^testing.T, h: ^Owner_History, files: [4]Owner_Name,
	path: Owner_Test_Read_Path) -> bool {
	c := &h.probe
	if !testing.expect(t, !c.duplicate && c.client_deadline.entry == 1 && c.client_deadline.completed == 2 &&
	   c.client_deadline.operand == h.submission.expiry && c.client_deadline.value == (path != .Expired) &&
	   c.client_serial_lock == {} && !c.serial_contended && c.client_submit == {} &&
	   c.client_write == {} && c.submission == {} && c.submitted_wire == {}) {return false}
	if path == .Expired {
		return testing.expect(t, c.order == 2 && !open_live(h.submission.expiry) &&
			c.client_chain == {} && c.client_app_lock == {} && c.client_pin == {} &&
			c.client_ready_image == {} && c.client_reply_image == {} && c.client_confirm_image == {})
	}
	if !testing.expect(t, c.client_chain.entry == 3 && c.client_chain.completed == 4 &&
	   c.client_chain.value == (path != .Replaced)) {return false}
	if path == .Replaced {
		return testing.expect(t, c.order == 4 && c.client_app_lock == {} && c.client_pin == {} &&
			c.client_ready == {} && c.client_reply == {} && c.client_echo_live == {} &&
			c.client_confirm_ready == {} && c.client_confirm_chain == {} && c.client_confirm_live == {} &&
			c.client_ready_image == {} && c.client_reply_image == {} && c.client_confirm_image == {})
	}
	if !testing.expect(t, c.client_app_lock.entry == 5 && c.client_app_lock.completed == 6 &&
	   (c.client_app_lock.value == 0) == (path == .Dead) && c.app_contended == (path != .Dead)) {return false}
	if path == .Dead {
		return testing.expect(t, c.order == 6 && c.client_pin == {} &&
			c.client_ready_image == {} && c.client_reply_image == {} && c.client_confirm_image == {})
	}
	if !testing.expect(t, c.client_pin.entry == 7 && c.client_pin.completed == 8 && c.client_pin.value &&
	   c.client_ready.entry == 9 && c.client_ready.entry < c.client_ready_image.entry &&
	   c.client_ready_image.completed < c.client_ready.completed &&
	   c.client_ready.status == files[0].state && c.client_ready.value == c.client_ready_image.value) ||
	   !owner_test_read_image(t, h, &c.client_ready_image, files[0], 1, READY_FILE) {return false}
	if path == .Missing_Ready || path == .Stale {
		return testing.expect(t, c.order == c.client_ready.completed &&
			(c.client_ready.status == .Missing if path == .Missing_Ready else
				c.client_ready.status == .Private && c.client_ready.value.lock == h.client.lock_pin &&
				c.client_ready.value.stamp != h.submission.stamp) &&
			c.client_reply == {} && c.client_reply_image == {} && c.client_confirm_image == {})
	}
	if !testing.expect(t, c.client_ready.value.stamp == h.submission.stamp &&
	   c.client_ready.value.incarnation == h.submission.incarnation &&
	   c.client_ready.value.challenge != h.submission.challenge &&
	   c.client_reply.entry == c.client_ready.completed + 1 && c.client_reply.entry < c.client_reply_image.entry &&
	   c.client_reply_image.completed < c.client_reply.completed &&
	   c.client_reply.status == .Private && c.client_reply.value == h.submission) ||
	   !owner_test_read_image(t, h, &c.client_reply_image, files[2], 3, REPLY_FILE) {return false}
	if path == .Wrong_Nonce {
		return testing.expect(t, c.order == c.client_reply.completed && c.client_echo_live == {} &&
			c.client_confirm_ready == {} && c.client_confirm_chain == {} && c.client_confirm_live == {} &&
			c.client_confirm_image == {})
	}
	return testing.expect(t, c.client_echo_live.entry == c.client_reply.completed + 1 &&
		c.client_echo_live.completed == c.client_echo_live.entry + 1 &&
		c.client_echo_live.value && c.client_echo_live.operand == h.submission.expiry &&
		c.client_confirm_ready.entry == c.client_echo_live.completed + 1 &&
		c.client_confirm_ready.entry < c.client_confirm_image.entry &&
		c.client_confirm_image.completed < c.client_confirm_ready.completed &&
		c.client_confirm_ready.status == .Private && c.client_confirm_ready.value == c.client_ready.value &&
		c.client_confirm_chain.entry == c.client_confirm_ready.completed + 1 &&
		c.client_confirm_chain.completed == c.client_confirm_chain.entry + 1 && c.client_confirm_chain.value &&
		c.client_confirm_live.entry == c.client_confirm_chain.completed + 1 &&
		c.client_confirm_live.completed == c.client_confirm_live.entry + 1 &&
		c.client_confirm_live.completed == c.order && c.client_confirm_live.value &&
		c.client_confirm_live.operand == h.submission.expiry) &&
		owner_test_read_image(t, h, &c.client_confirm_image, files[0], 1, READY_FILE)
}

@(private)
owner_test_physical_read :: proc(t: ^testing.T, h: ^Owner_History, nonce: i64,
	path: Owner_Test_Read_Path, want: Owner_Result) -> bool {
	before, measured := owner_names(h)
	projection, live, projected := owner_project(h, before)
	pins, pinned := owner_test_client_pins(t, h)
	submission, wire, deadline := h.submission, h.submitted_wire, h.deadline
	if !testing.expect(t, measured && projected && pinned && submission != {} && submission.expiry == deadline &&
	   submission.nonce[0] == 1 && before[2].state == .Private && projection.reply == projection.frozen &&
	   projection.reply != {}) {return false}
	step := owner_dispatch(h, .Read, nonce)
	if !testing.expectf(t, step.status == .Observed && step.result == want && step.arg == nonce &&
	   step.input == submission && step.echoed == {} && !step.called,
	   "physical %v read(%d): expected Observed/%v, got %v/%v (%v)",
	   path, nonce, want, step.status, step.result, step.field) {return false}
	if !testing.expect(t, h.client_head == want && len(h.client_trials) == 0 &&
	   !h.logical_read && h.submission == submission && h.submitted_wire == wire && h.deadline == deadline) ||
	   !owner_test_read_path(t, h, before, path) {return false}

	after, remeasured := owner_names(h)
	post, service, reprojected := owner_project(h, after)
	retained, repinned := owner_test_client_pins(t, h)
	custody, probed := owner_probe_lock(h)
	return testing.expect(t, remeasured && before == after && reprojected && post == projection && service == live &&
		repinned && pins == retained && probed && custody == (.Acquired if h.o == nil else .Contended))
}

@(test)
deskproof_owner_physical_prior_records :: proc(t: ^testing.T) {
	path: link.Path
	if !testing.expect(t, owner_test_home(&path)) {return}
	h := owner_history(owner_path_text(&path), true)
	defer {
		errors, live := owner_cleanup(&h)
		testing.expect(t, errors == 0 && live == 0)
		testing.expect(t, os.remove_all(h.home) == nil)
	}
	pins, replied := owner_test_replied(t, &h)
	if !replied {return}
	submission, deadline := h.submission, h.deadline
	repeat := [?]Owner_Test_Action{{.Submit, 0, .Submitted}}
	if !owner_test_actions(t, &h, repeat[:], 13) {return}
	before_pins, pinned := owner_test_client_pins(t, &h)
	if !testing.expect(t, pinned && before_pins == pins) {return}
	records, measured := owner_names(&h)
	ready_image, reply_image, open_image := records[0].image, records[2].image, records[3].image
	ready, ready_ok := record_decode(&ready_image, 1)
	reply, reply_ok := record_decode(&reply_image, 3)
	queued, queued_ok := record_decode(&open_image, 2)
	lock_stat: posix.stat_t
	if !testing.expect(t, measured && records[0].state == .Private && records[1].state == .Missing &&
	   records[2].state == .Private && records[3].state == .Private && reply_image != open_image &&
	   ready_ok && reply_ok && queued_ok && reply == submission && queued == submission &&
	   ready.lock == pins.pins[2] && ready.challenge != submission.challenge &&
	   h.submission == submission && h.submitted_wire == submission && h.deadline == deadline && h.submitted_at == 1 &&
	   file_at(h.dir, APP_LOCK, &lock_stat) == .Private && pin_of(&lock_stat) == ready.lock &&
	   file_at(h.dir, "deskproof-old.lock", &lock_stat) == .Missing) {return}

	replaced := owner_dispatch(&h, .Replace_Lock, 0) // Row 14.
	if !testing.expect(t, replaced.status == .Observed && replaced.result == .Cut && h.probe.drop.freed &&
	   h.o == nil && h.epoch == 1 && h.lock_epoch == 2 && h.stage == .Idle &&
	   file_at(h.dir, APP_LOCK, &lock_stat) == .Private) {return}
	new_lock := pin_of(&lock_stat)
	frozen := Owner_Projection_Request{{1, 1, 1, 1, 1, 1}, 1, true, true, true}
	want := Owner_Projection{
		stamp = {0, 1, 2, 1, 1, 2}, ready_bytes = {1, 1, 1, 1, 1, 2},
		frozen = frozen, wire = frozen, reply = frozen, submitted_at = 1, physical = true,
	}
	for row in 14 ..= 17 {
		switch row {
		case 14:
			// Check the replacement cut before election can inspect the new name.
		case 15:
			step := owner_dispatch(&h, .Lock, 2)
			e := &h.election
			if !testing.expect(t, step.status == .Observed && step.result == .Refused && step.arg == 2 &&
			   e.second_chain.value && e.flock.value == 0 && e.prior.status == .Private && e.prior.value == ready &&
			   e.prior_record.image == ready_image && pin_of(&e.prior_record.before) == records[0].pin &&
			   e.prior.completed < e.root_match.entry && e.root_match.value &&
			   e.root_pins == [2]Desktop_Pin{ready.stamp.root, ready.stamp.root} &&
			   e.root_match.completed < e.lock_match.entry && !e.lock_match.value &&
			   e.lock_pins == [2]Desktop_Pin{ready.lock, new_lock} && e.retire == {} && e.open_check == {} &&
			   e.draw_owner == 0 && e.draw_incarnation == 0 && e.transferred == 0 && e.close.freed) {return}
		case 16, 17:
			if !owner_test_physical_read(t, &h, i64(18 - row), .Replaced, .Refused) {return}
		}
		after, checked := owner_names(&h)
		actual, service, projected := owner_project(&h, after)
		retained, repinned := owner_test_client_pins(t, &h)
		custody, probed := owner_probe_lock(&h)
		if !testing.expectf(t, checked && after == records && projected && actual == want && service == {} &&
		   h.o == nil && h.submission == submission && h.deadline == deadline &&
		   repinned && retained == pins && probed && custody == .Acquired &&
		   new_lock != ready.lock && file_at(h.dir, APP_LOCK, &lock_stat) == .Private && pin_of(&lock_stat) == new_lock &&
		   file_at(h.dir, "deskproof-old.lock", &lock_stat) == .Private && pin_of(&lock_stat) == ready.lock,
		   "prior records, projection or custody changed at row %d", row) {return}
	}
}

@(test)
deskproof_owner_physical_read_paths :: proc(t: ^testing.T) {
	Scenario :: enum {Current, Dead, Published_Switch, Return, Unpublished_Switch, Stopped, Retired}
	for scenario in Scenario {
		path: link.Path
		if !testing.expect(t, owner_test_home(&path)) {return}
		h := owner_history(owner_path_text(&path), true)
		defer {
			errors, live := owner_cleanup(&h)
			testing.expect(t, errors == 0 && live == 0)
			testing.expect(t, os.remove_all(h.home) == nil)
		}
		pins, replied := owner_test_replied(t, &h)
		if !testing.expectf(t, replied, "setup for %v", scenario) {return}
		actions: [3]Owner_Test_Action
		count := 1
		switch scenario {
		case .Current: actions[0] = {.Select, 1, .Selected}
		case .Dead: actions[0] = {.Crash, 0, .Cut}
		case .Published_Switch: actions[0], actions[1], count = {.Select, 2, .Selected}, {.Ready, 1, .Ready}, 2
		case .Return: actions, count = {{.Select, 2, .Selected}, {.Select, 1, .Selected}, {.Ready, 1, .Ready}}, 3
		case .Unpublished_Switch: actions[0] = {.Select, 2, .Selected}
		case .Stopped: actions[0] = {.Stop, 0, .Cut}
		case .Retired: actions[0], actions[1], count = {.Stop, 0, .Cut}, {.Shutdown, 1, .Retired}, 2
		}
		if !owner_test_actions(t, &h, actions[:count], 13) {return}
		retained, repinned := owner_test_client_pins(t, &h)
		if !testing.expect(t, repinned && retained == pins) {return}

		read_path := Owner_Test_Read_Path.Wrong_Nonce
		want := Owner_Result.Waiting
		switch scenario {
		case .Dead: read_path, want = .Dead, .Refused
		case .Published_Switch, .Return:
			read_path, want = .Stale, .Refused
			gen := u64(3 if scenario == .Return else 2)
			if !testing.expect(t, h.named_record.stamp.selection_generation == gen &&
			   owner_profile_symbol(h.named_record.stamp) == (1 if scenario == .Return else 2)) {return}
		case .Retired: read_path = .Missing_Ready
		case .Current, .Unpublished_Switch, .Stopped:
		}
		if !owner_test_physical_read(t, &h, 2, read_path, want) {return}
		if read_path == .Wrong_Nonce {
			if !owner_test_physical_read(t, &h, 1, .Confirmed, .Attached) ||
			   !owner_test_physical_read(t, &h, 2, .Wrong_Nonce, .Waiting) ||
			   !owner_test_physical_read(t, &h, 1, .Confirmed, .Attached) ||
			   !owner_test_physical_read(t, &h, 1, .Confirmed, .Attached) {return}
		} else if !owner_test_physical_read(t, &h, 1, read_path, want) {return}

		if scenario == .Current || scenario == .Retired {
			// In Current the exact same operand must change from Attached to Refused.
			expire := [?]Owner_Test_Action{{.Expire, 0, .Cut}}
			if !owner_test_actions(t, &h, expire[:], 13 + count) ||
			   !testing.expect(t, h.expired_at >= h.submission.expiry) ||
			   !owner_test_physical_read(t, &h, 1, .Expired, .Refused) ||
			   !owner_test_physical_read(t, &h, 2, .Expired, .Refused) ||
			   !owner_test_physical_read(t, &h, 2, .Expired, .Refused) {return}
		}
		if scenario == .Current {
			// The independent REPLY sample is required even for a previously refused operand.
			if !testing.expect(t, retire_record(h.dir, REPLY_FILE)) {return}
			step := owner_dispatch(&h, .Read, 2)
			if !testing.expect(t, step.status == .Failed && step.field == .Client &&
			   h.probe.order == 0 && h.client_head == .None && len(h.client_trials) == 0) {return}
		}
	}
}

@(test)
deskproof_owner_logical_read_terminal :: proc(t: ^testing.T) {
	for nonce in ([2]i64{1, 2}) {
		path: link.Path
		if !testing.expect(t, owner_test_home(&path)) {return}
		h := owner_history(owner_path_text(&path), false)
		defer {
			errors, live := owner_cleanup(&h)
			testing.expect(t, errors == 0 && live == 0)
			testing.expect(t, os.remove_all(h.home) == nil)
		}
		_, replied := owner_test_replied(t, &h)
		if !replied {return}
		before, measured := owner_names(&h)
		projected_before, _, projected := owner_project(&h, before)
		submission := h.submission
		if !testing.expect(t, measured && projected && projected_before.reply != {}) {return}
		step := owner_dispatch(&h, .Read, nonce)
		if !testing.expect(t, step.status == .Observed && step.result == (.Attached if nonce == 1 else .Refused) &&
		   step.arg == nonce && step.input == submission && step.echoed == {} && !step.called && h.logical_read) {return}
		if nonce == 1 {
			if !testing.expect(t, h.client_head == .Attached && len(h.client_trials) == 0) ||
			   !owner_test_read_path(t, &h, before, .Confirmed) {return}
		} else {
			if !testing.expect(t, h.client_head == .Waiting && len(h.client_trials) > 0) ||
			   !owner_test_read_path(t, &h, before, .Wrong_Nonce) {return}
			for &trial, index in h.client_trials {
				last := index == len(h.client_trials) - 1
				cut := &trial.cut
				if !testing.expect(t, cut.client_deadline.entry == 1 && cut.client_deadline.completed == 2 &&
				   cut.client_deadline.operand == submission.expiry && !cut.duplicate &&
				   cut.client_serial_lock == {} && cut.client_submit == {} && cut.client_echo_live == {} &&
				   cut.client_confirm_ready == {} && trial.result == (.Refused if last else .Waiting)) {return}
				if last {
					if !testing.expect(t, cut.order == 2 && !cut.client_deadline.value && cut.client_chain == {}) {return}
				} else if !testing.expect(t, cut.client_deadline.value && cut.client_reply.value == submission &&
				   cut.order == cut.client_reply.completed) {return}
			}
		}
		after, checked := owner_names(&h)
		actual, _, reprojected := owner_project(&h, after)
		projected_before.reply = {}
		if !testing.expect(t, checked && after == before && reprojected && actual == projected_before) {return}
		// REPLY is still readable after logical completion, even after another submit.
		step = owner_dispatch(&h, .Submit, 0)
		if !testing.expect(t, step.status == .Observed && step.result == .Submitted && h.submission == submission) {return}
		step = owner_dispatch(&h, .Read, 1)
		if !testing.expect(t, step.status == .Unavailable && step.field == .Client &&
		   h.probe.order == 0 && h.client_head == .None && len(h.client_trials) == 0) {return}
		// Election clears the projection flag. The completed logical client still cannot re-enter.
		actions := [?]Owner_Test_Action{{.Crash, 0, .Cut}, {.Lock, 2, .Elected}}
		if !owner_test_actions(t, &h, actions[:], 12) || !testing.expect(t, !h.logical_read) {return}
		step = owner_dispatch(&h, .Read, 1)
		if !testing.expect(t, step.status == .Unavailable && step.field == .Client &&
		   h.probe.order == 0 && h.client_head == .None && len(h.client_trials) == 0) {return}
	}
}

@(test)
deskproof_owner_confirmation_tail :: proc(t: ^testing.T) {
	for drift in 0 ..< 6 {
		path: link.Path
		if !testing.expect(t, owner_test_home(&path)) {return}
		h := owner_history(owner_path_text(&path), true)
		defer {
			errors, live := owner_cleanup(&h)
			testing.expect(t, errors == 0 && live == 0)
			testing.expect(t, os.remove_all(h.home) == nil)
		}
		if !owner_test_boot(t, &h) {return}
		for op in ([?]Owner_Op{.Submit, .Rename_Open, .Read_Process, .Consume, .Rotate, .Deliver, .Take_Ack, .Publish_Ack}) {
			arg := i64(1) if op == .Rotate || op == .Deliver || op == .Publish_Ack else 0
			step := owner_dispatch(&h, op, arg)
			if !testing.expect(t, step.status == .Observed) {return}
		}
		owner_release_poll(&h)
		request := h.submission
		held := true
		head: Owner_Cut
		done, _, echo := attach_attempt(&h.client, h.serial, time.Tick{_nsec = request.expiry}, &held, &request, &head)
		if !testing.expect(t, done && echo == request && head.client_reply.value == echo &&
			head.client_echo_live.value && head.client_confirm_ready.entry == 0) {return}
		ready, ready_state := read_rendezvous(h.dir, READY_FILE, 1)
		if !testing.expect(t, ready_state == .Private) {return}
		switch drift {
		case 0: // Match unchanged real READY.
		case 1:
			ready.stamp.selection_generation += 1
		case 2:
			ready.incarnation[0] ~= 1
			if ready.incarnation == {} {ready.incarnation[1] = 1}
		case 3:
			// A different named APP_LOCK breaks the frozen client chain.
			if !testing.expect(t, owner_dispatch(&h, .Replace_Lock, 0).status == .Observed) {return}
		case 4:
			// Wait on the exact deadline from the submitted Open.
			if !testing.expect(t, owner_dispatch(&h, .Expire, 0).status == .Observed) {return}
		case 5:
			ready.challenge[0] ~= 2
			if ready.challenge == {} {ready.challenge[1] = 1}
			ready.lock.device ~= 1
		}
		if (drift == 1 || drift == 2 || drift == 5) &&
		   !testing.expect(t, publish_rendezvous(h.dir, READY_FILE, 1, ready)) {return}
		tail: Owner_Cut
		result := attach_confirm(&h.client, request, echo, &tail)
		testing.expect_value(t, result, Desktop_Election.Attached if drift == 0 || drift == 5 else .Refused)
		testing.expect(t, tail.client_confirm_ready.entry == 1 && tail.client_confirm_ready.value == ready)
		testing.expect(t, (tail.client_confirm_chain.entry != 0) == (drift != 1 && drift != 2))
		testing.expect(t, (tail.client_confirm_live.entry != 0) == (drift == 0 || drift == 4 || drift == 5))
		if drift == 4 {testing.expect(t, !tail.client_confirm_live.value && tail.client_confirm_live.operand == request.expiry)}
	}
}

@(test)
deskproof_owner_bad_decode_still_retires :: proc(t: ^testing.T) {
	path: link.Path
	if !testing.expect(t, owner_test_home(&path)) {return}
	h := owner_history(owner_path_text(&path), true)
	defer {
		errors, live := owner_cleanup(&h)
		testing.expect(t, errors == 0 && live == 0)
		testing.expect(t, os.remove_all(h.home) == nil)
	}
	if !owner_test_boot(t, &h) {return}
	// A stable private OPEN whose framing cannot be decoded.
	bad: [RECORD_SIZE]u8
	if !testing.expect(t, publish_record(h.dir, OPEN_FILE, bad[:])) {return}
	if !testing.expect(t, owner_begin_poll(&h)) {return}
	if !testing.expect(t, owner_drain(&h, true).status == .Observed) {return}
	if !testing.expect(t, owner_rename_step(&h).result == .Renamed) {return}
	cut: Owner_Cut
	request, status := poll_read(h.o, &cut)
	claimed, ok := poll_consume(h.o, h.captured, request, status, &cut)
	testing.expect(t, status == .Unsafe && !claimed && ok &&
		cut.process_read.completed < cut.process_retire.entry && cut.process_retire.value &&
		cut.claim_live.entry == 0 && cut.rotation_publish.entry == 0)
	st: posix.stat_t
	testing.expect_value(t, file_at(h.dir, PROCESS_FILE, &st), File_State.Missing)
}

@(test)
deskproof_owner_split_stale_open_preserves_wire :: proc(t: ^testing.T) {
	path: link.Path
	if !testing.expect(t, owner_test_home(&path)) {return}
	h := owner_history(owner_path_text(&path), true)
	defer {
		errors, live := owner_cleanup(&h)
		testing.expect(t, errors == 0 && live == 0)
		testing.expect(t, os.remove_all(h.home) == nil)
	}
	if !owner_test_boot(t, &h) {return}
	if !testing.expect(t, owner_dispatch(&h, .Submit, 0).result == .Submitted) {return}
	before, stable := owner_names(&h)
	if !testing.expect(t, stable && before[3].state == .Private) {return}
	for profile in ([2]i64{2, 1}) {
		if !testing.expect(t, owner_dispatch(&h, .Select, profile).result == .Selected) {return}
	}
	ready := owner_dispatch(&h, .Ready, 1)
	after, seen := owner_names(&h)
	if !testing.expect(t, ready.result == .Ready && seen && after[3] == before[3] &&
	   after[1].state == .Missing && after[2].state == .Missing && h.probe.open_stat.entry == 0 &&
	   h.o.ready.stamp.selection_generation == 3 && h.frozen.stamp.selection_generation == 1) {return}
	if !testing.expect(t, owner_dispatch(&h, .Rename_Open, 0).result == .Renamed) {return}
	moved, measured := owner_names(&h)
	if !testing.expect(t, measured && moved[1] == before[3] && moved[3].state == .Missing) {return}
	step := owner_dispatch(&h, .Read_Process, 0)
	if !testing.expect(t, step.result == .Read && step.input == h.submitted_wire) {return}
	step = owner_dispatch(&h, .Consume, 0)
	if !testing.expect(t, step.result == .Refused && step.arg == 1 &&
		h.probe.process_retire.value && h.probe.claim_live.entry == 0) {return}
	step = owner_dispatch(&h, .Deliver, 1)
	testing.expect(t, step.result == .Refused && !step.called && h.o.pending == {} && h.o.accepted == {})
}

@(private)
Election_Control :: enum {
	Missing, Private, Wrong_Root, Wrong_Lock, Malformed, Unsafe_Ready, Unsafe_Process, Unsafe_Reply,
	Unsafe_Open, Unsafe_Serial, Selection_Fails,
}

@(private)
owner_election_fixture :: proc(h: ^Owner_History, control: Election_Control) -> bool {
	if control == .Missing {return true}
	seed, elected := desktop_owner_open(h.home, context.allocator)
	if elected != .Elected || seed == nil {return false}
	desktop_owner_attached(seed, true)
	sync.mutex_lock(&seed.selection)
	ok := poll_owner(seed)
	ready := seed.ready
	sync.mutex_unlock(&seed.selection)
	closed := desktop_owner_close(seed)
	if !ok || !closed || ready == {} {return false}
	request := ready
	request.nonce[0] = 1
	request.expiry = time.tick_add(time.tick_now(), OPEN_LIMIT)._nsec
	if !publish_rendezvous(h.dir, PROCESS_FILE, 2, request) ||
	   !publish_rendezvous(h.dir, REPLY_FILE, 3, request) ||
	   !publish_rendezvous(h.dir, OPEN_FILE, 2, request) {return false}
	switch control {
	case .Missing, .Private: return true
	case .Wrong_Root:
		ready.stamp.root.device ~= 1
		return publish_rendezvous(h.dir, READY_FILE, 1, ready)
	case .Wrong_Lock:
		ready.lock.device ~= 1
		return publish_rendezvous(h.dir, READY_FILE, 1, ready)
	case .Malformed:
		image: [RECORD_SIZE]u8
		record_encode(ready, 1, &image)
		image[7] = 3
		return publish_record(h.dir, READY_FILE, image[:])
	case .Unsafe_Ready, .Unsafe_Process, .Unsafe_Reply, .Unsafe_Open, .Unsafe_Serial:
		name: cstring
		#partial switch control {
		case .Unsafe_Ready: name = READY_FILE
		case .Unsafe_Process: name = PROCESS_FILE
		case .Unsafe_Reply: name = REPLY_FILE
		case .Unsafe_Open: name = OPEN_FILE
		case .Unsafe_Serial:
			name = OPEN_LOCK
			fd := open_lock(h.dir, name)
			if fd < 0 || posix.close(fd) != .OK {return false}
		case:
			return false
		}
		if log_renameat(i32(h.dir), name, i32(h.dir), "owner.quarantine") != 0 {return false}
		return posix.mkdirat(h.dir, name, transmute(posix.mode_t)u16(0o700)) == .OK
	case .Selection_Fails:
		fd, status := approot.open(h.home, .Profiles, false)
		if status != .Ready {return false}
		dir := posix.FD(fd)
		moved := log_renameat(fd, lc.CATALOG_NAME, fd, "owner.saved-catalog") == 0
		blocked := moved && posix.mkdirat(dir, lc.CATALOG_NAME, transmute(posix.mode_t)u16(0o700)) == .OK
		return posix.close(dir) == .OK && blocked
	}
	return false
}

@(test)
deskproof_owner_election_retirement_matrix :: proc(t: ^testing.T) {
	for control in Election_Control {
		for staged in ([2]bool{false, true}) {
			path: link.Path
			if !testing.expect(t, owner_test_home(&path)) {return}
			h := owner_history(owner_path_text(&path), true)
			defer {
				errors, live := owner_cleanup(&h)
				testing.expect(t, errors == 0 && live == 0)
				testing.expect(t, os.remove_all(h.home) == nil)
			}
			if !testing.expect(t, owner_prepare(&h) && owner_election_fixture(&h, control)) {return}
			before, sampled := owner_names(&h)
			if !testing.expect(t, sampled) {return}
			quarantine: posix.stat_t
			saved := file_at(h.dir, "owner.quarantine", &quarantine)
			elected := control == .Missing || control == .Private || control == .Malformed
			switch staged {
			case true:
				step := owner_dispatch(&h, .Lock, 1)
				if !testing.expect(t, step.status == .Observed && step.result == (.Elected if elected else .Refused)) {return}
			case false:
				o, result := desktop_owner_open(h.home, context.allocator)
				h.o = o
				if !testing.expect(t, result == (.Elected if elected else .Refused)) {return}
			}
			after, measured := owner_names(&h)
			if !testing.expect(t, measured) {return}
			retired_count := 3
			unsafe_at := -1
			#partial switch control {
			case .Wrong_Root, .Wrong_Lock: retired_count = 0
			case .Unsafe_Ready: retired_count, unsafe_at = 0, 0
			case .Unsafe_Process: retired_count, unsafe_at = 1, 1
			case .Unsafe_Reply: retired_count, unsafe_at = 2, 2
			}
			for name, i in ([3]cstring{READY_FILE, PROCESS_FILE, REPLY_FILE}) {
				if i < retired_count {testing.expect_value(t, after[i].state, File_State.Missing)}
				else {testing.expect(t, after[i] == before[i])}
				if staged {
					slot := &h.election.retire[i]
					testing.expect(t, (slot.entry != 0) == (i < retired_count || i == unsafe_at))
					if slot.entry != 0 {
						testing.expect(t, slot.operand.name == owner_name_bytes(name) &&
							(slot.unlink.entry != 0) == (i < retired_count && before[i].state == .Private))
					}
				}
			}
			testing.expect(t, after[3] == before[3])
			if saved == .Private {
				after_quarantine: posix.stat_t
				testing.expect(t, file_at(h.dir, "owner.quarantine", &after_quarantine) == .Private &&
					same_inode(&quarantine, &after_quarantine))
			}
			if staged {
				cut := &h.election
				if control == .Wrong_Root {testing.expect(t, !cut.root_match.value && cut.lock_match.entry == 0)}
				if control == .Wrong_Lock {testing.expect(t, cut.root_match.value && !cut.lock_match.value && cut.lock_match.entry != 0)}
				if control == .Malformed {testing.expect(t, cut.prior_record.raw_status == .Private && !cut.prior_record.decoded.value)}
				if control == .Unsafe_Open {testing.expect(t, cut.open_check[0].value == .Unsafe && cut.open_check[1].entry == 0)}
				if control == .Unsafe_Serial {testing.expect(t, cut.open_check[1].entry != 0 && cut.open_check[1].value == .Unsafe)}
				if control == .Selection_Fails {testing.expect(t, cut.selection.entry != 0 && !cut.selection.value && cut.close.freed)}
			}
			custody, probed := owner_probe_lock(&h)
			testing.expect(t, probed && custody == (.Contended if elected else .Acquired))
		}
	}
}

@(private)
owner_fail_allocation :: proc(_: rawptr, mode: mem.Allocator_Mode, _, _: int, _: rawptr, _: int, _: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {return nil, .Out_Of_Memory}
	return nil, .Mode_Not_Implemented
}

@(test)
deskproof_owner_allocation_refuses_before_custody :: proc(t: ^testing.T) {
	path: link.Path
	if !testing.expect(t, owner_test_home(&path)) {return}
	h := owner_history(owner_path_text(&path), true)
	defer {
		errors, live := owner_cleanup(&h)
		testing.expect(t, errors == 0 && live == 0)
		testing.expect(t, os.remove_all(h.home) == nil)
	}
	if !testing.expect(t, owner_prepare(&h)) {return}
	allocator := mem.Allocator{owner_fail_allocation, nil}
	for staged in ([2]bool{false, true}) {
		o: ^Desktop_Owner
		election: Desktop_Election
		cut: Owner_Election
		if staged {o, election = owner_open(h.home, allocator, &cut, h.attach_trials)}
		else {o, election = desktop_owner_open(h.home, allocator)}
		if !testing.expect(t, election == .Refused && o == nil) {
			_ = desktop_owner_close(o)
			return
		}
		if staged {
			testing.expect(t, cut.order == 2 && cut.allocation.entry == 1 && cut.allocation.completed == 2 &&
				!cut.allocation.value && cut.app_open.entry == 0 && cut.close == {})
		}
		custody, probed := owner_probe_lock(&h)
		testing.expect(t, probed && custody == .Acquired)
	}
}

@(test)
deskproof_owner_ready_admission_and_zero_paths :: proc(t: ^testing.T) {
	path: link.Path
	if !testing.expect(t, owner_test_home(&path)) {return}
	h := owner_history(owner_path_text(&path), true)
	defer {
		errors, live := owner_cleanup(&h)
		testing.expect(t, errors == 0 && live == 0)
		testing.expect(t, os.remove_all(h.home) == nil)
	}
	if !testing.expect(t, owner_prepare(&h)) {return}
	step := owner_dispatch(&h, .Ready, 1)
	if !testing.expect(t, step.status == .Observed && step.result == .Refused && h.probe.order == 0) {return}
	if !testing.expect(t, owner_dispatch(&h, .Lock, 1).result == .Elected) {return}
	_ = owner_dispatch(&h, .Host_Attach, 1)
	step = owner_dispatch(&h, .Ready, 2)
	if !testing.expect(t, step.result == .Refused && h.probe.order == 0) {return}
	step = owner_dispatch(&h, .Ready, -1)
	// The real draw ran, but the unavailable fault cut cannot publish.
	if !testing.expect(t, step.status == .Unavailable && step.field == .Ready &&
		h.probe.ready_drawn.challenge != {} && h.probe.ready_write.entry == 0) {return}
	st: posix.stat_t
	testing.expect_value(t, file_at(h.dir, READY_FILE, &st), File_State.Missing)
}

@(test)
deskproof_owner_ready_reread_detach_and_exit :: proc(t: ^testing.T) {
	path: link.Path
	if !testing.expect(t, owner_test_home(&path)) {return}
	h := owner_history(owner_path_text(&path), true)
	defer {
		errors, live := owner_cleanup(&h)
		testing.expect(t, errors == 0 && live == 0)
		testing.expect(t, os.remove_all(h.home) == nil)
	}
	if !testing.expect(t, owner_test_boot(t, &h)) {return}
	step := owner_dispatch(&h, .Ready, -1)
	if !testing.expect(t, step.result == .Ready && h.probe.ready_write.entry == 0 &&
		h.probe.ready_read.result == .Private && h.probe.ready_read.value == h.o.ready) {return}
	_ = owner_dispatch(&h, .Host_Attach, 0)
	step = owner_dispatch(&h, .Ready, 1)
	if !testing.expect(t, step.result == .Refused && h.probe.ready_removal.unlink.value &&
		h.probe.ready_removal.sync.value && h.probe.ready_read.entry == 0 && h.o.ready == {}) {return}
	step = owner_dispatch(&h, .Ready, 1)
	if !testing.expect(t, step.result == .Refused && h.probe.ready_removal.entry == 0) {return}
	_ = owner_dispatch(&h, .Stop, 0)
	step = owner_dispatch(&h, .Ready, 1)
	if !testing.expect(t, step.result == .Refused && h.probe.loop_stopped && h.probe.order == 0) {return}
	step = owner_dispatch(&h, .Shutdown, 0)
	if !testing.expect(t, step.status == .Unavailable && !h.exited && h.probe.exit_removal.entry == 0) {return}
	step = owner_dispatch(&h, .Shutdown, 1)
	if !testing.expect(t, step.result == .Retired && h.exited && h.probe.exit_removal.found.value == .Missing &&
		h.probe.exit_removal.unlink.entry == 0 && h.probe.exit_removal.sync.entry == 0) {return}
	step = owner_dispatch(&h, .Shutdown, 1)
	testing.expect(t, step.status == .Unavailable && h.probe.exit_removal.entry == 0)
}

@(test)
deskproof_owner_failed_poll_precedes_retirement :: proc(t: ^testing.T) {
	for staged in ([2]bool{false, true}) {
		path: link.Path
		if !testing.expect(t, owner_test_home(&path)) {return}
		h := owner_history(owner_path_text(&path), true)
		defer {
			errors, live := owner_cleanup(&h)
			testing.expect(t, errors == 0 && live == 0)
			testing.expect(t, os.remove_all(h.home) == nil)
		}
		if !testing.expect(t, owner_prepare(&h) && owner_dispatch(&h, .Lock, 1).result == .Elected) {return}
		desktop_owner_attached(h.o, true)
		mode := transmute(posix.mode_t)u16(0o700)
		if !testing.expect(t, posix.mkdirat(h.dir, READY_FILE, mode) == .OK) {return}
		if staged {
			step := owner_dispatch(&h, .Ready, 1)
			if !testing.expect(t, step.result == .Refused && h.probe.poll_failed && !h.probe.failure_signal_before &&
				h.probe.failure_signal_after && h.probe.failure_after.stamp == {} && !h.probe.failure_after.stopping &&
				h.probe.ready_write.destination.value == .Unsafe && h.probe.ready_write.moved.entry == 0 &&
				h.probe.ready_write.cleanup.result && h.probe.exit_removal.entry == 0) {return}
			step = owner_dispatch(&h, .Shutdown, 1)
			if !testing.expect(t, step.result == .Fault && h.exited && h.probe.exit_fault_before &&
				h.probe.exit_removal.found.value == .Unsafe && h.probe.exit_removal.unlink.entry == 0) {return}
		} else {
			service := desktop_owner_service(h.o)
			if !testing.expect(t, service.run(service.data, service.signal) == "desktop-owner") {return}
		}
		custody, probed := owner_probe_lock(&h)
		testing.expect(t, probed && custody == .Contended && h.o.fault && signal_stopped(&h.o.signal))
		testing.expect_value(t, posix.unlinkat(h.dir, READY_FILE, {.REMOVEDIR}), posix.result.OK)
	}
}

@(private)
Owner_Takeover_Control :: struct {
	home: string,
	trials: []Owner_Cut,
	cut: Owner_Election,
	result: Desktop_Election,
	closed: bool,
}

@(private)
owner_test_takeover :: proc(control: ^Owner_Takeover_Control) {
	o, result := owner_open(control.home, context.allocator, &control.cut, control.trials)
	control.result = result
	control.closed = desktop_owner_close(o)
}

@(test)
deskproof_owner_observed_takeover_and_submitted_refusal :: proc(t: ^testing.T) {
	for submit in ([2]bool{false, true}) {
		path: link.Path
		if !testing.expect(t, owner_test_home(&path)) {return}
		h := owner_history(owner_path_text(&path), true)
		defer {
			errors, live := owner_cleanup(&h)
			testing.expect(t, errors == 0 && live == 0)
			testing.expect(t, os.remove_all(h.home) == nil)
		}
		if !testing.expect(t, owner_prepare(&h) && owner_dispatch(&h, .Lock, 1).result == .Elected) {return}
		if submit {
			desktop_owner_attached(h.o, true)
			if !testing.expect(t, owner_dispatch(&h, .Ready, 1).result == .Ready) {return}
		}
		trials, err := make([]Owner_Cut, len(h.attach_trials))
		if !testing.expect(t, err == nil) {return}
		defer delete(trials)
		allocator := context.allocator
		control, alloc_err := new(Owner_Takeover_Control, allocator)
		if !testing.expect(t, alloc_err == nil) {return}
		defer free(control, allocator)
		control.home = h.home
		control.trials = trials
		// lifetime: this test owns control, trials, and the home path through the join.
		caller := thread.create_and_start_with_poly_data(control, owner_test_takeover)
		if !testing.expect(t, caller != nil) {return}
		defer if caller != nil {thread.destroy(caller)}
		limit := time.tick_add(time.tick_now(), 2 * time.Second)
		seen := false
		wire: [RECORD_SIZE]u8
		for time.tick_now()._nsec < limit._nsec {
			if submit {
				seen = read_record(h.dir, OPEN_FILE, wire[:]) == .Private
			} else {
				fd := posix.openat(h.dir, OPEN_LOCK, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
				if fd >= 0 {
					meta: posix.stat_t
					pinned := checked_file(h.dir, OPEN_LOCK, fd, &meta)
					got := log_flock(i32(fd), 2 | 4)
					seen = pinned && got != 0 && contended()
					if !testing.expect(t, posix.close(fd) == .OK) {return}
				}
			}
			if seen {break}
			time.sleep(time.Millisecond)
		}
		if !testing.expect(t, seen && owner_drop(&h)) {return}
		thread.destroy(caller)
		caller = nil
		cut := &control.cut
		if !testing.expect(t, control.closed && !cut.duplicate && cut.busy && cut.attach_count >= 2 &&
			cut.attach_open.completed < cut.attach_close.entry && cut.attach_close.value &&
			control.result == (.Refused if submit else .Elected)) {return}
		last := &trials[cut.attach_count-1]
		testing.expect(t, last.client_app_lock.entry != 0 && last.client_app_lock.value == 0)
		if submit {
			after: [RECORD_SIZE]u8
			testing.expect(t, cut.retire == {} && cut.close.freed &&
				read_record(h.dir, OPEN_FILE, after[:]) == .Private && after == wire)
		} else {
			testing.expect(t, cut.second_chain.entry > cut.attach_close.completed && cut.transferred != 0)
			for slot in cut.retire {testing.expect(t, slot.found.value == .Missing && slot.result && slot.unlink.entry == 0)}
		}
	}
}
