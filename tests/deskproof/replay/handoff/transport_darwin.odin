#+build darwin
package handoff

import "core:reflect"
import "core:sys/posix"
import link "../../transport/link"
import wh "../../../../odin/workerhost"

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
wire_enum :: proc(c: ^link.Cursor, $T: typeid) -> T {
	value := link.get_be(c, u16)
	if value == 0 || int(value)-1 > int(max(T)) {
		c.bad = true
		return {}
	}
	return T(value-1)
}

@(private = "file")
put_binding :: proc(c: ^link.Cursor, b: Binding) {
	for n in ([9]u64{b.session, b.plan, b.instance, b.grant, b.stamp, b.access, b.bytes, b.route, b.level}) {
		link.put_be(c, n)
	}
	link.put_bool(c, b.consent)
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
		link.put_be(&c, u16(e.op)+1)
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
		case .review, .launch, .peer, .frame, .persist, .beforeQueue, .queue, .receive, .issue,
		     .finish, .loss, .exit, .reconcile:
			a, known := reflect.enum_from_name(Argument, e.arg)
			if !known {return nil, false}
			link.put_be(&c, u16(a)+1)
		}
	}
	return buf[:c.offset], !c.bad
}

@(private = "file")
get_event :: proc(c: ^link.Cursor) -> (e: Event) {
	e.op = wire_enum(c, Op)
	arg := link.get_be(c, u16)
	if arg != 0 {
		if int(arg)-1 > int(max(Argument)) {
			c.bad = true
			return
		}
		e.arg, _ = reflect.enum_name_from_value(Argument(arg-1))
	}
	e.key = link.get_be(c, u64)
	e.input = get_binding(c)
	e.result = wire_enum(c, Result)
	return
}

@(private)
Native_Cut :: struct {
	pid, birth, generation, ticket, before, after, deadline: u64,
	named, saved: Disk,
	named_image, saved_image: link.Digest,
	internal, public: Status,
	failed, channel_closed, store_locked, child_exited: bool,
	sync_count, ack_count: u32,
	callback: [11]u64,
	syncs: [64]Native_Sync,
	acks: [16]Native_Ack,
	new_syncs, new_acks: u32,
	file_errno, directory_errno: i64,
	fault_installed, fault_restored: bool,
	named_bytes, saved_bytes: [size_of(wh.Desktop_Slot_Record)]u8,
}

@(private)
Native_Sync :: struct {slot: u8, phase, stage, named, saved: u16}

@(private)
Native_Ack :: struct {slot: u8, phase: u16, sent: bool}

@(private)
get_native_cut :: proc(c: ^link.Cursor) -> (out: Native_Cut) {
	out.pid = link.get_be(c, u64)
	out.birth = link.get_be(c, u64)
	out.generation = link.get_be(c, u64)
	out.ticket = link.get_be(c, u64)
	out.before = link.get_be(c, u64)
	out.after = link.get_be(c, u64)
	out.deadline = link.get_be(c, u64)
	out.named = wire_enum(c, Disk)
	out.saved = wire_enum(c, Disk)
	out.named_image = link.get_digest(c)
	out.saved_image = link.get_digest(c)
	out.internal = wire_enum(c, Status)
	out.public = wire_enum(c, Status)
	out.failed = link.get_bool(c)
	out.channel_closed = link.get_bool(c)
	out.store_locked = link.get_bool(c)
	out.child_exited = link.get_bool(c)
	out.sync_count = link.get_be(c, u32)
	out.ack_count = link.get_be(c, u32)
	for &n in out.callback {n = link.get_be(c, u64)}
	out.new_syncs = link.get_be(c, u32)
	if out.sync_count > len(out.syncs) || out.new_syncs > out.sync_count {c.bad = true; return}
	for &cut in out.syncs[:out.new_syncs] {
		cut = {link.get_be(c, u8), link.get_be(c, u16), link.get_be(c, u16),
			link.get_be(c, u16), link.get_be(c, u16)}
		if cut.slot >= wh.DESKTOP_SLOTS || cut.phase < 1 || cut.phase > 5 ||
		   cut.stage < 1 || cut.stage > 4 || cut.named > 5 || cut.saved > 5 {c.bad = true}
	}
	out.new_acks = link.get_be(c, u32)
	if out.ack_count > len(out.acks) || out.new_acks > out.ack_count {c.bad = true; return}
	for &cut in out.acks[:out.new_acks] {
		cut = {link.get_be(c, u8), link.get_be(c, u16), link.get_bool(c)}
		if cut.slot >= wh.DESKTOP_SLOTS || !(cut.phase == u16(wh.Desktop_Phase.Prepared_Ack) ||
		   cut.phase == u16(wh.Desktop_Phase.Start_Ack)) {c.bad = true}
	}
	out.file_errno = link.get_i64(c)
	out.directory_errno = link.get_i64(c)
	out.fault_installed = link.get_bool(c)
	out.fault_restored = link.get_bool(c)
	copy(out.named_bytes[:], link.take(c, len(out.named_bytes)))
	copy(out.saved_bytes[:], link.take(c, len(out.saved_bytes)))
	return
}

@(private)
decode_reply :: proc(s: Site, body: []u8, prior: ^Projection, row: Row,
                     native: ^Native_Cut, actual: ^Projection, schema: link.Schema) -> bool {
	c := link.Cursor{data = body}
	_ = link.take(&c, 35) // Request hash, action and op are checked by link.
	status := link.get_be(&c, u8)
	if status != 1 {return fail(s, "transport.status", u8(1), status)}
	has_previous := link.get_bool(&c)
	if has_previous != (prior != nil) {return fail(s, "transport.before.present", prior != nil, has_previous)}
	previous: Projection
	if has_previous {previous = get_projection(&c)}
	event := get_event(&c)
	after := get_projection(&c)
	dispatched := link.get_bool(&c)
	history: History
	if schema == .Current {history = get_history(&c)}
	native^ = get_native_cut(&c)
	cleanup := link.get_be(&c, u32)
	if !link.exact(&c) {return fail(s, "transport.reply", "exact typed reply", c.offset)}
	if !same(s, "transport.cleanup", u32(0), cleanup) {return false}
	if prior != nil && !compare_projection(s, "before", prior^, previous) {return false}
	if !compare_event(s, "last", row.event, event) ||
	   !same(s, "dispatched", row.dispatched, dispatched) ||
	   !same(s, "history", row.history, history) ||
	   !compare_projection(s, "s", row.after, after) {return false}
	actual^ = after
	return true
}
