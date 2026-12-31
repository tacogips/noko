#+build darwin
package handoff

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sys/posix"
import "core:strings"
import link "../../transport/link"
import app "../../../../odin/appmodel"
import owner "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
import x "../../../../odin/instanceexecution"

import store "../../../../odin/instances"
import wh "../../../../odin/workerhost"

@(private)
BOUND :: #config(DESKPROOF_BOUND, false)

check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	when BOUND {
		return check_bound_trace(path, os.args, allocator)
	} else {
		return check_handoff_trace(Site{path, 0}, allocator)
	}
}

@(private)
check_bound_trace :: proc(path: string, args: []string, allocator: mem.Allocator) -> bool {
	s := Site{path, 0}
	custody, recorded := inherit_launch(s)
	checked := false
	if recorded {
		if len(args) != 3 || args[0] == "" || args[1] != "handoff" || args[2] != path {
			_ = fail(s, "launch.arguments", "[runner, handoff, path]", args)
		} else if !custody.record {
			_ = fail(s, "launch.record", "inherited launch record", posix.Errno.EBADF)
		} else {
			checked = check_handoff_trace(s, allocator, &custody)
		}
	}
	cleanup: [2]link.Error
	closed := close_launch(s, &custody, &cleanup) == 0
	return checked && closed
}

@(private)
check_handoff_trace :: proc(s: Site, allocator: mem.Allocator, custody: ^Launch_Custody = nil) -> bool {
	context.allocator = allocator
	scratch: virtual.Arena
	if err := virtual.arena_init_growing(&scratch); err != nil {
		return fail(s, "trace.workspace", "arena", err)
	}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	if custody != nil {
		id, err := link.launch_identity()
		if err != .None {return fail(s, "launch.identity", link.Error.None, err)}
		if !same(s, "launch.lane", link.Lane.Handoff, id.lane) {return false}
		data := read_bound_trace(s, allocator) or_return
		defer delete(data, allocator)
		return replay_bound(s, data, allocator, id, custody)
	}
	path := s.path
	file, err := os.open(path)
	if err != nil {return fail(s, "trace.open", "readable ITF", err)}
	data, read_ok := read_trace(s, file, allocator)
	closed := os.close(file)
	if !read_ok {return false}
	defer delete(data, allocator)
	if closed != nil {return fail(s, "trace.close", nil, closed)}
	start: Start
	rows := decode_trace(s, data, allocator, start_out = &start) or_return
	defer delete(rows, allocator)
	return replay(path, rows, allocator, start)
}

@(private)
stimulus :: proc(e: Event) -> Stimulus {
	input := Stimulus{op = e.op, arg = e.arg, key = e.key}
	#partial switch e.op {
	case .review: input.review = e.input
	case .offerTakeExact, .offerInvalidateExact: input.offer_key = e.input.stamp
	}
	return input
}

@(private)
replay :: proc(path: string, rows: []Row, allocator: mem.Allocator, start := Start{}) -> bool {
	s := Site{path, 0}
	home_buf: [posix.PATH_MAX]byte
	home := make_home(s, &home_buf) or_return
	workspace: virtual.Arena
	if err := virtual.arena_init_growing(&workspace); err != nil {
		_ = same(s, "home.remove", nil, os.remove_all(home))
		return fail(s, "fixture.workspace", "arena", err)
	}
	defer virtual.arena_destroy(&workspace)
	// lifetime: The fixture never starts the service. The owner and arena
	// outlive every synchronous jobs/preview call.
	f: Fixture
	passed := open_fixture(s, &f, home, virtual.arena_allocator(&workspace), start)
	passed = passed && release_setup_locks(s, &f)
	if passed {
		last: Event
		for row, i in rows {
			s.step = i
			// Deliberately pass only the action operands to production.
			// Observed results and advertised post-state remain comparison data.
			if i == 0 && start.physical {
				last = Event{op = .init, arg = "physical", key = start.serial_before, input = PLAN_A, result = .Idle}
			} else if !dispatch(s, &f, row.dispatched, stimulus(row.event), &last) {
				passed = false
				break
			}
			if !compare_event(s, "last", row.event, last) {
				passed = false
				break
			}
			actual, observed := observe(s, &f)
			if !observed || !compare_projection(s, "s", row.after, actual) {
				passed = false
				break
			}
		}
	}
	cleaned := close_fixture(s, &f, home)
	return passed && cleaned
}

@(private)
dispatch :: proc(s: Site, f: ^Fixture, dispatched: bool, input: Stimulus, last: ^Event) -> bool {
	if !dispatched {return true}
	last^ = apply(s, f, input) or_return
	return true
}

@(private)
Store_View :: struct {next: u64, records: int, selection: x.Selection}

@(private)
read_store_view :: proc(data: rawptr, view: ^store.Key_View) -> store.Change {
	(^Store_View)(data)^ = {view.next, len(view.history), view.selection}
	return {}
}

@(private)
observe :: proc(s: Site, f: ^Fixture) -> (projection: Projection, success: bool) {
	// Before the first service turn, a pending admission is only in Jobs.
	// Re-read all three pinned records and require the exact synced preimage.
	for before, i in f.idle_records {
		disk, disk_status := wh.desktop_slot_read(f.dir, u8(i))
		if !same(s, "disk.read", wh.Desktop_Slot_Read.Valid, disk_status) ||
		   !same(s, "disk.pre_spawn.record", before, disk) {return {}, false}
		fd, _ := wh.desktop_slot_open(f.dir, u8(i), false)
		if fd < 0 {return {}, fail(s, "disk.lifetime.open", "private slot lock", fd)}
		name: [40]byte
		pin, matched := wh.desktop_file_at(f.dir, wh.desktop_slot_name(u8(i), "lock", &name), fd)
		closed := posix.close(posix.FD(fd))
		if !same(s, "disk.lifetime.close", posix.result.OK, closed) ||
		   !same(s, "disk.lifetime.bound", true, matched) ||
		   !same(s, "disk.lifetime.pin", before.lifetime, pin) {return {}, false}
	}
	b := f.target.binding
	pin := store.Root_Pin{b.root.device, b.root.inode}
	stored: Store_View
	err := store.execution_transact(store_target(f), IDENTITY, false, &pin, &stored, read_store_view)
	if !same(s, "store.next.read", store.Error.None, err) ||
	   !same(s, "store.pre_spawn.reservations", 0, stored.records) ||
	   !same(s, "store.selection.present", b.selected, stored.selection.present) ||
	   !same(s, "store.selection.revision", b.selection_revision, stored.selection.revision) ||
	   !same(s, "store.selection.digests", b.digests,
		app.Desktop_Digests{stored.selection.digests.revision, stored.selection.digests.instance}) {return {}, false}
	observed := owner.desktop_owner_observe(f.owner)
	actual := observed_binding(s, f, stored, observed) or_return
	offer := jobs.offer_snapshot(&f.table, f.stamp)
	projection = Projection{
		mode = projection_mode(f.review.choice.mode),
		owner = owner.desktop_stamp_valid(observed), live = observed == f.stamp,
		offer = offer.serial, serial = f.table.offer_serial, ticket = f.ticket,
		generation = f.idle_records[max(0, f.slot)].generation, nextSession = stored.next,
		frozen = f.binding, actual = actual, reviewed = f.approved,
		physical = f.start.physical,
	}
	// Offer consumption and hub allocation have independent identities.
	if f.start.physical {
		projection.takenSerial = f.taken.serial
		projection.takenKey = f.taken.key.target
		projection.offerKey = offer.key.target
		// No feed worker owns this hub. Posting and observation are synchronous.
		projection.hubCounter = f.hub.next_ticket
	}
	visible := jobs.snapshot(&f.table, f.stamp)
	if f.peer_tickets != 0 {
		projection.peer = .Full
		for row in visible {
			if !row.busy || row.ticket == 0 || row.ticket > f.peer_tickets {
				projection.peer = .None
				break
			}
		}
	}
	if f.table.last_ticket < f.peer_tickets {
		return {}, fail(s, "launch.last_ticket", f.peer_tickets, f.table.last_ticket)
	}
	if f.start.physical {
		if f.table.last_ticket > f.peer_tickets {projection.lastTicket = f.table.last_ticket}
	} else {
		projection.lastTicket = f.table.last_ticket - f.peer_tickets
	}
	if f.peer_tickets == 0 {
		for view, i in visible {
			if i != f.slot && !same(s, "slot.pre_spawn.other", jobs.Observation{}, view) {return {}, false}
		}
	}
	if f.slot >= 0 {
		view := visible[f.slot]
		projection.blocked, projection.reaped, projection.orphan = view.blocked, view.reaped, view.orphan_exited
		if !same(s, "slot.pre_spawn.outcome", app.Desktop_State.Pending, view.outcome.state) ||
		   !same(s, "slot.pre_spawn.busy", true, view.busy) ||
		   !same(s, "slot.pid", i32(0), view.pid) ||
		   !same(s, "slot.run", app.Run_Reference{}, view.outcome.run) {return {}, false}
		projection.phase, projection.status = .Enqueued, .Pending
	}
	if !same(s, "offer.start.calls.before_spawn", 0, f.offer_starts) {return {}, false}
	return projection, true
}

@(private)
observed_binding :: proc(s: Site, f: ^Fixture, stored: Store_View, stamp: app.Desktop_Stamp) -> (Binding, bool) {
	// Decode the fixture labels from native commitments. A Reload still
	// presents its candidate while the actual selected plan stays in the store.
	digests := stored.selection.digests
	#partial switch f.review.choice.mode {
	case .Instance_Reload: digests = f.review.selected
	case .Catalog_Run:
		pair := f.review.choice.catalog.digests
		digests = {pair.revision, pair.instance}
	}
	binding: Binding
	switch digests {
	case f.plans[0]: binding = PLAN_A
	case f.plans[1]: binding = PLAN_B
	case: return {}, fail(s, "binding.plan", f.plans, digests)
	}
	if f.review.choice.mode == .Instance_Run || f.review.choice.mode == .Instance_Concurrent {
		binding.session = stored.next
	}
	binding.stamp = stamp.selection_generation
	binding.consent = f.approved || f.review.choice.mode == .None
	return binding, true
}

@(private)
replay_bound :: proc(s: Site, data: []u8, allocator: mem.Allocator, id: link.Identity,
                     custody: ^Launch_Custody) -> bool {
	start: Start
	rows: []Row
	validator: link.Frozen_Validator
	defer delete(rows, allocator)
	if id.schema == .Frozen_Handoff {
		// The historical validator compares the complete 12-row word.
		if !same(s, "launch.rows", u32(12), id.rows) {return false}
		validator = validate_frozen_bound
	} else {
		rows = decode_trace(s, data, allocator, start_out = &start, bound = id.start, bound_schema = id.schema) or_return
		if !same(s, "launch.rows", u64(id.rows), u64(len(rows))) {return false}
	}
	plan, bind_err := link.bind(s.path, data, .Handoff, id.schema, id.start, id.rows, validator)
	if bind_err != .None {return fail(s, "launch.bind", link.Error.None, bind_err)}
	bound_id, private_route, _, _, route_err := link.launch_info(&plan)
	if route_err != .None {return fail(s, "launch.route", link.Error.None, route_err)}
	if !same(s, "launch.bound_identity", id, bound_id) ||
	   !same(s, "launch.projection.present", private_route, custody.projection) {return false}
	if id.schema == .Frozen_Handoff {return true}
	if !private_route {return replay(s.path, rows, allocator, start)}
	return replay_companion(s, &plan, id, rows, allocator, custody)
}

@(private)
replay_companion :: proc(s: Site, plan: ^link.Plan, id: link.Identity, rows: []Row, allocator: mem.Allocator,
                         custody: ^Launch_Custody) -> bool {
	slash := strings.last_index_byte(s.path, '/')
	if slash <= 0 {return fail(s, "launch.output", "absolute trace directory", s.path)}
	output := s.path[:slash]
	now, clock_error := link.now_ms()
	if clock_error != .None {return fail(s, "launch.clock", link.Error.None, clock_error)}
	limit := plan.projection.end - link.STEP_MS
	end, deadline_error := link.ordinary_end(now, limit)
	if deadline_error != .None {return fail(s, "launch.deadline", link.Error.None, deadline_error)}
	logs: link.Diagnostic_Logs
	fds, err := link.create_diagnostics(&logs, output, end)
	cut := link.First_Cut{field = "diagnostics"}
	client: link.Client
	if err == .None {
		cut.field = "launch.open"
		err = link.open(&client, plan, fds, allocator)
		if client.projection_consumed {custody.projection = false}
		if err == .None && !client.projection_consumed {err = .State}
	}
	if err == .None {
		cut = {}
		err = exchange_rows(s, &client, id.schema, rows, &cut)
	}
	// Close and diagnostics share an absolute deadline. Only the abort
	// path can use the final reserved part of the sealed budget.
	now, clock_error = link.now_ms()
	if clock_error == .None {
		if err == .None {
			close_end, end_error := link.ordinary_end(now, limit)
			clock_error = end_error
			if end_error == .None {end = close_end}
		} else if abort_end, abort_error := link.ordinary_end(now, plan.projection.end); abort_error == .None {
			end = abort_end
		}
	}
	if err == .None {err = clock_error}
	if err == .None {err = link.finish(&client)}
	report := finish_companion(s, &logs, &client, id, output, end, err, &cut, custody)
	return same(s, "transport.complete", link.Error.None, report)
}

@(private)
finish_companion :: proc(s: Site, logs: ^link.Diagnostic_Logs, client: ^link.Client, id: link.Identity,
                         output: string, end: u64, first: link.Error, cut: ^link.First_Cut,
                         custody: ^Launch_Custody) -> link.Error {
	if first != .None {_ = link.abort(client)}
	cleanup: [2]link.Error
	count := close_launch(s, custody, &cleanup)
	return link.finish_diagnostics(logs, client, id, output, end, first,
		cut if cut.field != "" else nil, cleanup[:count])
}

@(private)
exchange_rows :: proc(s: Site, client: ^link.Client, schema: link.Schema, rows: []Row, first: ^link.First_Cut) -> link.Error {
	prior: Projection
	prior_cut: Native_Cut
	for row, i in rows {
		at := Site{s.path, i}
		request_buf: [128]u8
		request, valid := request_body(request_buf[:], row)
		if !valid {first^ = {row = u32(i), field = "request.operands"}; return .Frame}
		now, err := link.now_ms()
		if err != .None {return err}
		end, er := link.ordinary_end(now, max(u64))
		if er != .None {return er}
		body: []u8
		// This fixture issues only the short, bracketed 3,000 ms worker
		// deadline. The ordinary budget covers its natural expiry.
		body, err = link.exchange(client, u32(i), request, end)
		if err != .None {
			first^ = {row = u32(i), field = "transport.exchange"}
			if err == .Remote {
				c := link.Cursor{data = body}
				_ = link.take(&c, 36)
				remote_cut := link.get_be(&c, u16)
				fields := [?]string{"", "fixture", "spawn", "store", "sync", "ack", "child", "action"}
				if remote_cut == 0 || int(remote_cut) >= len(fields) {return .Frame}
				first.field = fields[remote_cut]
				first.remoteError = link.get_i64(&c)
				_ = link.get_be(&c, u32)
				if !link.exact(&c) {return .Frame}
			}
			return err
		}
		actual: Projection
		raw: Native_Cut
		if !decode_reply(at, body, &prior if i != 0 else nil, row, &raw, &actual, schema) ||
		   !check_native_cut(at, row, actual, &raw, prior_cut) {
			first^ = {row = u32(i), field = "transport.observation"}
			return .Frame
		}
		prior, prior_cut = actual, raw
		if err = link.checkpoint(client); err != .None {return err}
	}
	return .None
}

@(private)
check_native_cut :: proc(s: Site, row: Row, actual: Projection, raw: ^Native_Cut, previous: Native_Cut) -> bool {
	if !same(s, "native.named", actual.disk, raw.named) ||
	   !same(s, "native.saved", actual.durable, raw.saved) ||
	   !same(s, "native.named.present", true, raw.named_image != {}) ||
	   !same(s, "native.saved.present", true, raw.saved_image != {}) {
		return false
	}
	if !same(s, "native.named.digest", link.digest(raw.named_bytes[:]), raw.named_image) ||
	   !same(s, "native.saved.digest", link.digest(raw.saved_bytes[:]), raw.saved_image) ||
	   !check_slot_bytes(s, raw.named_bytes[:], raw.named) ||
	   !check_slot_bytes(s, raw.saved_bytes[:], raw.saved) ||
	   !same(s, "native.sync.total", raw.sync_count, previous.sync_count+raw.new_syncs) ||
	   !same(s, "native.ack.total", raw.ack_count, previous.ack_count+raw.new_acks) {return false}
	if !row.dispatched {
		unchanged := previous
		unchanged.new_syncs, unchanged.new_acks = 0, 0
		unchanged.syncs, unchanged.acks = {}, {}
		return same(s, "native.stutter", unchanged, raw^)
	}
	#partial switch row.event.op {
	case .spawn:
		if actual.phase == .Active {
			return same(s, "native.spawn.identity", true, raw.pid > 1 && raw.birth != 0 &&
				raw.ticket == actual.ticket && raw.generation == actual.generation) &&
				same(s, "native.spawn.deadline", true, raw.before != 0 &&
					raw.before <= raw.after && raw.after < raw.deadline)
		}
	case .frame:
		if row.event.result == .Prepared || row.event.result == .Confirmed {
			return same(s, "native.frame.syncs", u32(1), raw.new_syncs) &&
				same(s, "native.frame.stage", u16(1), raw.syncs[0].stage) &&
				same(s, "native.frame.unsent", u32(0), raw.new_acks)
		}
	case .persist:
		if row.event.arg == "broken" {
			return same(s, "native.persist.failed", true, raw.failed) &&
				same(s, "native.persist.channel_closed", true, raw.channel_closed) &&
				same(s, "native.persist.saved_predecessor", previous.saved_image, raw.saved_image) &&
				same(s, "native.persist.no_ack", u32(0), raw.new_acks) &&
				same(s, "native.persist.restored", raw.fault_installed, raw.fault_restored)
		}
	case .enterKey:
		return same(s, "native.key.lock", row.event.result == .Locked, raw.store_locked)
	case .childFailure:
		c := raw.callback
		return same(s, "native.callback.complete", true, raw.child_exited && c[1] == 1 && c[2] != 0 &&
			c[3] >= c[2] && c[4] == 0 && c[5] == raw.pid && c[6] == raw.birth &&
			c[7] == raw.ticket && c[8] == raw.generation && c[9] == raw.deadline)
	}
	return true
}

@(private)
check_slot_bytes :: proc(s: Site, image: []byte, phase: Disk) -> bool {
	if len(image) != size_of(wh.Desktop_Slot_Record) {
		return fail(s, "native.record.size", size_of(wh.Desktop_Slot_Record), len(image))
	}
	record: wh.Desktop_Slot_Record
	copy((cast(^[size_of(record)]u8)&record)[:], image)
	return same(s, "native.record.magic", wh.DESKTOP_MAGIC, record.magic) &&
		same(s, "native.record.version", wh.DESKTOP_VERSION, record.version) &&
		same(s, "native.record.phase", int(phase)+int(wh.Desktop_Slot_Phase.Idle), int(record.phase)) &&
		same(s, "native.record.slot", true, record.slot < wh.DESKTOP_SLOTS) &&
		same(s, "native.record.lifetime", true, record.lifetime.inode != 0) &&
		same(s, "native.record.seal", link.digest(image[:offset_of(wh.Desktop_Slot_Record, checksum)]), record.checksum)
}
