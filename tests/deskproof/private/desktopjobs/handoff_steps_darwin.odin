#+build darwin
package desktopjobs

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:sync"
import "core:sys/kqueue"
import "core:sys/posix"
import "core:thread"
import app "../appmodel"
import as "../appservice"
import fs "../darwinfs"
import x "../instanceexecution"
import local "../instanceexecution/local"
import ins "../instances"
import wh "../workerhost"
import rh "../runhost"
import link "../../tests/deskproof/transport/link"

// The transport schema is mirrored in the checkout handoff adapter. Only
// request operands cross into this package. Product state stays owned here.

@(private = "file")
Handoff_Op :: enum {
	init, offerPublish, offerInvalidate, offerTake, review, peer, launch, generationBoundary, spawn,
	frame, persist, queue, flush, receive, reserve, competingReserve, mkdir, start, issue, finish, stop,
	loss, exit, reconcile, retire, signal,
	offerSuccessor, offerTakeExact, offerInvalidateExact, allocateTicket, enterKey, beforeQueue,
	queueFailed, childFailure, sampleRunningWait,
}

@(private = "file")
Handoff_Phase :: enum {
	Idle, Enqueued, Active, Rejected, Blocked, Exited, Reconciled, Retired,
}

@(private = "file")
Handoff_Child :: enum {
	None, Intent, PreparedReceived, Reserved, StartReceived, Directory, Started,
}

@(private = "file")
Handoff_Disk :: enum {
	Idle, Intent, Prepared, Confirmed, Acknowledged,
}

@(private = "file")
Handoff_Pending :: enum {
	None, Prepared, Confirmed, Acknowledged,
}

@(private = "file")
Handoff_Ack :: enum {
	None, PreparedQueued, PreparedFlushed, StartQueued, StartFlushed,
}

@(private = "file")
Handoff_Mode :: enum {
	Instance, Concurrent, Reload, Catalog,
}

@(private = "file")
Handoff_Peer :: enum {
	None, Full, UntargetedBlock, Confirmed, Prepared, AckPending, Blocked, Settled, Won,
}

@(private = "file")
Handoff_Winner :: enum {
	None, Completed, Cancelled, Failed,
}

@(private = "file")
Handoff_Loss :: enum {
	None, Prepared, Start, owner, expiry,
}

@(private = "file")
Handoff_Status :: enum {
	Idle, Pending, Busy, Indeterminate, Stale, Refused, Requested, Committed, AdmissionInterrupted,
	Completed, Cancelled, Failed,
}

@(private = "file")
Handoff_Result :: enum {
	Idle, Published, Refused, Invalidated, Stale, Taken, Affirmative, Full, UntargetedBlock, Confirmed,
	Prepared, AckPending, Blocked, Settled, Pending, Indeterminate, Busy, Max, Acknowledged,
	AdmissionInterrupted, Queued, Flushed, Received, Reserve, Created, Start, Issued, Completed,
	Cancelled, Failed, Ignored, Requested, PreparedLost, Interrupted, Exited, Signalled, Suppressed,
	Allocated, Observed, Locked, None, TERM, KILL,
}

@(private = "file")
Handoff_Binding :: struct {
	session: u64,
	plan: u64,
	instance: u64,
	grant: u64,
	stamp: u64,
	access: u64,
	bytes: u64,
	route: u64,
	level: u64,
	consent: bool,
}

@(private = "file")
Handoff_Projection :: struct {
	phase: Handoff_Phase,
	child: Handoff_Child,
	disk: Handoff_Disk,
	durable: Handoff_Disk,
	pending: Handoff_Pending,
	ack: Handoff_Ack,
	visible: bool,
	premature: bool,
	committed: bool,
	offer: u64,
	serial: u64,
	ticket: u64,
	lastTicket: u64,
	generation: u64,
	nextSession: u64,
	mode: Handoff_Mode,
	frozen: Handoff_Binding,
	actual: Handoff_Binding,
	reviewed: bool,
	owner: bool,
	live: bool,
	stop: bool,
	exited: bool,
	locked: bool,
	uncertain: bool,
	blocked: bool,
	retryable: bool,
	reaped: bool,
	orphan: bool,
	peer: Handoff_Peer,
	reserved: bool,
	abandoned: bool,
	mkdir: bool,
	started: bool,
	issued: u64,
	winner: Handoff_Winner,
	loss: Handoff_Loss,
	status: Handoff_Status,
	physical: bool,
	takenSerial, takenKey, offerKey, hubCounter: u64,
	keyHeld: bool,
	sendCut: Handoff_Send_Cut,
	fileSynced: bool,
	childFailure, childResult: Handoff_Failure,
	pid, birth: u64,
	waited: Handoff_Wait,
	elapsed: u64,
	termSent, killSent: bool,
}

@(private = "file")
Handoff_Argument :: enum {
	Instance, Concurrent, Reload, Catalog,
	Full, UntargetedBlock, Confirmed, Prepared, AckPending, Blocked, Settled,
	Prepare, Reserved, Admitted, rename, directorySync, broken, wrongPredecessor,
	Prepared_Ack, Start_Ack, PreparedQueued, StartQueued, PreparedFlushed, StartFlushed,
	exact, rows, bytes, route, level, grant, stamp, consent,
	Completed, Cancelled, Failed, socket, owner, expiry, wait, orphan, uncertain,
	absent, settled, damaged, busy, wrongBirth, wrongPin, physical, fileSync,
}

@(private = "file")
Handoff_Stimulus :: struct {op: Handoff_Op, arg: Handoff_Argument, key: u64, review: Handoff_Binding, offer_key: u64}

@(private = "file")
Handoff_Failure :: enum {None, AdmissionInterrupted, Indeterminate}

@(private = "file")
Handoff_Send_Cut :: enum {None, Prepared_Ack, Start_Ack}

@(private = "file")
Handoff_Wait :: enum {None, Running, Exited, Uncertain}

@(private = "file")
Handoff_Exchange :: enum {None, Prepare, Reserved}

@(private = "file")
Handoff_History :: struct {
	prevFailure, prevResult: Handoff_Failure,
	exchange: Handoff_Exchange,
	expected: Handoff_Failure,
}

@(private = "file")
Handoff_Event :: struct {
	op: Handoff_Op,
	arg: Handoff_Argument,
	has_arg: bool,
	key: u64,
	input: Handoff_Binding,
	result: Handoff_Result,
}

@(private = "file")
HANDOFF_SERIAL_MAX :: (u64(1)<<56)-1

@(private = "file")
HANDOFF_PLAN_A :: Handoff_Binding{session = 1, plan = 1, instance = 11, grant = 21, stamp = 1,
	access = 1, bytes = 1, route = 1, level = 1, consent = true}

@(private)
HANDOFF_PLAN_B :: Handoff_Binding{session = 1, plan = 2, instance = 12, grant = 22, stamp = 1,
	access = 1, bytes = 1, route = 1, level = 1, consent = true}

@(private = "file")
handoff_put_binding :: proc(c: ^link.Cursor, p: Handoff_Binding) {
	link.put_be(c, p.session)
	link.put_be(c, p.plan)
	link.put_be(c, p.instance)
	link.put_be(c, p.grant)
	link.put_be(c, p.stamp)
	link.put_be(c, p.access)
	link.put_be(c, p.bytes)
	link.put_be(c, p.route)
	link.put_be(c, p.level)
	link.put_bool(c, p.consent)
}

@(private = "file")
handoff_tags :: proc($T: typeid) -> []T {
	when T == Handoff_Op {
		@static values := [?]T{
			.init, .offerPublish, .offerInvalidate, .offerTake, .review, .peer, .launch, .generationBoundary,
			.spawn, .frame, .persist, .queue, .flush, .receive, .reserve, .competingReserve, .mkdir, .start,
			.issue, .finish, .stop, .loss, .exit, .reconcile, .retire, .signal, .offerSuccessor,
			.offerTakeExact, .offerInvalidateExact, .allocateTicket, .enterKey, .beforeQueue, .queueFailed,
			.childFailure, .sampleRunningWait,
		}
		return values[:]
	} else when T == Handoff_Phase {
		@static values := [?]T{.Idle, .Enqueued, .Active, .Rejected, .Blocked, .Exited, .Reconciled, .Retired}
		return values[:]
	} else when T == Handoff_Child {
		@static values := [?]T{.None, .Intent, .PreparedReceived, .Reserved, .StartReceived, .Directory, .Started}
		return values[:]
	} else when T == Handoff_Disk {
		@static values := [?]T{.Idle, .Intent, .Prepared, .Confirmed, .Acknowledged}
		return values[:]
	} else when T == Handoff_Pending {
		@static values := [?]T{.None, .Prepared, .Confirmed, .Acknowledged}
		return values[:]
	} else when T == Handoff_Ack {
		@static values := [?]T{.None, .PreparedQueued, .PreparedFlushed, .StartQueued, .StartFlushed}
		return values[:]
	} else when T == Handoff_Mode {
		@static values := [?]T{.Instance, .Concurrent, .Reload, .Catalog}
		return values[:]
	} else when T == Handoff_Peer {
		@static values := [?]T{
			.None, .Full, .UntargetedBlock, .Confirmed, .Prepared, .AckPending, .Blocked, .Settled, .Won,
		}
		return values[:]
	} else when T == Handoff_Winner {
		@static values := [?]T{.None, .Completed, .Cancelled, .Failed}
		return values[:]
	} else when T == Handoff_Loss {
		@static values := [?]T{.None, .Prepared, .Start, .owner, .expiry}
		return values[:]
	} else when T == Handoff_Status {
		@static values := [?]T{
			.Idle, .Pending, .Busy, .Indeterminate, .Stale, .Refused, .Requested, .Committed,
			.AdmissionInterrupted, .Completed, .Cancelled, .Failed,
		}
		return values[:]
	} else when T == Handoff_Send_Cut {
		@static values := [?]T{.None, .Prepared_Ack, .Start_Ack}
		return values[:]
	} else when T == Handoff_Failure {
		@static values := [?]T{.None, .AdmissionInterrupted, .Indeterminate}
		return values[:]
	} else when T == Handoff_Wait {
		@static values := [?]T{.None, .Running, .Exited, .Uncertain}
		return values[:]
	} else when T == Handoff_Exchange {
		@static values := [?]T{.None, .Prepare, .Reserved}
		return values[:]
	} else when T == Handoff_Result {
		@static values := [?]T{
			.Idle, .Published, .Refused, .Invalidated, .Stale, .Taken, .Affirmative, .Full, .UntargetedBlock,
			.Confirmed, .Prepared, .AckPending, .Blocked, .Settled, .Pending, .Indeterminate, .Busy, .Max,
			.Acknowledged, .AdmissionInterrupted, .Queued, .Flushed, .Received, .Reserve, .Created, .Start,
			.Issued, .Completed, .Cancelled, .Failed, .Ignored, .Requested, .PreparedLost, .Interrupted,
			.Exited, .Signalled, .Suppressed, .Allocated, .Observed, .Locked, .None, .TERM, .KILL,
		}
		return values[:]
	}
	return nil
}

@(private = "file")
handoff_put_tag :: proc(c: ^link.Cursor, value: $T) {
	for entry, i in handoff_tags(T) {
		if entry == value {link.put_be(c, u16(i+1)); return}
	}
	c.bad = true
}

@(private = "file")
handoff_put_projection :: proc(c: ^link.Cursor, p: Handoff_Projection) {
	handoff_put_tag(c, p.phase)
	handoff_put_tag(c, p.child)
	handoff_put_tag(c, p.disk)
	handoff_put_tag(c, p.durable)
	handoff_put_tag(c, p.pending)
	handoff_put_tag(c, p.ack)
	link.put_bool(c, p.visible)
	link.put_bool(c, p.premature)
	link.put_bool(c, p.committed)
	link.put_be(c, p.offer)
	link.put_be(c, p.serial)
	link.put_be(c, p.ticket)
	link.put_be(c, p.lastTicket)
	link.put_be(c, p.generation)
	link.put_be(c, p.nextSession)
	handoff_put_tag(c, p.mode)
	handoff_put_binding(c, p.frozen)
	handoff_put_binding(c, p.actual)
	link.put_bool(c, p.reviewed)
	link.put_bool(c, p.owner)
	link.put_bool(c, p.live)
	link.put_bool(c, p.stop)
	link.put_bool(c, p.exited)
	link.put_bool(c, p.locked)
	link.put_bool(c, p.uncertain)
	link.put_bool(c, p.blocked)
	link.put_bool(c, p.retryable)
	link.put_bool(c, p.reaped)
	link.put_bool(c, p.orphan)
	handoff_put_tag(c, p.peer)
	link.put_bool(c, p.reserved)
	link.put_bool(c, p.abandoned)
	link.put_bool(c, p.mkdir)
	link.put_bool(c, p.started)
	link.put_be(c, p.issued)
	handoff_put_tag(c, p.winner)
	handoff_put_tag(c, p.loss)
	handoff_put_tag(c, p.status)
	link.put_bool(c, p.physical)
	link.put_be(c, p.takenSerial)
	link.put_be(c, p.takenKey)
	link.put_be(c, p.offerKey)
	link.put_be(c, p.hubCounter)
	link.put_bool(c, p.keyHeld)
	handoff_put_tag(c, p.sendCut)
	link.put_bool(c, p.fileSynced)
	handoff_put_tag(c, p.childFailure)
	handoff_put_tag(c, p.childResult)
	link.put_be(c, p.pid)
	link.put_be(c, p.birth)
	handoff_put_tag(c, p.waited)
	link.put_be(c, p.elapsed)
	link.put_bool(c, p.termSent)
	link.put_bool(c, p.killSent)
}

@(private = "file")
handoff_put_history :: proc(c: ^link.Cursor, p: Handoff_History) {
	handoff_put_tag(c, p.prevFailure)
	handoff_put_tag(c, p.prevResult)
	handoff_put_tag(c, p.exchange)
	handoff_put_tag(c, p.expected)
}
@(private = "file")
handoff_Physical_Fault :: enum {None, Pipe, Duplicate, Wrong_Candidate, Later, Directory}

@(private = "file")
handoff_Physical_Observation :: struct {
	result_pin, completion_pin: link.Pin,
	callback: [11]u64,
	result: [64]u8,
	result_size: u32,
	exit_pid, exit_status: i32,
}

@(private = "file")
handoff_Run_Names :: struct {
	names: [32][256]u8,
	count: int,
}

@(private = "file")
handoff_Physical_Write :: struct {
	fault: handoff_Physical_Fault,
	owner_loss, reserved: bool,
	run, store, home, candidate, backup, decoy: i32,
	ends: [2]posix.FD,
	pipe_error, file_errno, directory_errno: i32,
	flags: i32,
	names: handoff_Run_Names,
	temporary: [256]u8,
	temp_pin, intent_pin, owner_pin, directory_pin, store_pin: wh.Desktop_File,
	intent, next: wh.Desktop_Slot_Record,
	observed: handoff_Physical_Observation,
	hook_at, lost_at: u64,
	installed, restored, rejected, owner_moved, predecessor_moved: bool,
	error: string,
}

foreign import handoff_libc "system:c"

@(default_calling_convention = "c")
foreign handoff_libc {
	@(private = "file", link_name = "fsync")
	handoff_physical_fsync :: proc(fd: i32) -> i32 ---
	@(private = "file", link_name = "__error")
	handoff_physical_errno :: proc() -> ^i32 ---
	@(private = "file", link_name = "flock")
	handoff_physical_flock :: proc(fd, op: i32) -> i32 ---
}

@(private = "file")
handoff_dir_names :: proc(parent: i32, out: ^handoff_Run_Names) -> bool {
	out^ = {}
	fd := posix.openat(posix.FD(parent), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	dir := posix.fdopendir(fd)
	if dir == nil {
		_ = posix.close(fd)
		return false
	}
	ok := true
	for {
		handoff_physical_errno()^ = 0
		entry := posix.readdir(dir)
		if entry == nil {ok = handoff_physical_errno()^ == 0; break}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." {continue}
		if out.count == len(out.names) || len(name) >= len(out.names[0]) {ok = false; break}
		copy(out.names[out.count][:], name)
		out.count += 1
	}
	return posix.closedir(dir) == .OK && ok
}

@(private = "file")
handoff_find_temporary :: proc(p: ^handoff_Physical_Write) -> bool {
	now: handoff_Run_Names
	if !handoff_dir_names(p.run, &now) || now.count != p.names.count + 1 {return false}
	for entry in p.names.names[:p.names.count] {
		if !handoff_has_name(&now, entry) {return false}
	}
	p.temporary = {}
	for &entry in now.names[:now.count] {
		if handoff_has_name(&p.names, entry) {continue}
		if p.temporary[0] != 0 {return false}
		name := string(cstring(&entry[0]))
		if len(name) != 33 || name[:9] != ".desktop-" {return false}
		for c in name[9:] {
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
		}
		p.temporary = entry
	}
	return p.temporary[0] != 0
}

@(private = "file")
handoff_has_name :: proc(set: ^handoff_Run_Names, name: [256]u8) -> bool {
	for entry in set.names[:set.count] {
		if entry == name {return true}
	}
	return false
}

@(private = "file")
handoff_read_exact :: proc(dir: i32, name: cstring, output: []u8, full: ^link.Pin = nil, until: u64 = max(u64)) -> (wh.Desktop_File, bool) {
	fd := posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, false}
	pin, bound := wh.desktop_file_at(dir, name, i32(fd))
	st: posix.stat_t
	if full != nil {
		bound = bound && posix.fstat(fd, &st) == .OK
		if bound {full^ = handoff_native_pin(st)}
	}
	at := 0
	started := wh.now_ms()
	for bound && at < len(output) && wh.now_ms()-started < 8000 && wh.now_ms() < until {
		n := posix.read(fd, raw_data(output[at:]), uint(len(output[at:])))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {break}
		at += int(n)
	}
	extra: u8
	end := false
	if at == len(output) {
		for wh.now_ms()-started < 8000 && wh.now_ms() < until {
			n := posix.read(fd, &extra, 1)
			if n < 0 && posix.errno() == .EINTR {continue}
			end = n == 0
			break
		}
	}
	after, still_bound := wh.desktop_file_at(dir, name, i32(fd))
	if full != nil && bound {
		bound = posix.fstat(fd, &st) == .OK && handoff_native_pin(st) == full^
	}
	closed := posix.close(fd) == .OK
	return pin, bound && still_bound && pin == after && end && closed
}

@(private = "file")
handoff_check_image :: proc(dir: i32, name: cstring, expected: ^wh.Desktop_Slot_Record) -> (wh.Desktop_File, bool) {
	raw: [size_of(wh.Desktop_Slot_Record)]u8
	pin, ok := handoff_read_exact(dir, name, raw[:])
	return pin, ok && bytes.equal(raw[:], (cast(^[size_of(wh.Desktop_Slot_Record)]u8)expected)[:])
}

@(private = "file")
handoff_named_absent :: proc(dir: i32, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

@(private = "file")
handoff_finished_report :: proc(p: ^handoff_Physical_Write, r: ^wh.Desktop_Record) -> (handoff_Physical_Observation, bool) {
	// Open the result independently of the expected callback class.
	got: handoff_Physical_Observation
	result_ok, completion_ok: bool
	st: posix.stat_t
	if posix.fstatat(posix.FD(p.home), "result", &st, {.SYMLINK_NOFOLLOW}) != .OK ||
	   st.st_size <= 0 || st.st_size > len(got.result) {return {}, false}
	got.result_size = u32(st.st_size)
	_, result_ok = handoff_read_exact(p.home, "result", got.result[:got.result_size], &got.result_pin)
	_, completion_ok = handoff_read_exact(p.home, "completion",
		(cast(^[size_of(got.callback)]u8)&got.callback)[:], &got.completion_pin)
	c := &got.callback
	// Fixed record published by the sealed offline child after run_desktop.
	phase := wh.Desktop_Phase.Reserved if p.reserved else .Prepare
	report := "true/Starting/1/Indeterminate" if p.reserved else "false/Starting/0/AdmissionInterrupted"
	return got, result_ok && completion_ok && string(got.result[:got.result_size]) == report &&
		c[0] == u64(phase) && c[1] == 1 && c[2] != 0 && c[2] <= p.hook_at &&
		c[3] >= p.lost_at && (c[3] < r.deadline if p.owner_loss else p.lost_at != r.deadline || c[3] >= r.deadline) &&
		c[4] == 0 && c[5] == u64(r.child) && c[6] == r.child_birth &&
		c[7] == r.ticket && c[8] == r.generation && c[9] == r.deadline &&
		c[10] == u64(wh.Desktop_Phase.Prepared_Ack if p.reserved else wh.Desktop_Phase.Intent)
}

@(private = "file")
handoff_same_report :: proc(readback, observed: handoff_Physical_Observation) -> bool {
	got := readback
	got.exit_pid, got.exit_status = observed.exit_pid, observed.exit_status
	return got == observed
}

@(private = "file")
handoff_report_class :: proc(f: ^Handoff_Fixture) -> Handoff_Failure {
	switch string(f.fault.observed.result[:f.fault.observed.result_size]) {
	case "false/Starting/0/AdmissionInterrupted": return .AdmissionInterrupted
	case "true/Starting/1/Indeterminate": return .Indeterminate
	}
	return .None
}

@(private = "file")
handoff_writer_matches :: proc(f: ^Handoff_Fixture, p: ^handoff_Physical_Write, fd: i32) -> bool {
	if fd <= 2 {return false}
	for retained in ([10]i32{p.run, p.store, p.home, f.table.dir, f.table.owner, f.resources.run_fd,
		f.resources.lock_fd, f.table.slots[f.slot].channel.fd, i32(p.ends[0]), i32(p.ends[1])}) {
		if fd == retained {return false}
	}
	name := cstring(&p.temporary[0])
	pin, pinned := wh.desktop_file_at(p.run, name, fd)
	st: posix.stat_t
	return pinned && pin == p.temp_pin && posix.fstat(posix.FD(fd), &st) == .OK &&
		st.st_size == posix.off_t(size_of(p.next)) &&
		posix.fcntl(posix.FD(fd), .GETFL) & 3 == 1 && // Darwin O_ACCMODE and O_WRONLY.
		posix.fcntl(posix.FD(fd), .GETFD) == 1 &&
		posix.lseek(posix.FD(fd), 0, .CUR) == posix.off_t(size_of(p.next))
}

@(private = "file")
handoff_physical_backup :: proc(p: ^handoff_Physical_Write, fd: i32) -> bool {
	p.flags = posix.fcntl(posix.FD(fd), .GETFD)
	if p.flags != 1 {return false}
	p.backup = wh.desktop_dup(fd)
	return p.backup >= 0
}

@(private = "file")
handoff_same_pipe :: proc(a, b: i32) -> bool {
	left, right: posix.stat_t
	return posix.fstat(posix.FD(a), &left) == .OK && posix.fstat(posix.FD(b), &right) == .OK &&
		posix.S_ISFIFO(left.st_mode) && left.st_mode == right.st_mode &&
		left.st_dev == right.st_dev && left.st_ino == right.st_ino
}

@(private = "file")
handoff_restore_description :: proc(p: ^handoff_Physical_Write, fd: i32) {
	// The After callback is synchronous, before workerhost's next use or
	// close of this descriptor. There can be no descriptor reuse here.
	if posix.dup2(posix.FD(p.backup), posix.FD(fd)) != posix.FD(fd) ||
	   posix.fcntl(posix.FD(fd), .SETFD, p.flags) != 0 {
		fmt.eprintln("deskproof desktopjobs could not restore its isolated sync descriptor")
		os.exit(1)
	}
	p.restored = true
}

@(private = "file")
handoff_substitute_description :: proc(p: ^handoff_Physical_Write, fd, substitute: i32) -> bool {
	if p.backup < 0 || posix.dup2(posix.FD(substitute), posix.FD(fd)) != posix.FD(fd) {return false}
	p.installed = true
	return true
}

@(private = "file")
handoff_timer_peek :: proc(pid: i32, until: u64 = 0) -> (wh.Desktop_Wait, posix.siginfo_t, posix.Errno) {
	// WNOWAIT leaves the only reap to the production slot wait.
	for {
		info: posix.siginfo_t
		if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOHANG, .NOWAIT}) == 0 {
			return (.Running if info.si_pid == 0 else .Exited), info, .NONE
		}
		err := posix.errno()
		if err != .EINTR || (until != 0 && wh.now_ms() >= until) {return .Uncertain, {}, err}
	}
}


@(private = "file")
Handoff_ID :: "deskproof"
@(private = "file")
HANDOFF_DURATION :: u64(1000)
@(private = "file")
HANDOFF_SOURCES :: [?]string{
	`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic A"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
	`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic B"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
}

@(private = "file")
Handoff_Fixture :: struct {
	server: ^link.Server,
	request: link.Request,
	request_action: u8,
	request_op: u16,
	current: Handoff_Stimulus,
	id: link.Identity,
	home: string,
	home_buf, store_buf: [posix.PATH_MAX]u8,
	plan_paths: [2][posix.PATH_MAX]u8,
	plans: [2]string,
	digests: [2]x.Digests,
	owner: ^as.Desktop_Owner,
	stamp: app.Desktop_Stamp,
	resources: as.Desktop_Launch_Owner,
	activation: ^thread.Thread,
	activation_result: string,
	table: ^Jobs,
	hub: ^app.Hub,
	runtime: app.Desktop_Runtime,
	target: local.Target,
	review: local.Review,
	approved: bool,
	key, admitted: app.Desktop_Key,
	taken: Offer_View,
	ticket, next_session: u64,
	slot: int,
	peer: Handoff_Peer,
	binding: Handoff_Binding,
	state: Handoff_Projection,
	last: Handoff_Event,
	history: Handoff_History,
	spawn_before, spawn_after: u64,
	child_wire: wh.Desktop_Frame,
	syncs: [64]Handoff_Sync,
	acks: [16]Handoff_Ack_Event,
	ack_times: [16]u64,
	sync_count, ack_count, reported_syncs, reported_acks: int,
	writing, closing: bool,
	fault: handoff_Physical_Write,
	selection_locked: bool,
	hold_prepare, hold_report, hold_receipt, hold_reserved, hold_start: bool,
	hold_before_start, hold_issue, hold_settle, hold_reload, hold_admitted: bool,
	store_locked, child_exited, report_ready: bool,
	prepared_entered, file_synced: bool,
	ack_progress: Handoff_Ack,
	send_cut: Handoff_Send_Cut,
	child_phase: Handoff_Child,
	reserved, created, started, issued, notice: bool,
	winner: Handoff_Winner,
	child_failure, child_result: Handoff_Failure,
	loss: Handoff_Loss,
	store_image: []u8,
	store_readback: []u8,
	store_image_pin: wh.Desktop_File,
	before: [8192]u8,
	before_size: int,
	saved_pin: link.Pin,
	store_view: Handoff_Store_View,
	store_view_at: u64,
	unwind: bool,
	unwind_syncs, unwind_acks: int,
	unwind_stage: u16,
	error_cut, sample_cut: u16,
	cleanup_errors: u32,
}

@(private = "file")
Handoff_Sync :: struct {
	slot: u8,
	phase: wh.Desktop_Slot_Phase,
	stage: wh.Desktop_Sync_Stage,
	named, saved: wh.Desktop_Slot_Record,
	named_pin, saved_pin: link.Pin,
	probe_pin: link.Pin,
	probe_errno: i64,
	at: u64,
	errno: i64,
}

@(private = "file")
Handoff_Ack_Event :: struct {slot: u8, phase: wh.Desktop_Phase, sent: bool}

@(private = "file")
handoff_activation :: proc(f: ^Handoff_Fixture) {
	service := as.desktop_owner_service(f.owner)
	f.activation_result = service.run(service.data, service.signal)
}

@(private = "file")
handoff_verify :: proc(user: rawptr, admission: app.Desktop_Admission) -> (Reviewed, bool) {
	f := (^Handoff_Fixture)(user)
	target := f.target
	checked: local.Review
	operands: []string
	if admission.choice.mode == .Instance_Reload {
		if len(admission.args) != 14 || admission.args[12] != "--definition" {return {}, false}
		operands = admission.args[13:]
	}
	// The short-lived literal worker is a timing fixture. Re-preview the
	// exact launch and preserve every commitment except the timing grant.
	if admission.key.stamp != f.stamp ||
	   local.preview(target, admission.choice.mode, operands, admission.args, &checked) != "" ||
	   checked.choice != admission.choice || checked != f.review {
		return {}, false
	}
	return {deadline_ms = HANDOFF_DURATION, replacement = {checked.selected.revision, checked.selected.instance}}, true
}

@(private = "file")
handoff_owner :: proc(data: rawptr) -> app.Desktop_Stamp {
	return as.desktop_owner_observe((^Handoff_Fixture)(data).owner)
}

@(private = "file")
handoff_target_view :: proc(data: rawptr, view: ^ins.Key_View) -> ins.Change {
	b := (^app.Desktop_Instance)(data)
	if view.live {
		b.revision = view.row.revision
		b.birth = {view.row.binding.revision, view.row.binding.instance}
		b.digests = {view.selection.digests.revision, view.selection.digests.instance}
		b.selected, b.selection_revision = view.selection.present, view.selection.revision
	}
	return {}
}

@(private = "file")
handoff_refresh :: proc(f: ^Handoff_Fixture) -> bool {
	b := &f.target.binding
	pin := ins.Root_Pin{b.root.device, b.root.inode}
	b.revision = 0
	err := ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &pin, b, handoff_target_view)
	b.root = {pin.device, pin.inode}
	return err == .None && b.revision != 0 && b.root.inode != 0
}

@(private = "file")
handoff_select :: proc(f: ^Handoff_Fixture, plan: int) -> bool {
	d := f.digests[plan]
	b := &f.target.binding
	if b.selected && b.digests == (app.Desktop_Digests{d.revision, d.instance}) {return true}
	argv: [40]string
	digits: [24]u8
	operands := [1]string{f.plans[plan]}
	args := local.command_tail(&f.target, .Instance_Reload, operands[:], &argv, &digits)
	review: local.Review
	alive :: proc(_: rawptr) -> bool {return true}
	return local.preview(f.target, .Instance_Reload, operands[:], args, &review) == "" &&
		review.selected == d && local.reload_desktop(f.target, args, operands[0], &review.choice, nil, alive) == "" &&
		handoff_refresh(f)
}

@(private = "file")
handoff_init_store :: proc(f: ^Handoff_Fixture) -> bool {
	f.target = {home = f.home, root = instance_root(f.home, f.store_buf[:])}
	f.target.binding.identity, _ = app.desktop_text(Handoff_ID)
	f.target.binding.profile, _ = app.desktop_text(string(f.stamp.profile[:f.stamp.profile_n]))
	f.target.binding.scope = .User
	if f.target.root == "" ||
	   os.make_directory(f.target.root, {.Read_User, .Write_User, .Execute_User}) != nil {return false}
	for source, i in HANDOFF_SOURCES {
		f.plans[i] = fmt.bprintf(f.plan_paths[i][:], "%s/plan-%d.json", f.home, i)
		if os.write_entire_file(f.plans[i], source, {.Read_User, .Write_User}) != nil {return false}
		binding, err := ins.admit_source(transmute([]u8)source, "report")
		if err != .None {return false}
		f.digests[i] = {binding.revision, binding.instance}
	}
	out := ins.execute(local.target_of(&f.target), {verb = .Create, identity = Handoff_ID, workflow = "report",
		display_name = "Handoff transport", definition = f.plans[0]})
	defer ins.result_release(&out)
	if out.error != .None || !handoff_refresh(f) || !handoff_select(f, 0) {return false}
	b := &f.target.binding
	pin := ins.Root_Pin{b.root.device, b.root.inode}
	view: Handoff_Store_View
	if ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &pin, &view, handoff_read_store) != .None ||
	   view.next != 1 || view.rows != 0 || !view.selection.present || view.selection.digests != f.digests[0] {
		return false
	}
	f.next_session = view.next
	f.store_view, f.store_view_at = view, wh.now_ms()
	return true
}

@(private = "file")
handoff_open :: proc(f: ^Handoff_Fixture) -> bool {
	f.fault = {run = -1, store = -1, home = -1, candidate = -1, backup = -1, decoy = -1, ends = {-1, -1}}
	f.slot = 0
	base := posix.getenv("TMPDIR")
	suffix :: "/handoff.XXXXXX"
	if base == nil || len(string(base))+len(suffix) >= len(f.home_buf) ||
	   len(string(base)) == 0 || string(base)[0] != '/' {return false}
	f.home = fmt.bprintf(f.home_buf[:], "%s%s", string(base), suffix)
	if posix.mkdtemp(raw_data(f.home_buf[:])) == nil {f.home = ""; return false}
	election: as.Desktop_Election
	f.owner, election = as.desktop_owner_open(f.home, context.allocator)
	if election != .Elected {return false}
	f.stamp = as.desktop_owner_observe(f.owner)
	resources, valid := as.desktop_owner_resources(f.owner)
	if !valid || !as.desktop_stamp_valid(f.stamp) {return false}
	f.resources = resources
	as.desktop_owner_attached(f.owner, true)
	// lifetime: f and its owner live through the activation join in handoff_close.
	f.activation = thread.create_and_start_with_poly_data(f, handoff_activation)
	if f.activation == nil {return false}
	started := wh.now_ms()
	for !as.desktop_child_owner_live(f.home, f.stamp, resources.incarnation) {
		if wh.now_ms()-started >= 3000 {return false}
		wh.desktop_sleep()
	}
	f.table, valid = open(f.home, resources.run_fd, resources.lock_fd, {
		user = f, observe = handoff_owner, verify = handoff_verify, incarnation = resources.incarnation,
	}, context.allocator, {user = f, sync = handoff_sync, ack = handoff_ack})
	if !valid {return false}
	worker_path, worker_pin, worker_hash, worker_err := link.server_worker(f.server)
	image := &f.table.image
	if worker_err != .None || image.dev != worker_pin.device || image.ino != worker_pin.inode ||
	   link.Digest(image.sha) != worker_hash || string(wh.image_cpath(image)) != string(cstring(raw_data(worker_path[:]))) {
		return false
	}
	for i in 0..<wh.DESKTOP_SLOTS {
		slot_recover(f.table, i, true)
		slot := &f.table.slots[i]
		disk, read := wh.desktop_slot_read(f.table.dir, u8(i))
		if slot.failed || slot.last != {} || read != .Valid ||
		   disk != slot.saved || disk.phase != .Idle || disk.generation != 0 {return false}
	}
	if f.sync_count != 4*wh.DESKTOP_SLOTS || f.ack_count != 0 {return false}
	f.table.ready = true
	if f.id.start == .Serial {f.table.offer_serial = HANDOFF_SERIAL_MAX-1}
	f.key = {stamp = f.stamp, section_generation = 1, target = 1, expected_revision = 1}
	f.binding = HANDOFF_PLAN_A
	if !handoff_init_store(f) {return false}
	f.runtime = {owner = f, observe = handoff_owner}
	bind(f.table, &f.runtime)
	if f.id.start != .Init {
		source := app.Source{
			id = Handoff_ID, visible_ms = app.MIN_PERIOD_MS, hidden_ms = app.MIN_PERIOD_MS,
			open = proc(_: app.Env, _: mem.Allocator) -> (rawptr, bool) {return nil, false},
			read = proc(_: rawptr, _: bool, _: ^as.Signal, _: ^app.Draft, _: ^app.Problem) -> app.Read_Status {return {}},
			close = proc(_: rawptr) {},
			desktop_act = proc(_: rawptr, a: app.Action, _: ^as.Signal) -> app.Desktop_Outcome {
				return {key = a.desktop, state = .Refused}
			},
		}
		f.hub, valid = app.hub_create({desktop = &f.runtime}, {source}, context.allocator)
		if !valid {return false}
		if f.id.start == .Independent {f.hub.next_ticket = 6}
	}
	f.fault.home = wh.open_root(f.home)
	f.fault.store = wh.open_root(f.target.root)
	f.fault.run = i32(posix.openat(posix.FD(resources.run_fd), ".", {.CLOEXEC, .DIRECTORY, .NOFOLLOW}))
	f.fault.directory_pin, valid = wh.desktop_dir_pin(f.fault.run)
	given, given_ok := wh.desktop_dir_pin(resources.run_fd)
	f.fault.store_pin, _ = wh.desktop_dir_pin(f.fault.store)
	f.fault.owner_pin, _ = wh.desktop_file_at(f.fault.run, "app.lock", f.table.owner)
	return f.fault.home >= 0 && f.fault.store_pin == (wh.Desktop_File{f.target.binding.root.device, f.target.binding.root.inode}) &&
		valid && given_ok && f.fault.directory_pin == given && f.fault.owner_pin != {} && owner_bound(f.table)
}

@(private = "file")
handoff_arm :: proc(f: ^Handoff_Fixture, name: string) -> bool {
	buf: [posix.PATH_MAX]u8
	return os.write_entire_file(fmt.bprintf(buf[:], "%s/hold-%s", f.home, name), "",
		{.Read_User, .Write_User}) == nil
}

@(private = "file")
handoff_release :: proc(f: ^Handoff_Fixture, name: string, held: ^bool) -> bool {
	if !held^ {return true}
	buf: [posix.PATH_MAX]u8
	if os.remove(fmt.bprintf(buf[:], "%s/hold-%s", f.home, name)) != nil {return false}
	held^ = false
	return true
}

@(private = "file")
handoff_flag :: proc(f: ^Handoff_Fixture, name: string) -> bool {
	buf: [posix.PATH_MAX]u8
	return os.exists(fmt.bprintf(buf[:], "%s/%s", f.home, name))
}

@(private = "file")
handoff_wait_flag :: proc(f: ^Handoff_Fixture, name: string) -> bool {
	start := wh.now_ms()
	for !handoff_flag(f, name) {
		if wh.now_ms()-start >= 3000 || wh.now_ms() >= link.server_deadline(f.server) {return false}
		wh.desktop_sleep()
	}
	return true
}

@(private = "file")
handoff_close :: proc(f: ^Handoff_Fixture) -> u32 {
	errors := f.cleanup_errors
	if f.table != nil {
		f.table.draining = true
		for &slot in f.table.slots {
			if !wh.desktop_channel_close(&slot.channel) {errors += 1}
		}
	}
	if !handoff_release(f, "before-prepare", &f.hold_prepare) {errors += 1}
	if !handoff_release(f, "prepared-received", &f.hold_receipt) {errors += 1}
	if !handoff_release(f, "reserved", &f.hold_reserved) {errors += 1}
	if !handoff_release(f, "start-received", &f.hold_start) {errors += 1}
	if !handoff_release(f, "before-start", &f.hold_before_start) {errors += 1}
	if !handoff_release(f, "issued", &f.hold_issue) {errors += 1}
	if !handoff_release(f, "before-settle", &f.hold_settle) {errors += 1}
	if !handoff_release(f, "before-reload", &f.hold_reload) {errors += 1}
	if !handoff_release(f, "reload-admitted", &f.hold_admitted) {errors += 1}
	if !handoff_release(f, "physical-report", &f.hold_report) {errors += 1}
	if f.table != nil {
		j := f.table
		// Only this companion owns a slot turn or a production reap.
		for &slot, i in j.slots {
			if slot.pid != 0 {
				start := wh.now_ms()
				for slot.pid != 0 && !slot.uncertain && wh.now_ms()-start < 4000 {
					if slot.stop_at == 0 {request_stop(j, &slot)}
					slot_wait(j, i)
					if slot.pid != 0 && !slot.uncertain {wh.desktop_sleep()}
				}
				if slot.pid != 0 {errors += 1}
				if i == f.slot && f.report_ready {
					observed, complete := handoff_finished_report(&f.fault, &slot.record)
					if !complete || !handoff_same_report(observed, f.fault.observed) || slot.last.wait_status != 256 ||
					   !slot.last.reaped || slot.last.orphan_exited {errors += 1}
					if slot.failed {
						saved, last := slot.saved, slot.last
						slot_recover(j, i, false)
						if !slot.last.blocked || slot.last.outcome.state != .Indeterminate ||
						   slot.saved != saved || slot.last != last {errors += 1}
					}
				}
			}
		}
		if f.last.op == .reserve || f.reserved && f.unwind_stage == 5 && f.ack_progress == .None {
			// A control ending at the reservation or the durable pre-send
			// Reserved cut can unwind without granting Start.
			no_start := handoff_named_absent(f.fault.home, "start-received") &&
				handoff_named_absent(f.fault.home, "before-mkdir") &&
				handoff_named_absent(f.fault.home, "issued") &&
				handoff_named_absent(f.fault.store, "run-1")
			if !no_start {errors += 1}
			fmt.eprintfln("handoff Reserved control teardown noStart=%v cleanup=%d", no_start, errors)
		}

		for &pending in j.pending {
			if !pending_clear(&pending, j.allocator) {errors += 1}
		}
		j.hooks = {}
		if !destroy(j) {errors += 1}
		f.table = nil
	}
	if f.hub != nil {
		if app.hub_stop(f.hub) != 0 {errors += 1}
		app.hub_destroy(f.hub)
		f.hub = nil
	}
	if f.owner != nil {
		as.desktop_owner_stop(f.owner)
		if f.activation != nil {
			thread.destroy(f.activation)
			if f.activation_result != "" {errors += 1}
		}
		if !as.desktop_owner_close(f.owner) {errors += 1}
		f.owner = nil
	}
	for fd in ([7]i32{f.fault.run, f.fault.store, f.fault.home, f.fault.backup, f.fault.decoy,
			i32(f.fault.ends[0]), i32(f.fault.ends[1])}) {
		if fd >= 0 && posix.close(posix.FD(fd)) != .OK {errors += 1}
	}
	delete(f.store_image)
	delete(f.store_readback)
	if f.home != "" && os.remove_all(f.home) != nil {errors += 1}
	return errors
}

@(private = "file")
handoff_arguments :: proc(op: Handoff_Op) -> []Handoff_Argument {
	#partial switch op {
	case .init:
		@static options := [?]Handoff_Argument{.physical}
		return options[:]
	case .review, .launch, .spawn:
		@static options := [?]Handoff_Argument{.Catalog, .Concurrent, .Instance, .Reload}
		return options[:]
	case .peer:
		@static options := [?]Handoff_Argument{.AckPending, .Blocked, .Confirmed, .Full, .Prepared, .Settled, .UntargetedBlock}
		return options[:]
	case .frame:
		@static options := [?]Handoff_Argument{.Admitted, .Prepare, .Reserved}
		return options[:]
	case .persist:
		@static options := [?]Handoff_Argument{.broken, .directorySync, .fileSync, .rename, .wrongPredecessor}
		return options[:]
	case .beforeQueue, .queue, .queueFailed:
		@static options := [?]Handoff_Argument{.Prepared_Ack, .Start_Ack}
		return options[:]
	case .flush:
		@static options := [?]Handoff_Argument{.PreparedQueued, .StartQueued}
		return options[:]
	case .receive:
		@static options := [?]Handoff_Argument{.PreparedFlushed, .StartFlushed}
		return options[:]
	case .issue:
		@static options := [?]Handoff_Argument{.bytes, .consent, .exact, .grant, .level, .route, .rows, .stamp}
		return options[:]
	case .finish:
		@static options := [?]Handoff_Argument{.Cancelled, .Completed, .Failed}
		return options[:]
	case .loss:
		@static options := [?]Handoff_Argument{.expiry, .owner, .socket}
		return options[:]
	case .exit:
		@static options := [?]Handoff_Argument{.orphan, .uncertain, .wait}
		return options[:]
	case .reconcile:
		@static options := [?]Handoff_Argument{.absent, .busy, .damaged, .exact, .settled, .wrongBirth, .wrongPin}
		return options[:]
	}
	return nil
}

@(private = "file")
handoff_request :: proc(f: ^Handoff_Fixture, request: link.Request) -> bool {
	f.request = request
	c := link.Cursor{data = request.frame.body}
	f.request_action = link.get_be(&c, u8)
	f.request_op = link.get_be(&c, u16)
	f.current = {}
	if f.request_action != 2 {return link.exact(&c)}
	tags := handoff_tags(Handoff_Op)
	if f.request_op <= 1 || int(f.request_op) > len(tags) {return false}
	out := &f.current
	out.op = tags[f.request_op-1]
	#partial switch out.op {
	case .offerPublish, .offerInvalidate, .offerTake, .offerSuccessor,
	     .offerTakeExact, .offerInvalidateExact, .frame, .receive, .finish, .stop, .launch, .sampleRunningWait:
		out.key = link.get_be(&c, u64)
	}
	if out.op == .offerTakeExact || out.op == .offerInvalidateExact {out.offer_key = link.get_be(&c, u64)}
	if out.op == .review {
		b := &out.review
		b.session = link.get_be(&c, u64)
		b.plan = link.get_be(&c, u64)
		b.instance = link.get_be(&c, u64)
		b.grant = link.get_be(&c, u64)
		b.stamp = link.get_be(&c, u64)
		b.access = link.get_be(&c, u64)
		b.bytes = link.get_be(&c, u64)
		b.route = link.get_be(&c, u64)
		b.level = link.get_be(&c, u64)
		b.consent = link.get_bool(&c)
	}
	#partial switch out.op {
	case .beforeQueue, .exit, .finish, .frame, .issue, .launch, .loss, .peer, .persist, .queue, .receive, .reconcile, .review:
		code := int(link.get_be(&c, u16))
		options := handoff_arguments(out.op)
		if code < 1 || code > len(options) {return false}
		out.arg = options[code-1]
	}
	if !link.exact(&c) {return false}
	physical := f.id.start != .Init
	#partial switch out.op {
	case .offerPublish:
		return !physical && (out.key == 1 || out.key == 2 ||
			out.key == HANDOFF_SERIAL_MAX || out.key == HANDOFF_SERIAL_MAX+1)
	case .offerTake, .offerInvalidate:
		return !physical && (out.key == 1 || out.key == 2 ||
			out.op == .offerTake && out.key == HANDOFF_SERIAL_MAX)
	case .offerSuccessor:
		return physical && (out.key == 1 || out.key == 2)
	case .offerTakeExact, .offerInvalidateExact:
		return physical && (out.offer_key == 1 || out.offer_key == 2) &&
			(out.key == 1 || out.key == 2 || out.key == HANDOFF_SERIAL_MAX ||
			out.op == .offerTakeExact && out.key == 0)
	case .allocateTicket, .enterKey, .childFailure:
		return physical
	case .launch:
		return out.arg <= .Catalog && (out.key == 0 || out.key == 1 ||
			(out.key == 7 if physical else out.key == 2 || out.key == HANDOFF_SERIAL_MAX))
	case .review:
		return out.arg <= .Catalog
	case .frame:
		return out.arg == .Prepare || out.arg == .Reserved || out.arg == .Admitted
	case .beforeQueue, .queue:
		return out.arg == .Prepared_Ack || out.arg == .Start_Ack
	case .persist:
		return out.arg == .fileSync && physical || out.arg == .rename ||
			out.arg == .directorySync || out.arg == .broken || out.arg == .wrongPredecessor
	case .loss:
		return out.arg == .expiry || out.arg == .owner || out.arg == .socket
	}
	return true
}

@(private = "file")
handoff_put_event :: proc(c: ^link.Cursor, e: Handoff_Event) {
	handoff_put_tag(c, e.op)
	code := u16(0)
	if e.has_arg {
		for arg, i in handoff_arguments(e.op) {
			if arg == e.arg {code = u16(i+1); break}
		}
		if code == 0 {c.bad = true; return}
	}
	link.put_be(c, code)
	link.put_be(c, e.key)
	handoff_put_binding(c, e.input)
	handoff_put_tag(c, e.result)
}

@(private = "file")
handoff_named :: proc(f: ^Handoff_Fixture) -> (wh.Desktop_Slot_Record, bool) {
	disk, read := wh.desktop_slot_read(f.fault.run, u8(f.slot))
	return disk, read == .Valid
}

@(private = "file")
handoff_slot_tag :: proc(phase: wh.Desktop_Slot_Phase) -> u16 {
	switch phase {
	case .Invalid: return 0
	case .Idle: return 1
	case .Intent: return 2
	case .Prepared: return 3
	case .Confirmed: return 4
	case .Acknowledged: return 5
	}
	return 0
}

@(private = "file")
handoff_disk :: proc(phase: wh.Desktop_Slot_Phase) -> Handoff_Disk {
	return Handoff_Disk(handoff_slot_tag(phase)-1)
}

@(private = "file")
handoff_status_tag :: proc(value: app.Desktop_State) -> u16 {
	switch value {
	case .None: return 1
	case .Pending: return 2
	case .Busy: return 3
	case .Indeterminate: return 4
	case .Stale: return 5
	case .Refused: return 6
	case .Requested: return 7
	case .Committed: return 8
	case .Completed: return 10
	case .Cancelled: return 11
	case .Failed: return 12
	}
	return 0
}

@(private = "file")
handoff_status :: proc(value: app.Desktop_State) -> Handoff_Status {
	return Handoff_Status(handoff_status_tag(value)-1)
}

@(private = "file")
handoff_wire_phase :: proc(phase: wh.Desktop_Phase) -> u8 {
	switch phase {
	case .Empty: return 0
	case .Intent: return 1
	case .Prepare: return 2
	case .Prepared_Ack: return 3
	case .Reserved: return 4
	case .Start_Ack: return 5
	case .Admitted: return 6
	case .Finished: return 7
	case .Refused: return 8
	}
	return 255
}

@(private = "file")
handoff_stage_tag :: proc(stage: wh.Desktop_Sync_Stage) -> u16 {
	switch stage {
	case .Before_File_Sync: return 1
	case .After_File_Sync: return 2
	case .Before_Directory_Sync: return 3
	case .After_Directory_Sync: return 4
	}
	return 0
}

@(private = "file")
handoff_native_pin :: proc(st: posix.stat_t) -> link.Pin {
	return {u64(u32(st.st_dev)), u64(st.st_ino), u32(st.st_uid), u32(transmute(u16)st.st_mode)}
}

@(private = "file")
handoff_store_probe :: proc(f: ^Handoff_Fixture, observed: ^link.Pin = nil) -> bool {
	opened := posix.openat(posix.FD(f.fault.store), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if opened < 0 {return false}
	fd := i32(opened)
	pin, pinned := wh.desktop_dir_pin(fd)
	st: posix.stat_t
	known := posix.fstat(opened, &st) == .OK
	if observed != nil && known {observed^ = handoff_native_pin(st)}
	result := handoff_physical_flock(fd, 2 | 4)
	err := posix.errno()
	unlocked := result != 0 || handoff_physical_flock(fd, 8) == 0
	closed := posix.close(opened) == .OK
	f.store_locked = result == -1 && err == .EWOULDBLOCK
	return closed && unlocked && known && pinned && pin == f.fault.store_pin && (result == 0 || f.store_locked)
}

@(private = "file")
handoff_put_pin :: proc(c: ^link.Cursor, pin: link.Pin) {
	link.put_be(c, pin.device)
	link.put_be(c, pin.inode)
	link.put_be(c, pin.uid)
	link.put_be(c, pin.mode)
}

// Receipt markers are immutable empty files made by the staged child.
@(private = "file")
handoff_put_marker :: proc(c: ^link.Cursor, dir: i32, name: cstring, until: u64) -> bool {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() != .ENOENT {return false}
		link.put_bool(c, false)
		return true
	}
	pin: link.Pin
	_, valid := handoff_read_exact(dir, name, nil, &pin, until)
	if !valid || pin != handoff_native_pin(st) {return false}
	link.put_bool(c, true)
	handoff_put_pin(c, pin)
	return true
}

@(private = "file")
handoff_cut :: proc(c: ^link.Cursor, id: u16, occurrence: u32, native: i64 = 0) {
	link.put_be(c, id)
	link.put_be(c, occurrence)
	link.put_be(c, u32(1))
	link.put_be(c, u32(1))
	link.put_i64(c, native)
}

@(private = "file")
handoff_put_slot :: proc(c: ^link.Cursor, record: ^wh.Desktop_Slot_Record, pin: link.Pin) {
	raw := (cast(^[size_of(record^)]u8)record)[:]
	hash := link.digest(raw)
	link.put_be(c, handoff_slot_tag(record.phase))
	handoff_put_pin(c, pin)
	link.put_be(c, u32(len(raw)))
	link.put_bytes(c, hash[:])
	link.put_bytes(c, raw)
}

@(private = "file")
handoff_put_store :: proc(c: ^link.Cursor, f: ^Handoff_Fixture) -> bool {
	dir := f.fault.store
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), "instances.img", &st, {.SYMLINK_NOFOLLOW}) != .OK ||
	   st.st_size <= 0 || st.st_size > 64*1024*1024 {return false}
	first, alloc := make([]u8, int(st.st_size))
	if alloc != nil {return false}
	defer delete(first)
	second, alloc2 := make([]u8, len(first))
	if alloc2 != nil {return false}
	defer delete(second)
	pin, reopened: link.Pin
	until := link.server_deadline(f.server)
	_, a := handoff_read_exact(dir, "instances.img", first, &pin, until)
	_, b := handoff_read_exact(dir, "instances.img", second, &reopened, until)
	if !a || !b || pin != reopened || pin != handoff_native_pin(st) || !bytes.equal(first, second) {return false}
	handoff_put_pin(c, pin)
	link.put_be(c, u64(len(first)))
	sum := link.digest(first)
	link.put_bytes(c, sum[:])
	inline := len(first) <= 2048
	link.put_bool(c, inline)
	if inline {link.put_bytes(c, first)}
	return true
}

@(private = "file")
handoff_put_frame :: proc(c: ^link.Cursor, frame: ^wh.Desktop_Frame) {
	tag := handoff_wire_phase(frame.phase)
	if tag == 255 || tag == 0 && frame^ != {} {c.bad = true; return}
	link.put_be(c, tag)
	if tag != 0 {
		link.put_bytes(c, (cast(^[size_of(frame.record)]u8)&frame.record)[:])
	}
}

// The preimage is sampled after request validation, including requests
// received while parked. Only the after image carries new hook occurrences.
@(private = "file")
handoff_put_native :: proc(c: ^link.Cursor, f: ^Handoff_Fixture, named: ^wh.Desktop_Slot_Record, after: bool) -> bool {
	f.sample_cut = 12
	s := &f.table.slots[f.slot]
	r := &s.record
	p := &f.fault
	named_pin: link.Pin
	name: [40]u8
	leaf := wh.desktop_slot_name(u8(f.slot), "record", &name)
	raw: [size_of(named^)]u8
	until := link.server_deadline(f.server)
	_, exact := handoff_read_exact(p.run, leaf, raw[:], &named_pin, until)
	if !exact || !bytes.equal(raw[:], (cast(^[size_of(named^)]u8)named)[:]) {return false}
	f.sample_cut = 11
	prior_lock := f.store_locked
	probe: link.Pin
	start := wh.now_ms()
	known := handoff_store_probe(f, &probe)
	held := f.store_locked
	f.store_locked = prior_lock
	if !known {return false}
	at := wh.now_ms()
	f.sample_cut = 9
	row := f.request.index
	offer := offer_snapshot(f.table, f.stamp)
	published := snapshot(f.table, f.stamp)[f.slot]
	internal_tag, public_tag := handoff_status_tag(s.last.outcome.state), handoff_status_tag(published.outcome.state)
	if internal_tag == 0 || public_tag == 0 {return false}

	link.put_be(c, u32(7))
	handoff_cut(c, 1, row)
	hub_counter := u64(0)
	if f.hub != nil {hub_counter = f.hub.next_ticket}
	for n in ([7]u64{offer.serial, offer.key.target, f.table.offer_serial, f.ticket, hub_counter,
		f.taken.serial, f.taken.key.target}) {link.put_be(c, n)}
	link.put_bytes(c, f.review.choice.grant[:])
	link.put_bytes(c, f.target.binding.digests.revision[:])
	link.put_bytes(c, f.target.binding.digests.instance[:])

	f.sample_cut = 10
	handoff_cut(c, 2, row)
	link.put_be(c, u8(f.slot))
	for n in ([7]u64{u64(r.child), r.child_birth, r.generation, r.ticket, f.spawn_before, f.spawn_after, r.deadline}) {
		link.put_be(c, n)
	}
	link.put_bool(c, r.child > 1)
	if r.child > 1 {link.put_bytes(c, (cast(^[size_of(r^)]u8)r)[:])}

	f.sample_cut = 11
	handoff_cut(c, 3, row, i64(posix.Errno.EWOULDBLOCK) if held else 0)
	link.put_be(c, start)
	link.put_be(c, at)
	handoff_put_pin(c, probe)
	link.put_bool(c, held)
	if !handoff_put_store(c, f) {return false}
	link.put_be(c, f.store_view_at)
	if f.store_view_at != 0 {
		view := &f.store_view
		link.put_be(c, view.next)
		link.put_be(c, u32(view.rows))
		link.put_bool(c, view.selection.present)
		link.put_be(c, view.selection.revision)
		link.put_bytes(c, view.selection.digests.revision[:])
		link.put_bytes(c, view.selection.digests.instance[:])
		link.put_be(c, view.record.session)
		link.put_be(c, u8(1 if view.record.phase == .Starting else 0))
	}
	link.put_bool(c, handoff_named_absent(p.store, "run-1"))

	f.sample_cut = 12
	handoff_cut(c, 4, row)
	handoff_put_slot(c, named, named_pin)
	handoff_put_slot(c, &s.saved, named_pin if named^ == s.saved else f.saved_pin)
	// The writable candidate is separately reopened until rename. Once
	// renamed, its identity is carried by the independently read named file.
	candidate: wh.Desktop_Slot_Record
	candidate_pin: link.Pin
	exists := f.writing && f.prepared_entered && p.temporary[0] != 0 &&
		!handoff_named_absent(p.run, cstring(&p.temporary[0]))
	link.put_bool(c, exists)
	if exists {
		_, complete := handoff_read_exact(p.run, cstring(&p.temporary[0]),
			(cast(^[size_of(candidate)]u8)&candidate)[:], &candidate_pin, until)
		if !complete || candidate != p.next ||
		   (wh.Desktop_File{candidate_pin.device, candidate_pin.inode}) != p.temp_pin {return false}
		handoff_put_slot(c, &candidate, candidate_pin)
	}
	link.put_be(c, u32(f.sync_count))
	from_sync := f.reported_syncs if after else f.sync_count
	link.put_be(c, u32(f.sync_count-from_sync))
	for &cut, i in f.syncs[from_sync:f.sync_count] {
		handoff_cut(c, 4, u32(from_sync+i), cut.errno)
		link.put_be(c, cut.slot)
		link.put_be(c, handoff_slot_tag(cut.phase))
		link.put_be(c, handoff_stage_tag(cut.stage))
		link.put_be(c, cut.at)
		link.put_bool(c, cut.named != {})
		if cut.named != {} {handoff_put_slot(c, &cut.named, cut.named_pin)}
		link.put_bool(c, cut.saved != {})
		if cut.saved != {} {handoff_put_slot(c, &cut.saved, cut.saved_pin)}
		link.put_bool(c, cut.probe_pin != {})
		if cut.probe_pin != {} {
			handoff_put_pin(c, cut.probe_pin)
			link.put_i64(c, cut.probe_errno)
		}
	}
	link.put_i64(c, i64(p.file_errno))
	link.put_i64(c, i64(p.directory_errno))
	link.put_bool(c, p.installed)
	link.put_bool(c, p.restored)

	f.sample_cut = 13
	handoff_cut(c, 5, row)
	link.put_bool(c, s.channel.fd < 0)
	link.put_bool(c, s.channel.sending)
	link.put_be(c, handoff_wire_phase(s.ack))
	link.put_be(c, u32(s.channel.read_at))
	link.put_be(c, u32(s.channel.write_at))
	handoff_put_frame(c, &s.channel.incoming)
	handoff_put_frame(c, &s.channel.outgoing)
	handoff_put_frame(c, &f.child_wire)
	if !handoff_put_marker(c, p.home, "prepared-received", until) ||
	   !handoff_put_marker(c, p.home, "reserved", until) ||
	   !handoff_put_marker(c, p.home, "start-received", until) {return false}
	link.put_be(c, u32(f.ack_count))
	from_ack := f.reported_acks if after else f.ack_count
	link.put_be(c, u32(f.ack_count-from_ack))
	for cut, i in f.acks[from_ack:f.ack_count] {
		handoff_cut(c, 5, u32(from_ack+i))
		link.put_be(c, cut.slot)
		link.put_be(c, handoff_wire_phase(cut.phase))
		link.put_bool(c, cut.sent)
		link.put_be(c, f.ack_times[from_ack+i])
	}

	f.sample_cut = 14
	handoff_cut(c, 6, row)
	link.put_bool(c, f.report_ready)
	link.put_bool(c, f.child_exited)
	link.put_be(c, p.hook_at)
	link.put_be(c, p.lost_at)
	if f.report_ready {
		for n in p.observed.callback {link.put_be(c, n)}
		handoff_put_pin(c, p.observed.result_pin)
		handoff_put_pin(c, p.observed.completion_pin)
		link.put_be(c, p.observed.result_size)
		link.put_bytes(c, p.observed.result[:p.observed.result_size])
		if f.child_exited {
			link.put_i64(c, i64(p.observed.exit_pid))
			link.put_i64(c, i64(p.observed.exit_status))
		}
	}

	f.sample_cut = 15
	handoff_cut(c, 7, row)
	link.put_be(c, internal_tag)
	link.put_be(c, public_tag)
	link.put_bool(c, s.failed)
	link.put_i64(c, i64(s.last.wait_status))
	link.put_be(c, s.stop_at)
	for bit in ([7]bool{s.term_sent, s.kill_sent, s.last.reaped, s.uncertain, published.reaped,
		published.blocked, published.orphan_exited}) {link.put_bool(c, bit)}
	if after && named^ == s.saved {f.saved_pin = named_pin}
	if c.bad {return false}
	f.sample_cut = 0
	return true
}

@(private = "file")
handoff_sample_before :: proc(f: ^Handoff_Fixture) -> bool {
	f.before_size = 0
	if f.request_action == 1 {return true}
	if f.table == nil {return false}
	named, valid := handoff_named(f)
	if !valid {return false}
	c := link.Cursor{data = f.before[:]}
	if !handoff_put_native(&c, f, &named, false) {return false}
	f.before_size = c.offset
	return true
}

@(private = "file")
handoff_project :: proc(f: ^Handoff_Fixture, named: wh.Desktop_Slot_Record) -> Handoff_Projection {
	prior := f.state
	s := &f.table.slots[f.slot]
	visible := snapshot(f.table, f.stamp)[f.slot]
	stamp := as.desktop_owner_observe(f.owner)
	offer := offer_snapshot(f.table, f.stamp)
	p := prior
	p.owner = owner_bound(f.table) && as.desktop_stamp_valid(stamp) && f.loss != .owner
	p.live = stamp == f.stamp && f.loss != .expiry
	p.frozen, p.actual = f.binding, f.binding
	p.reviewed = f.approved
	p.offer, p.serial = offer.serial, f.table.offer_serial
	p.ticket = f.ticket
	if f.peer != .Full || f.table.last_ticket > wh.DESKTOP_SLOTS {p.lastTicket = f.table.last_ticket}
	p.disk, p.durable = handoff_disk(named.phase), handoff_disk(s.saved.phase)
	p.generation = s.saved.generation
	p.nextSession = f.next_session
	p.peer = f.peer
	p.fileSynced = f.file_synced
	p.blocked = visible.blocked
	if f.hub != nil {
		p.physical = true
		p.hubCounter = f.hub.next_ticket
		p.offerKey, p.takenKey, p.takenSerial = offer.key.target, f.taken.key.target, f.taken.serial
		p.childResult, p.childFailure = f.child_result, f.child_failure
		p.loss, p.keyHeld = f.loss, f.store_locked
		// One distinguished worker. Its actual pid/birth remain in the
		// native cut and must agree with the pinned Intent.
		p.pid = u64(s.pid != 0)
		p.birth = u64(s.record.child_birth != 0 && s.pid != 0)
	}
	p.reaped, p.orphan, p.uncertain = visible.reaped, visible.orphan_exited, s.uncertain
	p.reserved, p.mkdir, p.started = f.reserved, f.created, f.started
	p.issued, p.winner = u64(f.issued), f.winner
	if f.table.pending[f.slot].present && f.table.pending[f.slot].admission.ticket == f.ticket {
		p.phase, p.status = .Enqueued, .Pending
	} else if s.pid != 0 {
		p.phase, p.status = .Active, handoff_status(s.last.outcome.state)
		p.child = f.child_phase
		p.ack = f.ack_progress
		p.sendCut = f.send_cut
		p.committed = s.last.outcome.state == .Committed
		p.stop = s.stop_at != 0 || is_stopping(f.table, f.slot) || f.loss != .None
		if f.loss != .None || is_stopping(f.table, f.slot) {p.status = .Requested}
	} else if s.last.outcome.state == .Busy {
		p.phase, p.status = .Rejected, .Busy
	} else if s.last.outcome.state == .Indeterminate && !s.last.reaped {
		p.phase, p.status = .Blocked, .Indeterminate
	} else if s.last.reaped {
		p.phase, p.status = .Exited, handoff_status(s.last.outcome.state)
		p.exited, p.stop = true, true
		if f.hub != nil {p.waited = .Exited}
	}
	mode := f.review.choice.mode
	#partial switch mode {
	case .Instance_Concurrent: p.mode = .Concurrent
	case .Instance_Reload: p.mode = .Reload
	case .Catalog_Run: p.mode = .Catalog
	}
	if f.writing && f.prepared_entered {
		p.pending = .Acknowledged if f.notice else (.Confirmed if f.fault.reserved else .Prepared)
		p.visible = named.phase == f.fault.next.phase && s.saved.phase != f.fault.next.phase
	}
	if !f.writing {
		p.pending, p.visible = .None, s.failed && named.phase != s.saved.phase
	}
	return p
}

@(private = "file")
handoff_reply :: proc(f: ^Handoff_Fixture, event: Handoff_Event) -> bool {
	prior := f.state
	disk, ok := handoff_named(f)
	if !ok {return false}
	actual := handoff_project(f, disk)
	// Event folding is independent of the native callback result and of
	// the slot observer's first-cause classification.
	h := f.history
	if f.hub != nil {
		h.prevFailure, h.prevResult = prior.childFailure, prior.childResult
		if f.request_action != 3 && event.op == .frame && event.result == .Prepared {h.exchange = .Prepare}
		if f.request_action != 3 && event.op == .frame && event.result == .Confirmed {h.exchange = .Reserved}
		if f.request_action != 3 && event.op == .receive && event.result == .Received {h.exchange = .None}
		if f.request_action != 3 && h.expected == .None && (event.op == .loss || event.op == .queueFailed ||
			event.op == .persist && event.arg == .broken) {
			h.expected = .AdmissionInterrupted if h.exchange == .Prepare else .Indeterminate
		}
	}
	buf: [32768]u8
	c := link.Cursor{data = buf[:]}
	link.put_bytes(&c, f.request.frame.hash[:])
	link.put_be(&c, f.request_action)
	link.put_be(&c, f.request_op)
	link.put_be(&c, u8(1))
	link.put_bool(&c, f.request.index != 0)
	if f.request.index != 0 {handoff_put_projection(&c, prior)}
	handoff_put_event(&c, event)
	handoff_put_projection(&c, actual)
	link.put_bool(&c, f.request_action != 3)
	if f.id.schema == .Current {handoff_put_history(&c, h)}
	link.put_bool(&c, f.before_size != 0)
	if f.before_size != 0 {link.put_bytes(&c, f.before[:f.before_size])}
	if !handoff_put_native(&c, f, &disk, true) {return false}
	link.put_be(&c, f.cleanup_errors)
	if c.bad || link.reply(f.server, buf[:c.offset]) != .None {return false}
	f.request_action = 0
	f.state, f.last, f.history = actual, event, h
	f.reported_syncs, f.reported_acks = f.sync_count, f.ack_count
	return true
}

@(private = "file")
handoff_offer_callback :: proc(_: rawptr, _: u64, key: app.Desktop_Key, _: ^as.Signal) -> app.Desktop_Outcome {
	return {key = key, state = .Refused}
}

@(private = "file")
handoff_submit :: proc(f: ^Handoff_Fixture, ad: app.Desktop_Admission) -> app.Desktop_Outcome {
	Commit :: struct {f: ^Handoff_Fixture, ad: app.Desktop_Admission, out: app.Desktop_Outcome}
	commit := Commit{f, ad, {}}
	do_submit :: proc(user: rawptr) -> bool {
		c := (^Commit)(user)
		c.out = c.f.runtime.launch(c.f.runtime.jobs, c.ad, nil)
		return true
	}
	if !as.desktop_owner_select(f.owner, ad.key.stamp, &commit, do_submit) {return {state = .Stale}}
	return commit.out
}

@(private = "file")
handoff_mode :: proc(arg: Handoff_Argument) -> app.Desktop_Mode {
	#partial switch arg {
	case .Instance: return .Instance_Run
	case .Concurrent: return .Instance_Concurrent
	case .Reload: return .Instance_Reload
	case .Catalog: return .Catalog_Run
	case: return .None
	}
}

@(private = "file")
handoff_launch :: proc(f: ^Handoff_Fixture, input: Handoff_Stimulus) -> (Handoff_Result, bool) {
	ad := app.Desktop_Admission{ticket = input.key, key = f.admitted, catalog_config_fd = -1, catalog_store_fd = -1}
	argv: [40]string
	digits: [24]u8
	if f.approved && input.key != 0 && input.key == f.ticket &&
	   handoff_mode(input.arg) == f.review.choice.mode {
		ad.choice = f.review.choice
		operands: []string
		if ad.choice.mode == .Instance_Reload {
			plan := int(f.binding.plan)-1
			operands = f.plans[plan:plan+1]
		}
		ad.args = local.command_tail(&f.target, ad.choice.mode, operands, &argv, &digits)
	}
	out := handoff_submit(f, ad) if ad.choice.preview != {} else f.runtime.launch(f.runtime.jobs, ad, nil)
	if out.state == .Pending {
		p := &f.table.pending[f.slot]
		visible := snapshot(f.table, f.stamp)[f.slot]
		s := &f.table.slots[f.slot]
		if !p.present || p.admission.ticket != ad.ticket || p.admission.key != ad.key ||
		   len(p.admission.args) != len(ad.args) || raw_data(p.admission.args) == raw_data(ad.args) ||
		   !visible.busy || visible.ticket != ad.ticket || visible.pid != 0 ||
		   visible.outcome != out || s.saved.phase != .Idle || s.pid != 0 {return {}, false}
		for arg, i in ad.args {
			if arg != p.admission.args[i] || raw_data(arg) == raw_data(p.admission.args[i]) {return {}, false}
		}
	}
	name, _ := reflect.enum_name_from_value(out.state)
	return reflect.enum_from_name(Handoff_Result, name)
}

@(private = "file")
handoff_spawn :: proc(f: ^Handoff_Fixture) -> (Handoff_Result, bool) {
	j := f.table
	p := &j.pending[f.slot]
	if !p.present {return {}, false}
	ad := p.admission
	choice := ad.choice
	f.hold_report = handoff_arm(f, "physical-report")
	f.hold_prepare = handoff_arm(f, "before-prepare")
	f.hold_receipt = handoff_arm(f, "prepared-received")
	f.hold_reserved = handoff_arm(f, "reserved")
	f.hold_start = handoff_arm(f, "start-received")
	f.hold_before_start = handoff_arm(f, "before-start")
	f.hold_issue = handoff_arm(f, "issued")
	f.hold_settle = handoff_arm(f, "before-settle")
	if !f.hold_report || !f.hold_prepare || !f.hold_receipt || !f.hold_reserved || !f.hold_start ||
	   !f.hold_before_start || !f.hold_issue || !f.hold_settle {return {}, false}
	duration := HANDOFF_DURATION
	if choice.mode == .Instance_Reload {
		f.hold_reload, f.hold_admitted = handoff_arm(f, "before-reload"), handoff_arm(f, "reload-admitted")
		if !f.hold_reload || !f.hold_admitted {return {}, false}
		duration = 2000
	}
	f.spawn_before = wh.now_ms()
	n, a := f.sync_count, f.ack_count
	slot_turn(j, f.slot)
	f.spawn_after = wh.now_ms()
	s := &j.slots[f.slot]
	name, known := reflect.enum_name_from_value(s.last.outcome.state)
	result, mapped := reflect.enum_from_name(Handoff_Result, name)
	if !known || !mapped || j.pending[f.slot].present {return {}, false}
	if result != .Pending {return result, s.pid == 0 && n == f.sync_count && a == f.ack_count}
	r := &s.record
	disk, read := handoff_named(f)
	b := &f.target.binding
	if !read || disk != s.saved || disk.phase != .Intent || s.pid <= 1 ||
	   r.parent != wh.desktop_pid() || r.parent_birth != wh.desktop_birth(r.parent) ||
	   r.child != s.pid || r.child_birth == 0 || r.child_birth != wh.desktop_birth(s.pid) ||
	   r.ticket != f.ticket || disk.generation != r.generation ||
	   r.owner != f.stamp.owner || r.incarnation != f.resources.incarnation || r.image != j.image.sha ||
	   r.preview != choice.preview || r.grant != choice.grant || r.nonce == {} ||
	   r.binding.operation != choice.operation || r.binding.store != f.fault.store_pin ||
	   r.binding.plan_revision != b.digests.revision || r.binding.plan_instance != b.digests.instance ||
	   r.binding.active_count != choice.active_count || r.binding.active != choice.active_sessions ||
	   r.binding.number != choice.next_session || f.spawn_before == 0 || f.spawn_after < f.spawn_before ||
	   f.spawn_after > max(u64)-duration-2000 ||
	   r.deadline < f.spawn_before+duration+2000 ||
	   r.deadline > f.spawn_after+duration+2000 ||
	   f.sync_count != n+4 || f.ack_count != a || !s.channel.sending ||
	   s.channel.outgoing != (wh.Desktop_Frame{r^, .Intent}) {
		return {}, false
	}
	f.child_phase = .Intent
	return result, true
}

@(private = "file")
handoff_enter_key :: proc(f: ^Handoff_Fixture) -> bool {
	s := &f.table.slots[f.slot]
	if s.pid == 0 || s.saved.phase != .Intent || !s.channel.sending || !f.hold_prepare {return false}
	n, a := f.sync_count, f.ack_count
	slot_messages(f.table, f.slot, false)
	return !s.channel.sending && s.channel.fd >= 0 && f.sync_count == n && f.ack_count == a &&
		handoff_wait_flag(f, "before-prepare") && handoff_store_probe(f) && f.store_locked
}

// A requested observation may receive the child's file publication
// notification. It neither waits for the process nor advances the slot.
@(private = "file")
handoff_completion_ready :: proc(dir: i32, until: u64) -> bool {
	if !handoff_named_absent(dir, "completion") {return true}
	queue, err := kqueue.kqueue()
	if err != .NONE || queue < 0 {return false}
	notes := [1]kqueue.KEvent{{ident = uintptr(dir), filter = .VNode, flags = {.Add, .Clear}}}
	notes[0].fflags.vnode = {.Write}
	immediate: posix.timespec
	count, armed := kqueue.kevent(queue, notes[:], nil, &immediate)
	ready := false
	if count == 0 && armed == .NONE {
		for {
			now := wh.now_ms()
			if now == 0 || now >= until {break}
			if !handoff_named_absent(dir, "completion") {ready = true; break}
			left := until-now
			timeout := posix.timespec{tv_sec = posix.time_t(left/1000), tv_nsec = i64(left%1000)*1_000_000}
			events: [1]kqueue.KEvent
			n, event_error := kqueue.kevent(queue, nil, events[:], &timeout)
			if event_error == .EINTR {continue}
			if event_error != .NONE || n != 1 || events[0].filter != .VNode ||
			   events[0].ident != uintptr(dir) || .Error in events[0].flags || .EOF in events[0].flags {break}
		}
	}
	closed := posix.close(queue) == .OK
	return ready && closed
}

@(private = "file")
handoff_parked_report :: proc(f: ^Handoff_Fixture) -> bool {
	p := &f.fault
	if f.notice || f.report_ready {return false}
	r := &f.table.slots[f.slot].record
	until := min(link.server_deadline(f.server), p.hook_at+min(8000, max(u64)-p.hook_at))
	if !handoff_completion_ready(p.home, until) {return false}
	report, exact := handoff_finished_report(p, r)
	if !exact || !handoff_store_probe(f) || f.store_locked {return false}
	p.observed, f.report_ready = report, true
	return true
}

@(private = "file")
handoff_failure_report :: proc(f: ^Handoff_Fixture) -> bool {
	p := &f.fault
	if f.notice {return false}
	r := &f.table.slots[f.slot].record
	until := min(link.server_deadline(f.server), p.hook_at+min(8000, max(u64)-p.hook_at))
	for wh.now_ms() < until {
		state, info, err := handoff_timer_peek(r.child, until)
		switch state {
		case .Uncertain: return false
		case .Running: wh.desktop_sleep()
		case .Exited:
			if err != .NONE || i32(info.si_pid) != r.child ||
			   info.si_code.chld != .EXITED || info.si_status != 1 {return false}
			observed, complete := handoff_finished_report(p, r)
			if !complete || !handoff_store_probe(f) || f.store_locked {return false}
			observed.exit_pid, observed.exit_status = i32(info.si_pid), info.si_status
			p.observed = observed
			f.child_exited, f.report_ready = true, true
			return true
		}
	}
	return false
}

@(private = "file")
handoff_loss :: proc(f: ^Handoff_Fixture, loss: Handoff_Argument) -> bool {
	p := &f.fault
	r := &f.table.slots[f.slot].record
	if f.loss != .None || p.hook_at == 0 || p.hook_at >= r.deadline {return false}
	#partial switch loss {
	case .expiry:
		p.lost_at = r.deadline
		for wh.now_ms() < r.deadline {
			if wh.now_ms() >= link.server_deadline(f.server) {return false}
			wh.desktop_sleep()
		}
		f.loss = .expiry
	case .owner:
		pin, bound := wh.desktop_file_at(p.run, "app.lock", f.table.owner)
		p.lost_at = wh.now_ms()
		if !f.selection_locked || !bound || pin != p.owner_pin || p.lost_at >= r.deadline ||
		   !fs.rename_exclusive(p.run, "app.lock", p.run, ".held-app.lock") {return false}
		p.owner_moved, p.owner_loss = true, true
		moved, intact := wh.desktop_file_at(p.run, ".held-app.lock", f.table.owner)
		if !intact || moved != pin || owner_bound(f.table) || !handoff_named_absent(p.run, "app.lock") {return false}
		probe := posix.openat(posix.FD(p.run), ".held-app.lock", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if probe < 0 {return false}
		held := wh.desktop_lock_held(i32(probe))
		closed := posix.close(probe) == .OK
		if !held || !closed {return false}
		f.loss = .owner
	case: return false
	}
	if f.hub != nil && f.child_failure == .None {
		f.child_failure = .AdmissionInterrupted if f.history.exchange == .Prepare else .Indeterminate
	}
	return handoff_store_probe(f)
}

@(private = "file")
handoff_restore_owner :: proc(f: ^Handoff_Fixture) -> bool {
	p := &f.fault
	if p.owner_moved {
		if !fs.rename_exclusive(p.run, ".held-app.lock", p.run, "app.lock") {return false}
		p.owner_moved = false
	}
	pinned, bound := wh.desktop_file_at(p.run, "app.lock", f.table.owner)
	return bound && pinned == p.owner_pin
}

@(private = "file")
handoff_channel_loss :: proc(f: ^Handoff_Fixture, cause: Handoff_Argument) -> (Handoff_Result, bool) {
	s := &f.table.slots[f.slot]
	if s.pid <= 1 || f.loss != .None || cause == .socket {return {}, false}
	sync.mutex_lock(&f.owner.selection)
	f.selection_locked = true
	defer {
		f.selection_locked = false
		sync.mutex_unlock(&f.owner.selection)
	}
	lost := handoff_loss(f, cause)
	// The owner nonce and its removed name stay unchanged until the
	// production receive path has closed the channel.
	if lost {slot_messages(f.table, f.slot, true)}
	restored := handoff_restore_owner(f)
	if !restored {f.cleanup_errors += 1}
	if !lost || !restored || s.channel.fd != -1 || s.stop_at == 0 ||
	   s.last.outcome.state != .Requested {return {}, false}
	first := f.ack_progress == .PreparedQueued || f.ack_progress == .PreparedFlushed
	f.ack_progress = .None
	return (.PreparedLost if first else .Interrupted), true
}

@(private = "file")
handoff_install_fault :: proc(f: ^Handoff_Fixture, stage: wh.Desktop_Sync_Stage) -> bool {
	p := &f.fault
	switch stage {
	case .Before_File_Sync:
		if !handoff_writer_matches(f, p, p.candidate) || !handoff_physical_backup(p, p.candidate) ||
		   !handoff_writer_matches(f, p, p.backup) ||
		   !handoff_substitute_description(p, p.candidate, i32(p.ends[0])) {return false}
		if !handoff_same_pipe(p.candidate, i32(p.ends[0])) {
			handoff_restore_description(p, p.candidate)
			return false
		}
		p.fault = .Pipe
	case .After_File_Sync:
		name: [40]u8
		leaf := wh.desktop_slot_name(u8(f.slot), "record", &name)
		p.predecessor_moved = fs.rename_exclusive(p.run, leaf, p.run, ".held-predecessor")
		if !p.predecessor_moved {return false}
		pin, same := handoff_check_image(p.run, ".held-predecessor", &p.intent)
		if !same || pin != p.intent_pin || !handoff_named_absent(p.run, leaf) {return false}
		p.fault = .Later
	case .Before_Directory_Sync:
		pin, bound := wh.desktop_dir_pin(f.table.dir)
		if !bound || pin != p.directory_pin || !handoff_physical_backup(p, f.table.dir) ||
		   !handoff_substitute_description(p, f.table.dir, i32(p.ends[0])) {return false}
		if !handoff_same_pipe(f.table.dir, i32(p.ends[0])) {
			handoff_restore_description(p, f.table.dir)
			return false
		}
		p.fault = .Directory
	case .After_Directory_Sync: return false
	}
	handoff_physical_errno()^ = 0
	return true
}

// A void production hook cannot cancel slot_write. Close the channel
// before returning so unwind can never release a queued ack to the child.
@(private = "file")
handoff_stop_parked :: proc(f: ^Handoff_Fixture, stage: u16, reason: string) {
	if f.unwind {return}
	f.unwind = true
	f.unwind_stage = stage
	f.unwind_syncs, f.unwind_acks = f.sync_count, f.ack_count
	if !wh.desktop_channel_close(&f.table.slots[f.slot].channel) {f.cleanup_errors += 1}
	fmt.eprintfln("handoff parked unwind row=%d stage=%d reason=%s", f.request.index, stage, reason)
}

@(private = "file")
handoff_audit_unwind :: proc(f: ^Handoff_Fixture) {
	slot := &f.table.slots[f.slot]
	syncs, acks := f.sync_count-f.unwind_syncs, f.ack_count-f.unwind_acks
	no_grant := !slot.channel.sending && slot.channel.fd < 0 && slot.ack == .Empty &&
		slot.last.outcome.state != .Committed
	if acks > 1 || acks == 1 && f.acks[f.unwind_acks].sent || !no_grant {f.cleanup_errors += 1}
	if f.unwind_stage == 5 {
		if syncs != 0 || acks != 0 {f.cleanup_errors += 1}
	} else {
		// Even when the remaining writer callbacks are explained, Close
		// at a sync hook cannot produce a clean terminal receipt.
		f.cleanup_errors += 1
	}
	named, valid := handoff_named(f)
	if !valid {f.cleanup_errors += 1}
	fmt.eprintfln("handoff unwind stage=%d syncs=%d acks=%d named=%v saved=%v noGrant=%v cleanup=%d",
		f.unwind_stage, syncs, acks, named.phase, slot.saved.phase, no_grant, f.cleanup_errors)
}

@(private = "file")
handoff_park :: proc(f: ^Handoff_Fixture, stage: wh.Desktop_Sync_Stage, completed: Handoff_Event) -> bool {
	if !handoff_reply(f, completed) {return false}
	for {
		req, err := link.next(f.server)
		if err != .None {
			handoff_stop_parked(f, handoff_stage_tag(stage), "read")
			return false
		}
		if req.closing {
			f.closing = true
			handoff_stop_parked(f, handoff_stage_tag(stage), "close")
			return true
		}
		if !handoff_request(f, req) || f.request_action != 2 || !handoff_sample_before(f) {
			handoff_stop_parked(f, handoff_stage_tag(stage), "request")
			return false
		}
		input := f.current
		event := Handoff_Event{op = input.op, input = f.binding, key = f.ticket}
		#partial switch input.op {
		case .loss:
			if !handoff_loss(f, input.arg) {return false}
			event.arg, event.has_arg, event.result = input.arg, true, .Interrupted
		case .childFailure:
			if f.child_result != .None || f.loss == .None || !handoff_parked_report(f) {return false}
			// The child report proves the callback result. Exact exit
			// evidence is separate and belongs to the sole reap.
			f.child_result = handoff_report_class(f)
			event.result = .AdmissionInterrupted if f.child_result == .AdmissionInterrupted else .Indeterminate
		case .persist:
			if input.arg == .broken {
				if f.loss == .None {f.fault.lost_at = wh.now_ms()}
				return handoff_install_fault(f, stage)
			}
			valid := stage == .Before_File_Sync && (input.arg == .fileSync || (f.hub == nil && input.arg == .rename)) ||
				stage == .After_File_Sync && input.arg == .rename ||
				stage == .Before_Directory_Sync && input.arg == .directorySync
			return valid
		case:
			f.error_cut = 8
			return false
		}
		if !handoff_reply(f, event) {return false}
	}
}

@(private = "file")
handoff_sync :: proc(user: rawptr, slot: u8, phase: wh.Desktop_Slot_Phase, stage: wh.Desktop_Sync_Stage) {
	f := (^Handoff_Fixture)(user)
	p := &f.fault
	file_errno := handoff_physical_errno()^
	// Sample errno before any other operation and restore the writer's
	// description before workerhost can recheck or close it.
	if p.installed && !p.restored {
		if stage == .After_File_Sync && p.fault == .Pipe {
			p.file_errno = file_errno
			handoff_restore_description(p, p.candidate)
		}
		if stage == .After_Directory_Sync && p.fault == .Directory {
			p.directory_errno = file_errno
			handoff_restore_description(p, f.table.dir)
			pin, bound := wh.desktop_dir_pin(f.table.dir)
			if !bound || pin != p.directory_pin ||
			   posix.fcntl(posix.FD(f.table.dir), .GETFD) != p.flags {f.error_cut = 4}
		}
	}
	if f.sync_count == len(f.syncs) || slot >= wh.DESKTOP_SLOTS {f.error_cut = 4; return}
	disk, status := wh.desktop_slot_read(f.table.dir, slot)
	observed_errno := i64(0)
	if stage == .After_File_Sync && p.installed && p.fault == .Pipe {observed_errno = i64(file_errno)}
	if stage == .After_Directory_Sync && p.installed && p.fault == .Directory {observed_errno = i64(file_errno)}
	cut := &f.syncs[f.sync_count]
	cut^ = {slot = slot, phase = phase, stage = stage, named = disk,
		saved = f.table.slots[slot].saved, at = wh.now_ms(), errno = observed_errno}
	f.sync_count += 1
	if status == .Valid {
		name: [40]u8
		leaf := wh.desktop_slot_name(slot, "record", &name)
		raw: [size_of(disk)]u8
		_, valid := handoff_read_exact(f.table.dir, leaf, raw[:], &cut.named_pin, link.server_deadline(f.server))
		if !valid || !bytes.equal(raw[:], (cast(^[size_of(disk)]u8)&disk)[:]) {f.error_cut = 4; return}
	} else if status != .Missing {f.error_cut = 4; return}
	if cut.saved != {} {
		cut.saved_pin = cut.named_pin if cut.saved == cut.named else f.saved_pin
	}
	if p.store >= 0 {
		old_lock := f.store_locked
		known := handoff_store_probe(f, &cut.probe_pin)
		cut.probe_errno = i64(posix.Errno.EWOULDBLOCK) if f.store_locked else 0
		f.store_locked = old_lock
		if !known {f.error_cut = 4; return}
	}
	if !f.writing || f.error_cut != 0 || f.closing {return}
	if int(slot) != f.slot || phase != p.next.phase {f.error_cut = 4; return}
	event := Handoff_Event{op = f.current.op, arg = f.current.arg, has_arg = true,
		key = f.ticket, input = f.binding, result = .Acknowledged if f.notice else (.Confirmed if p.reserved else .Prepared)}
	#partial switch stage {
	case .Before_File_Sync:
		p.hook_at = wh.now_ms()
		r := &f.table.slots[f.slot].record
		if p.hook_at == 0 || p.hook_at >= r.deadline || !handoff_find_temporary(p) {
			f.error_cut = 4
			return
		}
		pin, complete := handoff_check_image(p.run, cstring(&p.temporary[0]), &p.next)
		p.temp_pin = pin
		if !complete || !handoff_writer_matches(f, p, p.candidate) {f.error_cut = 4; return}
		f.prepared_entered = true
		f.file_synced = false
		if !handoff_park(f, stage, event) {
			handoff_stop_parked(f, handoff_stage_tag(stage), "operation")
			if f.error_cut == 0 {f.error_cut = 4}
			return
		}
		handoff_physical_errno()^ = 0
	case .After_File_Sync:
		if p.fault == .Pipe {
			pin, complete := handoff_check_image(p.run, cstring(&p.temporary[0]), &p.next)
			if p.file_errno != p.pipe_error || !p.restored || !complete || pin != p.temp_pin ||
			   !handoff_writer_matches(f, p, p.candidate) {f.error_cut = 4}
			return
		}
		if f.current.arg == .fileSync {
			if file_errno != 0 {f.error_cut = 4; return}
			f.file_synced = true
			if !handoff_park(f, stage, event) {
				handoff_stop_parked(f, handoff_stage_tag(stage), "operation")
				if f.error_cut == 0 {f.error_cut = 4}
			}
		}
	case .Before_Directory_Sync:
		if f.current.arg != .rename || disk != p.next || !handoff_park(f, stage, event) {
			handoff_stop_parked(f, handoff_stage_tag(stage), "operation")
			if f.error_cut == 0 {f.error_cut = 4}
		}
	}
}

@(private = "file")
handoff_ack :: proc(user: rawptr, slot: u8, phase: wh.Desktop_Phase, sent: bool) {
	f := (^Handoff_Fixture)(user)
	if f.ack_count == len(f.acks) {f.error_cut = 5; return}
	f.acks[f.ack_count] = {slot, phase, sent}
	f.ack_times[f.ack_count] = wh.now_ms()
	f.ack_count += 1
	if !sent && f.writing && (f.closing || f.error_cut != 0) {
		handoff_stop_parked(f, 5, "ack-veto")
		return
	}
	if sent || !f.writing || f.error_cut != 0 || f.closing || f.loss != .None || is_stopping(f.table, f.slot) {return}
	if f.current.op != .persist || f.current.arg != .directorySync ||
	   int(slot) != f.slot || f.table.slots[slot].saved != f.fault.next {
		handoff_stop_parked(f, 5, "ack-preimage")
		f.error_cut = 5
		return
	}
	reserved := phase == .Start_Ack
	ack := Handoff_Argument.Start_Ack if reserved else Handoff_Argument.Prepared_Ack
	// slot_write has published the saved predecessor. The production call
	// has not passed its final send checks or queued an ack at this hook.
	f.writing = false
	observed := handoff_reply(f, {op = .persist, arg = .directorySync, has_arg = true,
		key = f.ticket, input = f.binding, result = .Confirmed if reserved else .Prepared})
	if !observed || !handoff_next_step(f) {handoff_stop_parked(f, 5, "next"); f.error_cut = 5; return}
	if f.closing {return}
	if f.hub != nil && f.current.op == .beforeQueue {
		if f.current.arg != ack {handoff_stop_parked(f, 5, "ack-kind"); f.error_cut = 5; return}
		f.send_cut = .Start_Ack if reserved else .Prepared_Ack
		if !handoff_reply(f, {op = .beforeQueue, arg = ack, has_arg = true,
			key = f.ticket, input = f.binding, result = .Observed}) ||
		   !handoff_next_step(f) {handoff_stop_parked(f, 5, "next"); f.error_cut = 5; return}
	}
	if f.closing {return}
	if f.current.op == .loss {
		if !handoff_loss(f, f.current.arg) {handoff_stop_parked(f, 5, "loss"); f.error_cut = 5}
		return
	}
	if f.current.op != .queue || f.current.arg != ack ||
	   f.hub != nil && f.send_cut == .None {
		handoff_stop_parked(f, 5, "operation")
		f.error_cut = 5
	}
}

@(private = "file")
handoff_next_step :: proc(f: ^Handoff_Fixture) -> bool {
	req, err := link.next(f.server)
	if err != .None {return false}
	if req.closing {
		f.closing = true
		handoff_stop_parked(f, 5, "close")
		return true
	}
	return handoff_request(f, req) && f.request_action == 2 && handoff_sample_before(f)
}

@(private = "file")
Handoff_Store_View :: struct {
	next: u64,
	rows: int,
	selection: x.Selection,
	record: x.Record,
}

@(private = "file")
handoff_read_store :: proc(user: rawptr, view: ^ins.Key_View) -> ins.Change {
	out := (^Handoff_Store_View)(user)
	out^ = {next = view.next, rows = len(view.history), selection = view.selection}
	if len(view.history) == 1 {out.record = view.history[0].record}
	return {}
}

@(private = "file")
handoff_store_unchanged :: proc(f: ^Handoff_Fixture) -> bool {
	p := &f.fault
	pin, stable := handoff_read_exact(p.store, "instances.img", f.store_readback)
	if !stable || pin != f.store_image_pin || !bytes.equal(f.store_image, f.store_readback) ||
	   !handoff_store_probe(f) || f.store_locked || !handoff_named_absent(p.store, "run-1") ||
	   handoff_flag(f, "prepared-received") != p.reserved || handoff_flag(f, "before-mkdir") ||
	   handoff_flag(f, "before-start") || handoff_flag(f, "issued") {return false}
	b := &f.target.binding
	root := ins.Root_Pin{b.root.device, b.root.inode}
	view: Handoff_Store_View
	return ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &root, &view, handoff_read_store) == .None &&
		view.next == (2 if p.reserved else 1) && view.rows == int(p.reserved) && view.selection.present == b.selected &&
		view.selection.revision == b.selection_revision &&
		view.selection.digests == (x.Digests{b.digests.revision, b.digests.instance})
}

@(private = "file")
handoff_prepare_fault :: proc(f: ^Handoff_Fixture) -> bool {
	p := &f.fault
	for &fd in p.ends {
		if fd >= 0 {
			closed := posix.close(fd)
			fd = -1
			if closed != .OK {return false}
		}
	}
	if p.decoy >= 0 {
		closed := posix.close(posix.FD(p.decoy))
		p.decoy = -1
		if closed != .OK {return false}
	}
	s := &f.table.slots[f.slot]
	p.intent = s.saved
	p.next = wh.desktop_slot_record(s.record, .Acknowledged if f.notice else (.Confirmed if p.reserved else .Prepared))
	p.next.checksum = link.digest((cast(^[size_of(p.next)]u8)&p.next)[:offset_of(wh.Desktop_Slot_Record, checksum)])
	name: [40]u8
	leaf := wh.desktop_slot_name(u8(f.slot), "record", &name)
	exact: bool
	p.intent_pin, exact = handoff_check_image(p.run, leaf, &p.intent)
	if !exact || !handoff_dir_names(p.run, &p.names) || posix.pipe(&p.ends) != .OK {return false}
	for fd in p.ends {
		if posix.fcntl(fd, .SETFD, i32(1)) != 0 {return false}
	}
	p.decoy = i32(posix.openat(posix.FD(p.run), leaf, {.WRONLY, .NOFOLLOW, .CLOEXEC}))
	if p.decoy < 0 {return false}
	pin, bound := wh.desktop_file_at(p.run, leaf, p.decoy)
	if !bound || pin != p.intent_pin || handoff_physical_fsync(p.decoy) != 0 {return false}
	rc := handoff_physical_fsync(i32(p.ends[0]))
	p.pipe_error = handoff_physical_errno()^
	if rc != -1 || p.pipe_error != i32(posix.Errno.EINVAL) {return false}
	fd := posix.openat(posix.FD(p.run), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	p.candidate = i32(fd)
	return posix.close(fd) == .OK && fd > 2
}

@(private = "file")
handoff_frame_ready :: proc(f: ^Handoff_Fixture, phase: wh.Desktop_Phase) -> bool {
	s := &f.table.slots[f.slot]
	if s.channel.fd < 0 {return false}
	wait := posix.pollfd{fd = posix.FD(s.channel.fd), events = {.IN}}
	start := wh.now_ms()
	for wh.now_ms()-start < 3000 && wh.now_ms() < link.server_deadline(f.server) {
		got := posix.poll(&wait, 1, 5)
		if got < 0 && posix.errno() != .EINTR {return false}
		if got <= 0 {continue}
		if .IN not_in wait.revents {return false}
		// Observe the complete immutable frame without consuming a byte.
		// slot_messages remains the only reader that advances the channel.
		raw: [size_of(wh.Desktop_Frame)+1]u8
		n := posix.recv(wait.fd, raw_data(raw[:]), len(raw), {.PEEK})
		if n < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN {continue}
			return false
		}
		if n == 0 || n > size_of(wh.Desktop_Frame) {return false}
		if n == size_of(wh.Desktop_Frame) {
			frame: wh.Desktop_Frame
			copy((cast(^[size_of(frame)]u8)&frame)[:], raw[:n])
			if frame.phase != phase || frame.record != s.record {return false}
			f.child_wire = frame
			return true
		}
		wh.desktop_sleep()
	}
	return false
}

@(private = "file")
handoff_frame :: proc(f: ^Handoff_Fixture, input: Handoff_Stimulus) -> bool {
	reserved := input.arg == .Reserved
	notice := input.arg == .Admitted
	if input.key != f.ticket || f.ticket == 0 || f.loss != .None ||
	   !(input.arg == .Prepare && f.child_phase == .Intent || reserved && f.child_phase == .Reserved ||
	     notice && f.review.choice.mode == .Instance_Reload && f.child_phase == .Intent) {
		return false
	}
	f.notice = notice
	if notice {
		j := f.table
		s := &j.slots[f.slot]
		if !s.channel.sending || s.saved.phase != .Intent || !f.hold_reload {return false}
		slot_messages(j, f.slot, false)
		if s.channel.sending || s.channel.fd < 0 || !handoff_wait_flag(f, "before-reload") ||
		   !handoff_release(f, "before-reload", &f.hold_reload) || !handoff_wait_flag(f, "reload-admitted") {
			return false
		}
		b := &f.target.binding
		pin := ins.Root_Pin{b.root.device, b.root.inode}
		view: Handoff_Store_View
		if ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &pin, &view, handoff_read_store) != .None ||
		   view.next != 1 || view.rows != 0 || view.selection.digests != f.review.selected ||
		   !handoff_named_absent(f.fault.store, "run-1") {return false}
	} else if reserved {
		if f.store_locked || !f.hold_reserved {return false}
	} else if !f.store_locked && (f.hub != nil || !handoff_enter_key(f)) {return false}
	sync.mutex_lock(&f.owner.selection)
	f.selection_locked = true
	defer {
		f.selection_locked = false
		sync.mutex_unlock(&f.owner.selection)
	}
	f.prepared_entered = false
	delete(f.store_image)
	delete(f.store_readback)
	f.store_image, f.store_readback = nil, nil
	path: [posix.PATH_MAX]u8
	read_error: os.Error
	f.store_image, read_error = os.read_entire_file(fmt.bprintf(path[:], "%s/instances.img", f.target.root), context.allocator)
	if read_error != nil || len(f.store_image) == 0 {return false}
	allocation: mem.Allocator_Error
	f.store_readback, allocation = make([]u8, len(f.store_image))
	if allocation != nil {return false}
	p := &f.fault
	exact: bool
	f.store_image_pin, exact = handoff_read_exact(p.store, "instances.img", f.store_readback)
	p.reserved = reserved
	if !exact || !bytes.equal(f.store_image, f.store_readback) ||
	   !(notice || (handoff_release(f, "reserved", &f.hold_reserved) if reserved else
	     handoff_release(f, "before-prepare", &f.hold_prepare))) ||
	   !handoff_frame_ready(f, .Admitted if notice else (.Reserved if reserved else .Prepare)) || !handoff_prepare_fault(f) {return false}
	s := &f.table.slots[f.slot]
	n, a := f.sync_count, f.ack_count
	published := snapshot(f.table, f.stamp)[f.slot]
	f.writing = true
	slot_messages(f.table, f.slot, is_stopping(f.table, f.slot))
	f.writing = false
	if f.unwind {handoff_audit_unwind(f)}

	// Restore pathname faults even when the nested request or writer failed.
	name: [40]u8
	leaf := wh.desktop_slot_name(u8(f.slot), "record", &name)
	if p.predecessor_moved && !fs.rename_exclusive(p.run, ".held-predecessor", p.run, leaf) {f.cleanup_errors += 1}
	owner_lost := p.owner_moved
	if !handoff_restore_owner(f) {f.cleanup_errors += 1}
	if p.installed && !p.restored {
		// Ownership of the substituted number is unknown after the callback.
		// Do not restore over a potentially reused descriptor.
		f.cleanup_errors += 1
	}
	if f.closing {return true}
	if f.error_cut != 0 || f.cleanup_errors != 0 || !f.prepared_entered {return false}

	broken := f.current.arg == .broken
	if broken {
		if !s.failed || s.stop_at == 0 || s.channel.fd != -1 || s.ack != .Empty ||
		   s.channel.sending || snapshot(f.table, f.stamp)[f.slot] != published ||
		   s.last.outcome.state != .Requested || f.ack_count != a || s.saved != p.intent {return false}
		if p.fault == .Directory {
			pin, visible := handoff_check_image(p.run, leaf, &p.next)
			if !visible || pin != p.temp_pin || p.directory_errno != p.pipe_error || f.sync_count != n+4 {return false}
		} else {
			retained, valid := handoff_check_image(p.run, cstring(&p.temporary[0]), &p.next)
			prior, intact := handoff_check_image(p.run, leaf, &p.intent)
			if !valid || retained != p.temp_pin || !intact || prior != p.intent_pin || f.sync_count != n+2 {return false}
		}
		if f.hub != nil && f.child_failure == .None {
		f.child_failure = .AdmissionInterrupted if f.history.exchange == .Prepare else .Indeterminate
	}
	} else {
		pin, visible := handoff_check_image(p.run, leaf, &p.next)
		phase := wh.Desktop_Phase.Start_Ack if reserved else .Prepared_Ack
		if !visible || pin != p.temp_pin || s.saved != p.next || s.failed || f.sync_count != n+4 {return false}
		if notice {
			if f.ack_count != a || s.ack != .Empty || s.channel.sending ||
			   s.last.outcome.state != .Committed {return false}
		} else if f.ack_count != a+1 || f.acks[a] != (Handoff_Ack_Event{u8(f.slot), phase, false}) {return false}
		if f.current.op == .queue {
			if !s.channel.sending || s.ack != phase ||
			   s.channel.outgoing != (wh.Desktop_Frame{s.record, phase}) {return false}
			f.ack_progress = .StartQueued if reserved else .PreparedQueued
			f.send_cut = .None
			return handoff_reply(f, {op = .queue, arg = f.current.arg, has_arg = true,
				key = f.ticket, input = f.binding, result = .Queued})
		}
		if f.loss != .None && (s.channel.fd >= 0 || s.ack != .Empty || s.channel.sending ||
		   s.last.outcome.state != .Requested) {return false}
	}
	if !handoff_store_probe(f) {return false}
	if f.report_ready {
		again, valid := handoff_finished_report(p, &s.record)
		if !valid || !handoff_same_report(again, p.observed) || !handoff_store_unchanged(f) {return false}
	}
	if owner_lost && f.loss != .owner {return false}
	if f.current.op == .loss && !broken {
		return handoff_reply(f, {op = .loss, arg = f.current.arg, has_arg = true,
			key = f.ticket, input = f.binding, result = .Interrupted})
	}
	event := Handoff_Event{op = .persist, arg = f.current.arg, has_arg = true,
		key = f.ticket, input = f.binding, result = .Acknowledged if f.notice else (.Confirmed if p.reserved else .Prepared)}
	if broken {
		event.result = .Requested if f.hub != nil else (.Indeterminate if reserved || notice else .AdmissionInterrupted)
	}
	return handoff_reply(f, event)
}

@(private = "file")
handoff_run_dir :: proc(f: ^Handoff_Fixture, out: []u8) -> string {
	return fmt.bprintf(out, "%s/run-%d", f.target.root, f.review.choice.next_session)
}

@(private = "file")
handoff_run_phase :: proc(f: ^Handoff_Fixture, phase: x.Phase) -> bool {
	b := &f.target.binding
	pin := ins.Root_Pin{b.root.device, b.root.inode}
	view: Handoff_Store_View
	return ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &pin, &view, handoff_read_store) == .None &&
		view.rows == 1 && view.next == f.next_session && view.record.session == f.review.choice.next_session &&
		view.record.selected == f.review.selected && view.record.phase == phase
}

@(private = "file")
handoff_terminal :: proc(f: ^Handoff_Fixture) -> rh.Pinned_Terminal {
	b := &f.target.binding
	buf: [posix.PATH_MAX]u8
	return rh.pinned_terminal(handoff_run_dir(f, buf[:]), f.review.choice.next_session,
		b.digests.revision, b.digests.instance, {b.root.device, b.root.inode})
}

@(private = "file")
handoff_wait_exit :: proc(f: ^Handoff_Fixture) -> bool {
	s := &f.table.slots[f.slot]
	if s.pid <= 1 {return false}
	start := wh.now_ms()
	until := min(start+4000, link.server_deadline(f.server))
	for wh.now_ms() < until {
		state, info, err := handoff_timer_peek(s.pid, until)
		switch state {
		case .Uncertain: return false
		case .Running: wh.desktop_sleep()
		case .Exited:
			if err != .NONE || i32(info.si_pid) != s.pid || info.si_code.chld != .EXITED ||
			   info.si_status != (1 if f.report_ready else 0) {return false}
			slot_wait(f.table, f.slot)
			return s.pid == 0 && s.last.reaped && !s.last.orphan_exited &&
				s.last.wait_status == (256 if f.report_ready else 0)
		}
	}
	return false
}

@(private = "file")
handoff_apply :: proc(f: ^Handoff_Fixture) -> bool {
	if f.request_action == 1 {
		if !handoff_open(f) {f.error_cut = 1; return false}
		event := Handoff_Event{op = .init, input = HANDOFF_PLAN_A, result = .Idle,
			key = f.table.offer_serial, arg = .physical, has_arg = f.hub != nil}
		return handoff_reply(f, event)
	}
	if f.table == nil {return false}
	if f.request_action == 3 {
		if f.state.phase != .Rejected && f.state.phase != .Blocked && f.state.phase != .Retired {return false}
		return handoff_reply(f, f.last)
	}
	input := f.current
	event := Handoff_Event{op = input.op, key = input.key, input = HANDOFF_PLAN_A}
	j := f.table
	#partial switch input.op {
	case .offerPublish, .offerSuccessor:
		key := f.key
		if input.op == .offerSuccessor {key.target = input.key}
		_, published := offer_publish(j, {{key = key, mode = .Instance_Run, source = Handoff_ID,
			target = f.target.binding.identity}, nil, handoff_offer_callback})
		event.result = .Published if published else .Refused
	case .offerTake, .offerTakeExact:
		key := f.key
		if input.op == .offerTakeExact {key.target, event.input.stamp = input.offer_key, input.offer_key}
		offer, taken := offer_take(j, input.key, key)
		if taken {
			f.taken = offer.view
			if f.hub == nil {f.ticket, f.admitted = offer.view.serial, offer.view.key}
		}
		event.result = .Taken if taken else .Refused
	case .offerInvalidate, .offerInvalidateExact:
		key := f.key
		if input.op == .offerInvalidateExact {key.target, event.input.stamp = input.offer_key, input.offer_key}
		before := offer_snapshot(j, f.stamp)
		offer_invalidate(j, input.key, key)
		event.result = .Stale if offer_snapshot(j, f.stamp) == before else .Invalidated
	case .allocateTicket:
		if f.hub == nil || f.taken.serial == 0 || f.ticket != 0 || f.taken.key.stamp != f.stamp {return false}
		ticket, posted := app.hub_post_desktop(f.hub, 0, f.taken.key)
		if !posted {return false}
		action, begun := app.hub_begin_action(f.hub)
		if !begun {return false}
		app.hub_finish_action(f.hub, action, app.CODE_STOPPED)
		if action.ticket != ticket || action.desktop != f.taken.key {return false}
		f.ticket, f.admitted = ticket, action.desktop
		event.key, event.result = action.desktop.target, .Allocated
	case .peer:
		if input.arg != .Full || f.id.start != .Independent || f.peer != .None ||
		   f.hub == nil || f.hub.next_ticket < wh.DESKTOP_SLOTS || f.state.phase != .Idle {return false}
		args: [40]string
		digits: [24]u8
		tail := local.command_tail(&f.target, .Instance_Run, nil, &args, &digits)
		warm: local.Review
		if local.preview(f.target, .Instance_Run, nil, tail, &warm) != "" {return false}
		for i in 0..<wh.DESKTOP_SLOTS {
			ticket := u64(i)+1
			outcome := handoff_submit(f, {ticket = ticket, key = f.key, choice = warm.choice, args = tail,
				catalog_config_fd = -1, catalog_store_fd = -1})
			if outcome.state != .Pending {return false}
		}
		for view, i in snapshot(j, f.stamp) {
			if !view.busy || view.ticket != u64(i)+1 || view.pid != 0 {return false}
		}
		f.peer = .Full
		event = {input.op, .Full, true, 2, HANDOFF_PLAN_B, .Full}
	case .review:
		if f.ticket == 0 || input.arg > .Reload {return false}
		binding := input.review
		binding.consent = true
		if binding != HANDOFF_PLAN_A && binding != HANDOFF_PLAN_B {return false}
		plan := int(binding.plan)-1
		mode := handoff_mode(input.arg)
		operands: []string
		if mode == .Instance_Reload {
			operands = f.plans[plan:plan+1]
		} else if !handoff_select(f, plan) {return false}
		argv: [40]string
		digits: [24]u8
		args := local.command_tail(&f.target, mode, operands, &argv, &digits)
		if local.preview(f.target, mode, operands, args, &f.review) != "" ||
		   f.review.selected != f.digests[plan] || f.review.choice.instance != f.target.binding ||
		   f.review.choice.operation != local.argv_digest(args) || f.review.count != 0 ||
		   f.review.choice.preview == {} || f.review.choice.grant == {} ||
		   f.review.choice.next_session != (0 if mode == .Instance_Reload else 1) || f.review.choice.active_count != 0 ||
		   f.review.choice.active_sessions != {} {return false}
		b := &f.target.binding
		pin := ins.Root_Pin{b.root.device, b.root.inode}
		if ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &pin, &f.store_view, handoff_read_store) != .None ||
		   f.store_view.selection.digests != (x.Digests{b.digests.revision, b.digests.instance}) {return false}
		f.store_view_at = wh.now_ms()
		f.binding = HANDOFF_PLAN_A if f.review.selected == f.digests[0] else HANDOFF_PLAN_B
		f.binding.stamp = f.stamp.selection_generation
		if mode != .Instance_Reload {f.binding.session = f.review.choice.next_session}
		f.binding.consent, f.approved = input.review.consent, input.review.consent
		event = {input.op, input.arg, true, f.ticket, f.binding, .Affirmative if f.approved else .Refused}
	case .launch:
		result, ok := handoff_launch(f, input)
		if !ok {return false}
		event = {input.op, input.arg, true, input.key, f.binding, result}
	case .spawn:
		result, ok := handoff_spawn(f)
		if !ok {return false}
		arg := Handoff_Argument.Reload if f.review.choice.mode == .Instance_Reload else
			(.Concurrent if f.review.choice.mode == .Instance_Concurrent else .Instance)
		event = {input.op, arg, true, f.ticket, f.binding, result}
	case .enterKey:
		if !handoff_enter_key(f) {return false}
		event.key, event.input, event.result = f.ticket, f.binding, .Locked
	case .frame:
		f.error_cut = 0
		return handoff_frame(f, input)
	case .flush:
		s := &j.slots[f.slot]
		phase := s.ack
		if !s.channel.sending || !(phase == .Prepared_Ack || phase == .Start_Ack) {return false}
		n := f.ack_count
		slot_messages(j, f.slot, false)
		if s.channel.sending || s.ack != .Empty || f.ack_count != n+1 ||
		   f.acks[n] != (Handoff_Ack_Event{u8(f.slot), phase, true}) {return false}
		show(j, f.slot)
		first := phase == .Prepared_Ack
		f.ack_progress = .PreparedFlushed if first else .StartFlushed
		event = {input.op, .PreparedQueued if first else .StartQueued, true, f.ticket, f.binding, .Flushed}
	case .receive:
		first := f.ack_progress == .PreparedFlushed
		if !first && f.ack_progress != .StartFlushed || input.key != f.ticket ||
		   input.arg != (.PreparedFlushed if first else .StartFlushed) {return false}
		if !handoff_wait_flag(f, "prepared-received" if first else "start-received") ||
		   !handoff_store_probe(f) || f.store_locked != first {return false}
		f.ack_progress = .None
		f.child_phase = .PreparedReceived if first else .StartReceived
		event = {input.op, input.arg, true, input.key, f.binding, .Received}
	case .reserve:
		if f.child_phase != .PreparedReceived ||
		   !handoff_release(f, "prepared-received", &f.hold_receipt) ||
		   !handoff_wait_flag(f, "reserved") || !handoff_store_probe(f) || f.store_locked {return false}
		b := &f.target.binding
		pin := ins.Root_Pin{b.root.device, b.root.inode}
		view: Handoff_Store_View
		if ins.execution_transact(local.target_of(&f.target), Handoff_ID, false, &pin, &view, handoff_read_store) != .None ||
		   view.next != 2 || view.rows != 1 || handoff_flag(f, "before-mkdir") ||
		   !handoff_named_absent(f.fault.store, "run-1") {return false}
		if !view.selection.present || view.selection.digests != f.review.selected ||
		   view.record.session != 1 || view.record.phase != .Starting {return false}
		f.store_view, f.store_view_at = view, wh.now_ms()
		f.reserved = true
		f.next_session = view.next
		f.child_phase = .Reserved
		event = {op = input.op, key = f.ticket, input = f.binding, result = .Reserve}
	case .loss:
		result, lost := handoff_channel_loss(f, input.arg)
		if !lost {return false}
		event = {input.op, input.arg, true, f.ticket, f.binding, result}
	case .childFailure:
		if f.child_result != .None || f.child_failure == .None {return false}
		if f.fault.lost_at == 0 {f.fault.lost_at = f.fault.hook_at}
		if !handoff_failure_report(f) || !handoff_store_unchanged(f) {return false}
		f.child_result = handoff_report_class(f)
		event.key, event.input, event.result = f.ticket, f.binding, .AdmissionInterrupted if f.child_result == .AdmissionInterrupted else .Indeterminate
	case .mkdir:
		if f.child_phase != .StartReceived || !handoff_release(f, "start-received", &f.hold_start) ||
		   !handoff_wait_flag(f, "before-start") || !handoff_run_phase(f, .Starting) {return false}
		buf: [posix.PATH_MAX]u8
		run_fd := wh.open_root(handoff_run_dir(f, buf[:]))
		if run_fd < 0 {return false}
		pin, valid := wh.desktop_dir_pin(run_fd)
		closed := posix.close(posix.FD(run_fd))
		if !valid || pin == f.fault.store_pin || closed != .OK {return false}
		f.created = true
		f.child_phase = .Directory
		event = {op = input.op, key = f.ticket, input = f.binding, result = .Created}
	case .start:
		if f.child_phase != .Directory || !handoff_release(f, "before-start", &f.hold_before_start) ||
		   !handoff_wait_flag(f, "issued") || !handoff_run_phase(f, .Running) ||
		   handoff_terminal(f).end != .Unstarted {return false}
		f.started = true
		f.child_phase = .Started
		event = {op = input.op, key = f.ticket, input = f.binding, result = .Start}
	case .issue:
		if input.arg != .exact || !f.started || f.issued ||
		   !handoff_release(f, "issued", &f.hold_issue) ||
		   !handoff_wait_flag(f, "before-settle") || !handoff_run_phase(f, .Running) {return false}
		terminal := handoff_terminal(f)
		if terminal.end == .Unstarted || terminal.chain == {} {return false}
		f.issued = true
		event = {input.op, input.arg, true, f.ticket, f.binding, .Issued}
	case .finish:
		if !f.issued {return false}
		event = {input.op, input.arg, true, input.key, f.binding, .Ignored}
		if input.key == f.ticket && f.winner == .None && !j.slots[f.slot].last.reaped {
			terminal := handoff_terminal(f)
			if terminal.chain == {} {return false}
			#partial switch terminal.end {
			case .Completed: f.winner, event.result = .Completed, .Completed
			case .Cancelled: f.winner, event.result = .Cancelled, .Cancelled
			case .Failed: f.winner, event.result = .Failed, .Failed
			case: return false
			}
		}
	case .stop:
		out := f.runtime.stop(f.runtime.jobs, input.key, f.admitted)
		name, _ := reflect.enum_name_from_value(out.state)
		result, known := reflect.enum_from_name(Handoff_Result, name)
		if !known {return false}
		event = {op = input.op, key = input.key, input = f.binding, result = result}
	case .exit:
		if input.arg != .wait || !(f.report_ready || f.winner != .None ||
			f.notice && j.slots[f.slot].last.outcome.state == .Committed) ||
		   !handoff_release(f, "reload-admitted", &f.hold_admitted) ||
		   !handoff_release(f, "before-settle", &f.hold_settle) || !handoff_wait_exit(f) {return false}
		event = {input.op, .wait, true, f.ticket, f.binding, .Exited}
	case:
		f.error_cut = 8
		return false
	}
	return handoff_reply(f, event)
}

@(private = "file")
handoff_error :: proc(f: ^Handoff_Fixture, cut: u16, cleanup: u32) {
	if f.request_action == 0 {return}
	buf: [50]u8
	c := link.Cursor{data = buf[:]}
	link.put_bytes(&c, f.request.frame.hash[:])
	link.put_be(&c, f.request_action)
	link.put_be(&c, f.request_op)
	link.put_be(&c, u8(3 if f.sample_cut != 0 || f.error_cut != 0 && f.error_cut != 8 || cleanup != 0 else 2))
	link.put_be(&c, cut)
	link.put_i64(&c, i64(f.fault.file_errno) if f.fault.file_errno != 0 else i64(f.fault.directory_errno))
	link.put_be(&c, cleanup)
	_ = link.reply(f.server, buf[:c.offset])
}

deskproof_serve :: proc() -> bool {
	server: link.Server
	if link.accept(&server, .Handoff) != .None {return false}
	f := Handoff_Fixture{server = &server, id = link.server_identity(&server)}
	f.fault = {run = -1, home = -1, store = -1, backup = -1, decoy = -1, ends = {-1, -1}}
	for {
		req, err := link.next(&server)
		if err != .None {break}
		if req.closing {
			errors := handoff_close(&f)
			return link.closed(&server, errors, u32(errors != 0)) == .None
		}
		if !handoff_request(&f, req) || !handoff_sample_before(&f) || !handoff_apply(&f) {
			cleanup := handoff_close(&f)
			fmt.eprintfln("handoff step=%d op=%v cut=%d file_errno=%d directory_errno=%d cleanup=%d",
				f.request.index, f.current.op, f.error_cut, f.fault.file_errno, f.fault.directory_errno, cleanup)
			remote := f.sample_cut if f.sample_cut != 0 else (f.error_cut if f.error_cut != 0 else 7)
			handoff_error(&f, remote, cleanup)
			_ = link.abort_server(&server)
			return false
		}
		if f.closing {
			errors := handoff_close(&f)
			return link.closed(&server, errors, u32(errors != 0)) == .None
		}
	}
	_ = handoff_close(&f)
	_ = link.abort_server(&server)
	return false
}
