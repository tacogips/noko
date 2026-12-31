#+build darwin
package handoff

import wh "../../../../odin/workerhost"
import "core:sys/posix"
import link "../../transport/link"

// The bound entry has a closed launch ABI. Capture custody before any
// operation can open a file and reuse an absent slot.
@(private)
Launch_Custody :: struct {record, projection: bool}

@(private)
inherit_launch :: proc(s: Site) -> (Launch_Custody, bool) {
	record, record_err := inherited_slot(link.RECORD_FD)
	projection, projection_err := inherited_slot(link.PROJECTION_FD)
	record_known := same(s, "launch.record.stat", posix.Errno(0), record_err)
	projection_known := same(s, "launch.projection.stat", posix.Errno(0), projection_err)
	return {record, projection}, record_known && projection_known
}

@(private = "file")
inherited_slot :: proc(fd: posix.FD) -> (bool, posix.Errno) {
	st: posix.stat_t
	if posix.fstat(fd, &st) == .OK {return true, {}}
	err := posix.errno()
	if err == .EBADF {return false, {}}
	return false, err
}

// Release both independently in this order, even when the first close
// fails. Clear custody before close because Darwin consumes it on EINTR.
@(private)
close_launch :: proc(s: Site, custody: ^Launch_Custody, errors: ^[2]link.Error) -> int {
	count := 0
	if !close_launch_slot(s, "launch.projection.close", link.PROJECTION_FD, &custody.projection) {
		errors[count] = .Close
		count += 1
	}
	if !close_launch_slot(s, "launch.record.close", link.RECORD_FD, &custody.record) {
		errors[count] = .Close
		count += 1
	}
	return count
}

@(private = "file")
close_launch_slot :: proc(s: Site, field: string, fd: posix.FD, owned: ^bool) -> bool {
	if !owned^ {return true}
	owned^ = false
	return same(s, field, posix.result.OK, posix.close(fd))
}

// The staged peer has a matching standalone codec and no checkout imports.

@(private = "file")
get_binding :: proc(c: ^link.Cursor) -> (out: Binding) {
	out.session = link.get_be(c, u64)
	out.plan = link.get_be(c, u64)
	out.instance = link.get_be(c, u64)
	out.grant = link.get_be(c, u64)
	out.stamp = link.get_be(c, u64)
	out.access = link.get_be(c, u64)
	out.bytes = link.get_be(c, u64)
	out.route = link.get_be(c, u64)
	out.level = link.get_be(c, u64)
	out.consent = link.get_bool(c)
	return
}

@(private = "file")
get_projection :: proc(c: ^link.Cursor) -> (out: Projection) {
	out.phase = wire_enum(c, Phase)
	out.child = wire_enum(c, Child)
	out.disk = wire_enum(c, Disk)
	out.durable = wire_enum(c, Disk)
	out.pending = wire_enum(c, Pending)
	out.ack = wire_enum(c, Ack)
	out.visible = link.get_bool(c)
	out.premature = link.get_bool(c)
	out.committed = link.get_bool(c)
	out.offer = link.get_be(c, u64)
	out.serial = link.get_be(c, u64)
	out.ticket = link.get_be(c, u64)
	out.lastTicket = link.get_be(c, u64)
	out.generation = link.get_be(c, u64)
	out.nextSession = link.get_be(c, u64)
	out.mode = wire_enum(c, Mode)
	out.frozen = get_binding(c)
	out.actual = get_binding(c)
	out.reviewed = link.get_bool(c)
	out.owner = link.get_bool(c)
	out.live = link.get_bool(c)
	out.stop = link.get_bool(c)
	out.exited = link.get_bool(c)
	out.locked = link.get_bool(c)
	out.uncertain = link.get_bool(c)
	out.blocked = link.get_bool(c)
	out.retryable = link.get_bool(c)
	out.reaped = link.get_bool(c)
	out.orphan = link.get_bool(c)
	out.peer = wire_enum(c, Peer)
	out.reserved = link.get_bool(c)
	out.abandoned = link.get_bool(c)
	out.mkdir = link.get_bool(c)
	out.started = link.get_bool(c)
	out.issued = link.get_be(c, u64)
	out.winner = wire_enum(c, Winner)
	out.loss = wire_enum(c, Loss)
	out.status = wire_enum(c, Status)
	out.physical = link.get_bool(c)
	out.takenSerial = link.get_be(c, u64)
	out.takenKey = link.get_be(c, u64)
	out.offerKey = link.get_be(c, u64)
	out.hubCounter = link.get_be(c, u64)
	out.keyHeld = link.get_bool(c)
	out.sendCut = wire_enum(c, Send_Cut)
	out.fileSynced = link.get_bool(c)
	out.childFailure = wire_enum(c, Failure)
	out.childResult = wire_enum(c, Failure)
	out.pid = link.get_be(c, u64)
	out.birth = link.get_be(c, u64)
	out.waited = wire_enum(c, Wait)
	out.elapsed = link.get_be(c, u64)
	out.termSent = link.get_bool(c)
	out.killSent = link.get_bool(c)
	return
}

@(private = "file")
get_history :: proc(c: ^link.Cursor) -> (out: History) {
	out.prevFailure = wire_enum(c, Failure)
	out.prevResult = wire_enum(c, Failure)
	out.exchange = wire_enum(c, Exchange)
	out.expected = wire_enum(c, Failure)
	return
}

@(private = "file")
wire_tags :: proc($T: typeid) -> []T {
	when T == Op {
		@static values := [?]T{
			.init, .offerPublish, .offerInvalidate, .offerTake, .review, .peer, .launch, .generationBoundary,
			.spawn, .frame, .persist, .queue, .flush, .receive, .reserve, .competingReserve, .mkdir, .start,
			.issue, .finish, .stop, .loss, .exit, .reconcile, .retire, .signal, .offerSuccessor,
			.offerTakeExact, .offerInvalidateExact, .allocateTicket, .enterKey, .beforeQueue, .queueFailed,
			.childFailure, .sampleRunningWait,
		}
		return values[:]
	} else when T == Phase {
		@static values := [?]T{.Idle, .Enqueued, .Active, .Rejected, .Blocked, .Exited, .Reconciled, .Retired}
		return values[:]
	} else when T == Child {
		@static values := [?]T{.None, .Intent, .PreparedReceived, .Reserved, .StartReceived, .Directory, .Started}
		return values[:]
	} else when T == Disk {
		@static values := [?]T{.Idle, .Intent, .Prepared, .Confirmed, .Acknowledged}
		return values[:]
	} else when T == Pending {
		@static values := [?]T{.None, .Prepared, .Confirmed, .Acknowledged}
		return values[:]
	} else when T == Ack {
		@static values := [?]T{.None, .PreparedQueued, .PreparedFlushed, .StartQueued, .StartFlushed}
		return values[:]
	} else when T == Mode {
		@static values := [?]T{.Instance, .Concurrent, .Reload, .Catalog}
		return values[:]
	} else when T == Peer {
		@static values := [?]T{
			.None, .Full, .UntargetedBlock, .Confirmed, .Prepared, .AckPending, .Blocked, .Settled, .Won,
		}
		return values[:]
	} else when T == Winner {
		@static values := [?]T{.None, .Completed, .Cancelled, .Failed}
		return values[:]
	} else when T == Loss {
		@static values := [?]T{.None, .Prepared, .Start, .owner, .expiry}
		return values[:]
	} else when T == Status {
		@static values := [?]T{
			.Idle, .Pending, .Busy, .Indeterminate, .Stale, .Refused, .Requested, .Committed,
			.AdmissionInterrupted, .Completed, .Cancelled, .Failed,
		}
		return values[:]
	} else when T == Send_Cut {
		@static values := [?]T{.None, .Prepared_Ack, .Start_Ack}
		return values[:]
	} else when T == Failure {
		@static values := [?]T{.None, .AdmissionInterrupted, .Indeterminate}
		return values[:]
	} else when T == Wait {
		@static values := [?]T{.None, .Running, .Exited, .Uncertain}
		return values[:]
	} else when T == Exchange {
		@static values := [?]T{.None, .Prepare, .Reserved}
		return values[:]
	} else when T == Result {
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
wire_enum :: proc(c: ^link.Cursor, $T: typeid) -> T {
	value := int(link.get_be(c, u16))
	tags := wire_tags(T)
	if value < 1 || value > len(tags) {
		c.bad = true
		return {}
	}
	return tags[value-1]
}

@(private = "file")
put_binding :: proc(c: ^link.Cursor, b: Binding) {
	for n in ([9]u64{b.session, b.plan, b.instance, b.grant, b.stamp, b.access, b.bytes, b.route, b.level}) {
		link.put_be(c, n)
	}
	link.put_bool(c, b.consent)
}

@(private = "file")
wire_arguments :: proc(op: Op) -> []string {
	#partial switch op {
	case .init:
		@static options := [?]string{"physical"}
		return options[:]
	case .review, .launch, .spawn:
		@static options := [?]string{"Catalog", "Concurrent", "Instance", "Reload"}
		return options[:]
	case .peer:
		@static options := [?]string{"AckPending", "Blocked", "Confirmed", "Full", "Prepared", "Settled", "UntargetedBlock"}
		return options[:]
	case .frame:
		@static options := [?]string{"Admitted", "Prepare", "Reserved"}
		return options[:]
	case .persist:
		@static options := [?]string{"broken", "directorySync", "fileSync", "rename", "wrongPredecessor"}
		return options[:]
	case .beforeQueue, .queue, .queueFailed:
		@static options := [?]string{"Prepared_Ack", "Start_Ack"}
		return options[:]
	case .flush:
		@static options := [?]string{"PreparedQueued", "StartQueued"}
		return options[:]
	case .receive:
		@static options := [?]string{"PreparedFlushed", "StartFlushed"}
		return options[:]
	case .issue:
		@static options := [?]string{"bytes", "consent", "exact", "grant", "level", "route", "rows", "stamp"}
		return options[:]
	case .finish:
		@static options := [?]string{"Cancelled", "Completed", "Failed"}
		return options[:]
	case .loss:
		@static options := [?]string{"expiry", "owner", "socket"}
		return options[:]
	case .exit:
		@static options := [?]string{"orphan", "uncertain", "wait"}
		return options[:]
	case .reconcile:
		@static options := [?]string{"absent", "busy", "damaged", "exact", "settled", "wrongBirth", "wrongPin"}
		return options[:]
	}
	return nil
}

@(private)
request_body :: proc(buf: []u8, row: Row) -> ([]u8, bool) {
	c := link.Cursor{data = buf}
	if row.event.op == .init || !row.dispatched {
		link.put_be(&c, u8(1 if row.event.op == .init else 3))
		link.put_be(&c, u16(0))
	} else {
		e := row.event
		link.put_be(&c, u8(2))
		op_code := u16(0)
		for op, i in wire_tags(Op) {
			if op == e.op {op_code = u16(i+1); break}
		}
		if op_code == 0 {return nil, false}
		link.put_be(&c, op_code)
		#partial switch e.op {
		case .offerPublish, .offerInvalidate, .offerTake, .offerSuccessor,
		     .offerTakeExact, .offerInvalidateExact, .frame, .receive, .finish, .stop, .launch,
		     .sampleRunningWait:
			link.put_be(&c, e.key)
		}
		if e.op == .offerTakeExact || e.op == .offerInvalidateExact {
			link.put_be(&c, e.input.stamp)
		}
		if e.op == .review {put_binding(&c, e.input)}
		#partial switch e.op {
		case .beforeQueue, .exit, .finish, .frame, .issue, .launch, .loss, .peer, .persist, .queue, .receive, .reconcile, .review:
			code := u16(0)
			for arg, i in wire_arguments(e.op) {
				if arg == e.arg {code = u16(i+1); break}
			}
			if code == 0 {return nil, false}
			link.put_be(&c, code)
		}
	}
	return buf[:c.offset], !c.bad
}

@(private = "file")
get_event :: proc(c: ^link.Cursor) -> (e: Event) {
	e.op = wire_enum(c, Op)
	arg := link.get_be(c, u16)
	options := wire_arguments(e.op)
	if arg > 0 {
		if int(arg) > len(options) {c.bad = true; return}
		e.arg = options[arg-1]
	} else if len(options) != 0 && e.op != .init {
		c.bad = true
	}
	e.key = link.get_be(c, u64)
	e.input = get_binding(c)
	e.result = wire_enum(c, Result)
	return
}

@(private)
Native_Cut :: struct {
	offer, offer_key, serial, allocated, hub, taken, taken_key: u64,
	grant, revision, instance: link.Digest,
	slot: u8,
	pid, birth, generation, ticket, before, after, deadline: u64,
	wire: wh.Desktop_Record,
	store_start, store_at: u64,
	store_pin, store_image_pin: link.Pin,
	store_length: u64,
	store_digest: link.Digest,
	store_inline: [2048]u8,
	store_locked, selected, run_absent: bool,
	store_view_at: u64,
	store_next, selection_revision, session: u64,
	rows: u32,
	selected_revision, selected_instance: link.Digest,
	starting: bool,
	named, saved, temp: Native_Slot,
	internal, public: Status,
	failed, channel_closed, sending, child_exited, report_ready: bool,
	ack_phase: u8,
	read_at, write_at: u32,
	incoming, outgoing, child_wire: wh.Desktop_Frame,
	receipt, reservation, start_receipt: bool,
	receipt_pin, reservation_pin, start_receipt_pin: link.Pin,
	sync_count, ack_count: u32,
	callback: [11]u64,
	hook_at, lost_at: u64,
	result_pin, completion_pin: link.Pin,
	result_size: u32,
	result: [64]u8,
	exit_pid, exit_status, wait_status: i64,
	stop_at: u64,
	term, kill, reaped, uncertain, public_reaped, blocked, orphan: bool,
	syncs: [64]Native_Sync,
	acks: [16]Native_Ack,
	new_syncs, new_acks: u32,
	file_errno, directory_errno: i64,
	fault_installed, fault_restored: bool,
}

@(private)
Native_Slot :: struct {
	phase: Disk,
	pin: link.Pin,
	digest: link.Digest,
	record: wh.Desktop_Slot_Record,
}

@(private)
Native_Sync :: struct {
	slot: u8,
	phase, stage: u16,
	at: u64,
	errno, probe_errno: i64,
	named, saved: Native_Slot,
	probe_pin: link.Pin,
}

@(private)
Native_Ack :: struct {slot, phase: u8, sent: bool, at: u64}

@(private = "file")
get_pin :: proc(c: ^link.Cursor) -> link.Pin {
	return {link.get_be(c, u64), link.get_be(c, u64), link.get_be(c, u32), link.get_be(c, u32)}
}

@(private)
get_cut :: proc(c: ^link.Cursor, id: u16, occurrence: u32) -> i64 {
	tag := link.get_be(c, u16)
	index := link.get_be(c, u32)
	attempted := link.get_be(c, u32)
	completed := link.get_be(c, u32)
	err := link.get_i64(c)
	if tag != id || index != occurrence || attempted != 1 || completed != 1 || err < 0 || err > i64(max(i32)) {
		c.bad = true
	}
	return err
}

@(private = "file")
get_group :: proc(c: ^link.Cursor, id: u16, row: u32) {
	if get_cut(c, id, row) != 0 {c.bad = true}
}

@(private = "file")
get_slot :: proc(c: ^link.Cursor) -> (out: Native_Slot) {
	out.phase = wire_enum(c, Disk)
	out.pin = get_pin(c)
	size := link.get_be(c, u32)
	out.digest = link.get_digest(c)
	if size != size_of(out.record) || out.pin.inode == 0 {c.bad = true; return}
	copy((cast(^[size_of(out.record)]u8)&out.record)[:], link.take(c, int(size)))
	return
}

@(private = "file")
get_frame :: proc(c: ^link.Cursor) -> (out: wh.Desktop_Frame) {
	tag := link.get_be(c, u8)
	switch tag {
	case 0: return
	case 1: out.phase = .Intent
	case 2: out.phase = .Prepare
	case 3: out.phase = .Prepared_Ack
	case 4: out.phase = .Reserved
	case 5: out.phase = .Start_Ack
	case 6: out.phase = .Admitted
	case 7: out.phase = .Finished
	case 8: out.phase = .Refused
	case: c.bad = true; return
	}
	copy((cast(^[size_of(out.record)]u8)&out.record)[:], link.take(c, size_of(out.record)))
	return
}

// Retained inline evidence is copied out of the transport buffer.
@(private)
get_native_cut :: proc(c: ^link.Cursor, row: u32, group: ^u16) -> (out: Native_Cut) {
	group^ = 0
	if link.get_be(c, u32) != 7 {c.bad = true; return}
	group^ = 1
	get_group(c, 1, row)
	out.offer = link.get_be(c, u64)
	out.offer_key = link.get_be(c, u64)
	out.serial = link.get_be(c, u64)
	out.allocated = link.get_be(c, u64)
	out.hub = link.get_be(c, u64)
	out.taken = link.get_be(c, u64)
	out.taken_key = link.get_be(c, u64)
	out.grant = link.get_digest(c)
	out.revision = link.get_digest(c)
	out.instance = link.get_digest(c)
	if c.bad {return}

	group^ = 2
	get_group(c, 2, row)
	out.slot = link.get_be(c, u8)
	out.pid = link.get_be(c, u64)
	out.birth = link.get_be(c, u64)
	out.generation = link.get_be(c, u64)
	out.ticket = link.get_be(c, u64)
	out.before = link.get_be(c, u64)
	out.after = link.get_be(c, u64)
	out.deadline = link.get_be(c, u64)
	if link.get_bool(c) {
		copy((cast(^[size_of(out.wire)]u8)&out.wire)[:], link.take(c, size_of(out.wire)))
		if out.wire.child <= 1 {c.bad = true}
	} else if out.pid != 0 {c.bad = true}
	if out.slot >= wh.DESKTOP_SLOTS || c.bad {c.bad = true; return}

	group^ = 3
	err := get_cut(c, 3, row)
	out.store_start = link.get_be(c, u64)
	out.store_at = link.get_be(c, u64)
	out.store_pin = get_pin(c)
	out.store_locked = link.get_bool(c)
	if err != (i64(posix.Errno.EWOULDBLOCK) if out.store_locked else 0) {c.bad = true; return}
	out.store_image_pin = get_pin(c)
	out.store_length = link.get_be(c, u64)
	out.store_digest = link.get_digest(c)
	inline := link.get_bool(c)
	if out.store_length == 0 || out.store_length > 64*1024*1024 || inline != (out.store_length <= 2048) {c.bad = true; return}
	if inline {copy(out.store_inline[:], link.take(c, int(out.store_length)))}
	out.store_view_at = link.get_be(c, u64)
	if out.store_view_at != 0 {
		out.store_next = link.get_be(c, u64)
		out.rows = link.get_be(c, u32)
		if out.rows > 4096 {c.bad = true; return}
		out.selected = link.get_bool(c)
		out.selection_revision = link.get_be(c, u64)
		out.selected_revision = link.get_digest(c)
		out.selected_instance = link.get_digest(c)
		out.session = link.get_be(c, u64)
		out.starting = link.get_bool(c)
	}
	out.run_absent = link.get_bool(c)
	if c.bad {return}

	group^ = 4
	get_group(c, 4, row)
	out.named = get_slot(c)
	out.saved = get_slot(c)
	if link.get_bool(c) {out.temp = get_slot(c)}
	out.sync_count = link.get_be(c, u32)
	out.new_syncs = link.get_be(c, u32)
	if out.sync_count > len(out.syncs) || out.new_syncs > out.sync_count {c.bad = true; return}
	for &cut, i in out.syncs[:out.new_syncs] {
		cut.errno = get_cut(c, 4, out.sync_count-out.new_syncs+u32(i))
		cut.slot = link.get_be(c, u8)
		cut.phase = link.get_be(c, u16)
		cut.stage = link.get_be(c, u16)
		cut.at = link.get_be(c, u64)
		if link.get_bool(c) {cut.named = get_slot(c)}
		if link.get_bool(c) {cut.saved = get_slot(c)}
		if link.get_bool(c) {
			cut.probe_pin = get_pin(c)
			cut.probe_errno = link.get_i64(c)
			if cut.probe_pin.inode == 0 ||
			   cut.probe_errno != 0 && cut.probe_errno != i64(posix.Errno.EWOULDBLOCK) {c.bad = true}
		}
		if cut.slot >= wh.DESKTOP_SLOTS || cut.phase < 1 || cut.phase > 5 ||
		   cut.stage < 1 || cut.stage > 4 {c.bad = true}
	}
	out.file_errno = link.get_i64(c)
	out.directory_errno = link.get_i64(c)
	out.fault_installed = link.get_bool(c)
	out.fault_restored = link.get_bool(c)
	if c.bad {return}

	group^ = 5
	get_group(c, 5, row)
	out.channel_closed = link.get_bool(c)
	out.sending = link.get_bool(c)
	out.ack_phase = link.get_be(c, u8)
	out.read_at = link.get_be(c, u32)
	out.write_at = link.get_be(c, u32)
	out.incoming = get_frame(c)
	out.outgoing = get_frame(c)
	out.child_wire = get_frame(c)
	out.receipt = link.get_bool(c)
	if out.receipt {out.receipt_pin = get_pin(c)}
	out.reservation = link.get_bool(c)
	if out.reservation {out.reservation_pin = get_pin(c)}
	out.start_receipt = link.get_bool(c)
	if out.start_receipt {out.start_receipt_pin = get_pin(c)}
	out.ack_count = link.get_be(c, u32)
	out.new_acks = link.get_be(c, u32)
	if out.ack_count > len(out.acks) || out.new_acks > out.ack_count ||
	   out.ack_phase != 0 && out.ack_phase != 3 && out.ack_phase != 5 ||
	   out.read_at >= size_of(wh.Desktop_Frame) || out.write_at >= size_of(wh.Desktop_Frame) {c.bad = true; return}
	for &cut, i in out.acks[:out.new_acks] {
		get_group(c, 5, out.ack_count-out.new_acks+u32(i))
		cut = {link.get_be(c, u8), link.get_be(c, u8), link.get_bool(c), link.get_be(c, u64)}
		if cut.slot >= wh.DESKTOP_SLOTS || !(cut.phase == 3 || cut.phase == 5) {c.bad = true}
	}
	if c.bad {return}

	group^ = 6
	get_group(c, 6, row)
	out.report_ready = link.get_bool(c)
	out.child_exited = link.get_bool(c)
	if out.child_exited && !out.report_ready {c.bad = true; return}
	out.hook_at = link.get_be(c, u64)
	out.lost_at = link.get_be(c, u64)
	if out.report_ready {
		for &n in out.callback {n = link.get_be(c, u64)}
		out.result_pin = get_pin(c)
		out.completion_pin = get_pin(c)
		size := link.get_be(c, u32)
		if size == 0 || size > 64 {c.bad = true; return}
		out.result_size = size
		copy(out.result[:], link.take(c, int(size)))
		if out.child_exited {
			out.exit_pid = link.get_i64(c)
			out.exit_status = link.get_i64(c)
		}
	}
	if c.bad {return}

	group^ = 7
	get_group(c, 7, row)
	out.internal = wire_enum(c, Status)
	out.public = wire_enum(c, Status)
	out.failed = link.get_bool(c)
	out.wait_status = link.get_i64(c)
	out.stop_at = link.get_be(c, u64)
	out.term = link.get_bool(c)
	out.kill = link.get_bool(c)
	out.reaped = link.get_bool(c)
	out.uncertain = link.get_bool(c)
	out.public_reaped = link.get_bool(c)
	out.blocked = link.get_bool(c)
	out.orphan = link.get_bool(c)
	return
}

@(private)
Native_Reply :: struct {
	previous, after: Projection,
	event: Event,
	dispatched: bool,
	history: History,
	before, actual: Native_Cut,
}

@(private)
decode_reply :: proc(s: Site, body: []u8, first: ^link.First_Cut, reply: ^Native_Reply, schema: link.Schema) -> bool {
	c := link.Cursor{data = body}
	_ = link.take(&c, 35) // Request hash, action and op are checked by link.
	status := link.get_be(&c, u8)
	if status != 1 {first.field = "transport.status"; return fail(s, first.field, u8(1), status)}
	has_previous := link.get_bool(&c)
	if has_previous != (s.step != 0) {
		first.field = "transport.before.present"
		return fail(s, first.field, s.step != 0, has_previous)
	}
	if has_previous {reply.previous = get_projection(&c)}
	reply.event = get_event(&c)
	reply.after = get_projection(&c)
	reply.dispatched = link.get_bool(&c)
	if schema == .Current {reply.history = get_history(&c)}
	if c.bad {first.field = "transport.projection"; return fail(s, first.field, "typed image", c.offset)}
	has_native_before := link.get_bool(&c)
	if has_native_before != has_previous {
		first.field = "native.before.present"
		return fail(s, first.field, has_previous, has_native_before)
	}
	names := [?]string{"native.groups", "native.selection", "native.spawn", "native.store", "native.sync", "native.ack", "native.child", "native.wait"}
	group: u16
	if has_previous {
		reply.before = get_native_cut(&c, u32(s.step), &group)
		if c.bad {first.field = names[group]; return fail(s, first.field, "typed before cut", c.offset)}
	}
	reply.actual = get_native_cut(&c, u32(s.step), &group)
	if c.bad {first.field = names[group]; return fail(s, first.field, "typed after cut", c.offset)}
	cleanup := link.get_be(&c, u32)
	if !link.exact(&c) {first.field = "transport.reply"; return fail(s, first.field, "exact typed reply", c.offset)}
	if cleanup != 0 {first.field = "transport.cleanup"; return fail(s, first.field, u32(0), cleanup)}
	return true
}
