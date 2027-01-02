#+build darwin
package handoff

import "core:fmt"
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
	history: History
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
			first^ = {row = u32(i), occurrence = u32(i), field = "transport.exchange"}
			if err == .Remote {
				c := link.Cursor{data = body}
				_ = link.take(&c, 36)
				remote_cut := link.get_be(&c, u16)
				fields := [?]string{"", "fixture", "spawn", "store", "sync", "ack", "child", "action",
					"operation.unavailable", "native.selection", "native.spawn", "native.store", "native.sync",
					"native.ack", "native.child", "native.wait"}
				if remote_cut == 0 || int(remote_cut) >= len(fields) {return .Frame}
				first.field = fields[remote_cut]
				first.remoteError = link.get_i64(&c)
				cleanup := link.get_be(&c, u32)
				if cleanup != 0 {fmt.eprintfln("handoff step=%d remote cleanup=%d", i, cleanup)}
				if !link.exact(&c) {return .Frame}
			}
			return err
		}
		reply: Native_Reply
		first^ = {row = u32(i), occurrence = u32(i)}
		if !decode_reply(at, body, first, &reply, schema) {return .Frame}
		native_ok := check_native_cut(at, &reply, &prior_cut, history, first)
		if !native_ok {return .Frame}
		if i != 0 && !compare_projection_cut(at, "before", prior, reply.previous, first) {return .Frame}
		if !precise(at, first, "last.op", row.event.op, reply.event.op) ||
		   !precise(at, first, "last.arg", row.event.arg, reply.event.arg) ||
		   !precise(at, first, "last.key", row.event.key, reply.event.key) ||
		   !precise(at, first, "last.input", row.event.input, reply.event.input) ||
		   !precise(at, first, "last.result", row.event.result, reply.event.result) {return .Frame}

		if !same(at, "dispatched", row.dispatched, reply.dispatched) {
			first.field = "dispatched"
			return .Frame
		}
		if schema == .Current {
			history = native_history(history, prior, &reply)
			if !same(at, "history.native", history, reply.history) ||
			   !same(at, "history.itf", row.history, reply.history) {
				first.field = "history"
				return .Frame
			}
		}
		if !compare_projection_cut(at, "s", row.after, reply.after, first) {return .Frame}
		prior, prior_cut = reply.after, reply.actual
		prior_cut.syncs, prior_cut.acks = {}, {}
		if err = link.checkpoint(client); err != .None {
			first.field = "transport.checkpoint"
			return err
		}
	}
	first^ = {}
	return .None
}

@(private = "file")
native_history :: proc(prior: History, before: Projection, reply: ^Native_Reply) -> History {
	if !reply.after.physical {return {}}
	h := prior
	h.prevFailure, h.prevResult = before.childFailure, before.childResult
	if !reply.dispatched {return h}
	e := &reply.event
	cut := &reply.actual
	#partial switch e.op {
	case .frame:
		if e.result == .Prepared && cut.temp.phase == .Prepared {h.exchange = .Prepare}
		if e.result == .Confirmed && cut.temp.phase == .Confirmed {h.exchange = .Reserved}
	case .receive:
		if e.result == .Received &&
		   (h.exchange == .Prepare && cut.receipt || h.exchange == .Reserved && cut.start_receipt) {h.exchange = .None}
	case .loss, .persist, .queueFailed:
		if h.expected == .None && (e.op != .persist || e.arg == "broken" && cut.failed) {
			h.expected = .AdmissionInterrupted if h.exchange == .Prepare else .Indeterminate
		}
	}
	return h
}

@(private = "file")
precise :: proc(s: Site, first: ^link.First_Cut, field: string, want, got: $T, occurrence: u32 = max(u32)) -> bool {
	if want == got {return true}
	first.field = field
	if occurrence != max(u32) {first.occurrence = occurrence}
	return fail(s, field, want, got)
}

@(private = "file")
compare_projection_cut :: proc(s: Site, part: string, want, got: Projection, first: ^link.First_Cut) -> bool {
	if want == got {return true}
	if want.phase != got.phase {return precise(s, first, fmt.tprintf("%s.phase", part), want.phase, got.phase)}
	if want.child != got.child {return precise(s, first, fmt.tprintf("%s.child", part), want.child, got.child)}
	if want.disk != got.disk {return precise(s, first, fmt.tprintf("%s.disk", part), want.disk, got.disk)}
	if want.durable != got.durable {return precise(s, first, fmt.tprintf("%s.durable", part), want.durable, got.durable)}
	if want.pending != got.pending {return precise(s, first, fmt.tprintf("%s.pending", part), want.pending, got.pending)}
	if want.ack != got.ack {return precise(s, first, fmt.tprintf("%s.ack", part), want.ack, got.ack)}
	if want.visible != got.visible {return precise(s, first, fmt.tprintf("%s.visible", part), want.visible, got.visible)}
	if want.premature != got.premature {return precise(s, first, fmt.tprintf("%s.premature", part), want.premature, got.premature)}
	if want.committed != got.committed {return precise(s, first, fmt.tprintf("%s.committed", part), want.committed, got.committed)}
	if want.offer != got.offer {return precise(s, first, fmt.tprintf("%s.offer", part), want.offer, got.offer)}
	if want.serial != got.serial {return precise(s, first, fmt.tprintf("%s.serial", part), want.serial, got.serial)}
	if want.ticket != got.ticket {return precise(s, first, fmt.tprintf("%s.ticket", part), want.ticket, got.ticket)}
	if want.lastTicket != got.lastTicket {return precise(s, first, fmt.tprintf("%s.lastTicket", part), want.lastTicket, got.lastTicket)}
	if want.generation != got.generation {return precise(s, first, fmt.tprintf("%s.generation", part), want.generation, got.generation)}
	if want.nextSession != got.nextSession {return precise(s, first, fmt.tprintf("%s.nextSession", part), want.nextSession, got.nextSession)}
	if want.mode != got.mode {return precise(s, first, fmt.tprintf("%s.mode", part), want.mode, got.mode)}
	if want.frozen != got.frozen {return precise(s, first, fmt.tprintf("%s.frozen", part), want.frozen, got.frozen)}
	if want.actual != got.actual {return precise(s, first, fmt.tprintf("%s.actual", part), want.actual, got.actual)}
	if want.reviewed != got.reviewed {return precise(s, first, fmt.tprintf("%s.reviewed", part), want.reviewed, got.reviewed)}
	if want.owner != got.owner {return precise(s, first, fmt.tprintf("%s.owner", part), want.owner, got.owner)}
	if want.live != got.live {return precise(s, first, fmt.tprintf("%s.live", part), want.live, got.live)}
	if want.stop != got.stop {return precise(s, first, fmt.tprintf("%s.stop", part), want.stop, got.stop)}
	if want.exited != got.exited {return precise(s, first, fmt.tprintf("%s.exited", part), want.exited, got.exited)}
	if want.locked != got.locked {return precise(s, first, fmt.tprintf("%s.locked", part), want.locked, got.locked)}
	if want.uncertain != got.uncertain {return precise(s, first, fmt.tprintf("%s.uncertain", part), want.uncertain, got.uncertain)}
	if want.blocked != got.blocked {return precise(s, first, fmt.tprintf("%s.blocked", part), want.blocked, got.blocked)}
	if want.retryable != got.retryable {return precise(s, first, fmt.tprintf("%s.retryable", part), want.retryable, got.retryable)}
	if want.reaped != got.reaped {return precise(s, first, fmt.tprintf("%s.reaped", part), want.reaped, got.reaped)}
	if want.orphan != got.orphan {return precise(s, first, fmt.tprintf("%s.orphan", part), want.orphan, got.orphan)}
	if want.peer != got.peer {return precise(s, first, fmt.tprintf("%s.peer", part), want.peer, got.peer)}
	if want.reserved != got.reserved {return precise(s, first, fmt.tprintf("%s.reserved", part), want.reserved, got.reserved)}
	if want.abandoned != got.abandoned {return precise(s, first, fmt.tprintf("%s.abandoned", part), want.abandoned, got.abandoned)}
	if want.mkdir != got.mkdir {return precise(s, first, fmt.tprintf("%s.mkdir", part), want.mkdir, got.mkdir)}
	if want.started != got.started {return precise(s, first, fmt.tprintf("%s.started", part), want.started, got.started)}
	if want.issued != got.issued {return precise(s, first, fmt.tprintf("%s.issued", part), want.issued, got.issued)}
	if want.winner != got.winner {return precise(s, first, fmt.tprintf("%s.winner", part), want.winner, got.winner)}
	if want.loss != got.loss {return precise(s, first, fmt.tprintf("%s.loss", part), want.loss, got.loss)}
	if want.status != got.status {return precise(s, first, fmt.tprintf("%s.status", part), want.status, got.status)}
	if want.physical != got.physical {return precise(s, first, fmt.tprintf("%s.physical", part), want.physical, got.physical)}
	if want.takenSerial != got.takenSerial {return precise(s, first, fmt.tprintf("%s.takenSerial", part), want.takenSerial, got.takenSerial)}
	if want.takenKey != got.takenKey {return precise(s, first, fmt.tprintf("%s.takenKey", part), want.takenKey, got.takenKey)}
	if want.offerKey != got.offerKey {return precise(s, first, fmt.tprintf("%s.offerKey", part), want.offerKey, got.offerKey)}
	if want.hubCounter != got.hubCounter {return precise(s, first, fmt.tprintf("%s.hubCounter", part), want.hubCounter, got.hubCounter)}
	if want.keyHeld != got.keyHeld {return precise(s, first, fmt.tprintf("%s.keyHeld", part), want.keyHeld, got.keyHeld)}
	if want.sendCut != got.sendCut {return precise(s, first, fmt.tprintf("%s.sendCut", part), want.sendCut, got.sendCut)}
	if want.fileSynced != got.fileSynced {return precise(s, first, fmt.tprintf("%s.fileSynced", part), want.fileSynced, got.fileSynced)}
	if want.childFailure != got.childFailure {return precise(s, first, fmt.tprintf("%s.childFailure", part), want.childFailure, got.childFailure)}
	if want.childResult != got.childResult {return precise(s, first, fmt.tprintf("%s.childResult", part), want.childResult, got.childResult)}
	if want.pid != got.pid {return precise(s, first, fmt.tprintf("%s.pid", part), want.pid, got.pid)}
	if want.birth != got.birth {return precise(s, first, fmt.tprintf("%s.birth", part), want.birth, got.birth)}
	if want.waited != got.waited {return precise(s, first, fmt.tprintf("%s.waited", part), want.waited, got.waited)}
	if want.elapsed != got.elapsed {return precise(s, first, fmt.tprintf("%s.elapsed", part), want.elapsed, got.elapsed)}
	if want.termSent != got.termSent {return precise(s, first, fmt.tprintf("%s.termSent", part), want.termSent, got.termSent)}
	if want.killSent != got.killSent {return precise(s, first, fmt.tprintf("%s.killSent", part), want.killSent, got.killSent)}
	return true
}

@(private)
check_native_cut :: proc(s: Site, reply: ^Native_Reply, previous: ^Native_Cut, history: History, first: ^link.First_Cut) -> bool {
	pre, raw := &reply.before, &reply.actual
	state := &reply.after
	e := &reply.event
	if !check_sample(s, first, raw) {return false}
	if s.step != 0 {
		if !check_sample(s, first, pre) ||
		   !precise(s, first, "native.before.clock", true, previous.store_at <= pre.store_start && pre.store_at <= raw.store_start) ||
		   !precise(s, first, "native.before.sync_total", previous.sync_count, pre.sync_count) ||
		   !precise(s, first, "native.before.ack_total", previous.ack_count, pre.ack_count) ||
		   !precise(s, first, "native.before.no_hooks", true, pre.new_syncs == 0 && pre.new_acks == 0) ||
		   !precise(s, first, "native.before.records", true, previous.named == pre.named && previous.saved == pre.saved && previous.temp == pre.temp) ||
		   !precise(s, first, "native.before.store", true, same_store(previous, pre)) ||
		   !precise(s, first, "native.before.identity", true, previous.wire == pre.wire && pre.store_pin == raw.store_pin) ||
		   !precise(s, first, "native.before.channel", true,
			previous.outgoing == pre.outgoing && previous.incoming == pre.incoming && previous.child_wire == pre.child_wire &&
			previous.sending == pre.sending && previous.channel_closed == pre.channel_closed &&
			previous.ack_phase == pre.ack_phase && previous.read_at == pre.read_at && previous.write_at == pre.write_at) ||
		   !precise(s, first, "native.before.publication", true, previous.internal == pre.internal && previous.public == pre.public) ||
		   !precise(s, first, "native.before.report", true, !previous.report_ready ||
			pre.report_ready && previous.result == pre.result && previous.callback == pre.callback &&
			previous.result_pin == pre.result_pin && previous.completion_pin == pre.completion_pin &&
			previous.exit_pid == pre.exit_pid && previous.exit_status == pre.exit_status) {
			return false
		}
	}
	if !precise(s, first, "native.named", state.disk, raw.named.phase) ||
	   !precise(s, first, "native.saved", state.durable, raw.saved.phase) ||
	   !precise(s, first, "native.selection", true,
		raw.offer == state.offer && raw.serial == state.serial && raw.allocated == state.ticket &&
		(!state.physical || raw.offer_key == state.offerKey && raw.hub == state.hubCounter &&
			raw.taken == state.takenSerial && raw.taken_key == state.takenKey)) ||
	   !precise(s, first, "native.sync.total", pre.sync_count+raw.new_syncs, raw.sync_count) ||
	   !precise(s, first, "native.ack.total", pre.ack_count+raw.new_acks, raw.ack_count) ||
	   !precise(s, first, "native.wait.flags", true,
		raw.public_reaped == state.reaped && raw.blocked == state.blocked && raw.orphan == state.orphan &&
		raw.uncertain == state.uncertain) {return false}

	// The separate fresh probe must agree at stopped cuts. Expiry can
	// release the child between samples. Preserve both observations and
	// the original projection for comparison with the ITF.
	if state.physical && e.op != .loss && e.op != .childFailure &&
	   !precise(s, first, "native.store.held", state.keyHeld, raw.store_locked) {return false}
	if !reply.dispatched {
		return precise(s, first, "native.stutter", true, raw.wire == pre.wire && raw.named == pre.named &&
			raw.saved == pre.saved && raw.internal == pre.internal && raw.public == pre.public &&
			raw.new_syncs == 0 && raw.new_acks == 0 && same_store(pre, raw))
	}
	if e.op != .init && e.op != .review && e.op != .reserve &&
	   (!precise(s, first, "native.store.bytes", true, same_store(pre, raw)) ||
	    !precise(s, first, "native.store.view", pre.store_view_at, raw.store_view_at)) {return false}
	if !precise(s, first, "native.receipt.continuity", true, receipt_continuity(previous, pre) && receipt_continuity(pre, raw)) {
		return false
	}
	// These cuts cannot publish. Spawn and the flushing of Start_Ack
	// are the existing positive publication boundaries.
	#partial switch e.op {
	case .offerPublish, .offerSuccessor, .offerTake, .offerTakeExact, .offerInvalidate, .offerInvalidateExact,
	     .allocateTicket, .review, .enterKey, .frame, .persist, .beforeQueue, .queue, .receive, .reserve, .childFailure:
		if e.result != .Acknowledged &&
		   !precise(s, first, "native.public.unchanged", pre.public, raw.public) {return false}
		if e.arg != "broken" && e.result != .Acknowledged &&
		   !precise(s, first, "native.internal.unchanged", pre.internal, raw.internal) {return false}
	case .spawn:
		if state.phase == .Active &&
		   (!precise(s, first, "native.spawn.internal", Status.Pending, raw.internal) ||
		    !precise(s, first, "native.spawn.public", Status.Pending, raw.public)) {return false}
	}
	if e.op != .spawn && e.op != .exit &&
	   !precise(s, first, "native.wire.continuity", true, pre.wire == raw.wire) {return false}

	syncs, acks: u32
	stage, phase: u16
	ack: u8
	#partial switch e.op {
	case .init: syncs, stage, phase = 4*wh.DESKTOP_SLOTS, 1, 1
	case .spawn:
		if state.phase == .Active {
			syncs, stage, phase = 4, 1, 2
			if !precise(s, first, "native.spawn.pid", true, raw.pid > 1 && raw.birth != 0) ||
			   !precise(s, first, "native.spawn.ticket", state.ticket, raw.ticket) ||
			   !precise(s, first, "native.spawn.generation", state.generation, raw.generation) ||
			   !precise(s, first, "native.spawn.deadline", true, raw.before != 0 &&
				raw.before <= raw.after && raw.after < raw.deadline) ||
			   !precise(s, first, "native.spawn.intent", true, raw.outgoing.phase == .Intent &&
				raw.outgoing.record == raw.wire && raw.named == raw.saved) {return false}
		}
	case .frame:
		if e.result == .Prepared || e.result == .Confirmed || e.result == .Acknowledged {
			syncs, stage = 1, 1
			phase = 3 if e.result == .Prepared else (4 if e.result == .Confirmed else 5)
			child_phase := wh.Desktop_Phase.Prepare if e.result == .Prepared else (.Reserved if e.result == .Confirmed else .Admitted)
			if !precise(s, first, "native.frame.incoming", true,
				raw.child_wire.phase == child_phase && raw.child_wire.record == raw.wire) ||
			   !precise(s, first, "native.frame.predecessor", true, raw.named == pre.named && raw.saved == pre.saved) ||
			   !precise(s, first, "native.frame.candidate", true,
				raw.temp.pin.inode != 0 && u16(raw.temp.phase)+1 == phase && raw.temp.pin != raw.named.pin) ||
			   !precise(s, first, "native.frame.authority", true, raw.hook_at > 0 && raw.hook_at < raw.deadline) {return false}
		}
	case .persist:
		phase = u16(pre.temp.phase)+1 if pre.temp.pin.inode != 0 else u16(pre.named.phase)+1
		switch e.arg {
		case "fileSync":
			syncs, stage = 1, 2
			if !precise(s, first, "native.file_sync.images", true,
				raw.named == pre.named && raw.saved == pre.saved && raw.temp == pre.temp) {return false}
		case "rename":
			syncs, stage = 1, 3
			if !state.physical {syncs, stage = 2, 2}
			if pre.temp.pin.inode != 0 &&
			   !precise(s, first, "native.rename.image", true, pre.temp.pin == raw.named.pin) {return false}
		case "directorySync":
			syncs, stage = 1, 4
			acks = 1 if e.result == .Prepared || e.result == .Confirmed else 0
			ack = 3 if e.result == .Prepared else 5
			if !precise(s, first, "native.directory.saved", true, raw.named == raw.saved && pre.named == raw.named) {return false}
		case "broken":
			syncs, stage = 1, 2
			if raw.directory_errno != 0 {syncs, stage = 1, 4}
			if !precise(s, first, "native.persist.failed", true, raw.failed) ||
			   !precise(s, first, "native.persist.channel_closed", true, raw.channel_closed) ||
			   !precise(s, first, "native.persist.saved_predecessor", true, raw.saved == pre.saved) ||
			   !precise(s, first, "native.persist.restored", true, raw.fault_installed && raw.fault_restored) {return false}
		case: return precise(s, first, "native.persist.cut", "observed persistence operation", e.arg)
		}
	case .flush:
		acks = 1
		ack = 3 if e.arg == "PreparedQueued" else 5
		if !precise(s, first, "native.flush.channel", true, pre.sending && !raw.sending && raw.ack_phase == 0) {return false}
	case .beforeQueue:
		if !precise(s, first, "native.send.precondition", true, !raw.sending && raw.ack_phase == 0 && !raw.channel_closed &&
			raw.saved.phase == (.Prepared if e.arg == "Prepared_Ack" else .Confirmed)) {return false}
	case .queue:
		ack = 3 if e.arg == "Prepared_Ack" else 5
		if !precise(s, first, "native.queue.channel", true, !pre.sending && raw.sending && raw.ack_phase == ack &&
			raw.outgoing.record == raw.wire && raw.outgoing.phase == (.Prepared_Ack if ack == 3 else .Start_Ack)) {return false}
	case .receive:
		if !precise(s, first, "native.receive.marker", true, (raw.receipt && raw.store_locked if e.arg == "PreparedFlushed" else raw.start_receipt)) {return false}
	case .reserve:
		if !precise(s, first, "native.reserve.store", true, raw.reservation && raw.store_view_at >= pre.store_at && raw.store_next == 2 &&
			raw.rows == 1 && raw.session == state.actual.session && raw.starting && !raw.store_locked && raw.run_absent && !same_store(pre, raw)) {return false}
	case .loss:
		if e.arg == "expiry" &&
		   !precise(s, first, "native.loss.deadline", true, raw.hook_at < raw.deadline &&
			raw.lost_at == raw.deadline && raw.store_start >= raw.deadline &&
			(pre.store_locked || pre.store_at >= raw.deadline)) {return false}
	case .childFailure:
		if !check_callback(s, first, raw, history.expected) {return false}
		class := Failure.Indeterminate if string(raw.result[:raw.result_size]) == "true/Starting/1/Indeterminate" else .AdmissionInterrupted
		if !precise(s, first, "native.callback.class", class, state.childResult) ||
		   !precise(s, first, "native.callback.event", Result.Indeterminate if class == .Indeterminate else .AdmissionInterrupted,
			e.result) {return false}
	}
	if !precise(s, first, "native.sync.delta", syncs, raw.new_syncs) ||
	   !precise(s, first, "native.ack.delta", acks, raw.new_acks) {return false}
	if syncs == 0 && e.op != .exit &&
	   !precise(s, first, "native.records.unchanged", true,
		pre.named == raw.named && pre.saved == raw.saved && pre.temp == raw.temp) {return false}
	last_at := pre.store_at
	for &cut, i in raw.syncs[:raw.new_syncs] {
		occurrence := pre.sync_count+u32(i)
		want_stage := u16((int(stage)-1+i)%4+1)
		slot := u8(i/4) if e.op == .init else raw.slot
		predecessor := u16(0 if e.op == .init else (1 if e.op == .spawn else (2 if phase == 5 else phase-1)))
		named := phase if want_stage >= 3 else predecessor
		if !precise(s, first, "native.sync.slot", slot, cut.slot, occurrence) ||
		   !precise(s, first, "native.sync.phase", phase, cut.phase, occurrence) ||
		   !precise(s, first, "native.sync.stage", want_stage, cut.stage, occurrence) ||
		   !precise(s, first, "native.sync.named", named, image_tag(&cut.named), occurrence) ||
		   !precise(s, first, "native.sync.saved", predecessor, image_tag(&cut.saved), occurrence) ||
		   !precise(s, first, "native.sync.clock", true, last_at <= cut.at && cut.at <= raw.store_start, occurrence) {
			return false
		}
		if cut.named.pin.inode != 0 && !check_slot_bytes(s, first, "native.sync.named_image", &cut.named, slot, &raw.wire, occurrence) {return false}
		if cut.saved.pin.inode != 0 && !check_slot_bytes(s, first, "native.sync.saved_image", &cut.saved, slot, &raw.wire, occurrence) {return false}
		probe_pin := link.Pin{} if e.op == .init else raw.store_pin
		if !precise(s, first, "native.sync.store_pin", true, probe_pin == cut.probe_pin, occurrence) {return false}
		// The lock may release across the recorded deadline. A fresh probe
		// from an earlier hook remains ordered evidence through that edge.
		if e.op != .init && state.physical && cut.at < raw.deadline && state.loss == .None &&
		   !precise(s, first, "native.sync.store_lock", state.keyHeld, cut.probe_errno != 0, occurrence) {return false}
		expected_errno := raw.file_errno if want_stage == 2 else (raw.directory_errno if want_stage == 4 else 0)
		if !precise(s, first, "native.sync.errno", expected_errno, cut.errno, occurrence) {return false}
		last_at = cut.at
	}
	for cut, i in raw.acks[:raw.new_acks] {
		occurrence := pre.ack_count+u32(i)
		if !precise(s, first, "native.ack.slot", raw.slot, cut.slot, occurrence) ||
		   !precise(s, first, "native.ack.phase", ack, cut.phase, occurrence) ||
		   !precise(s, first, "native.ack.flushed", e.op == .flush, cut.sent, occurrence) ||
		   !precise(s, first, "native.ack.clock", true, last_at <= cut.at && cut.at <= raw.store_start, occurrence) {return false}
		last_at = cut.at
	}
	return true
}

@(private = "file")
image_tag :: proc(image: ^Native_Slot) -> u16 {
	return u16(image.phase)+1 if image.pin.inode != 0 else 0
}

@(private = "file")
same_store :: proc(a, b: ^Native_Cut) -> bool {
	return a.store_length == b.store_length && a.store_digest == b.store_digest && a.store_image_pin == b.store_image_pin && a.store_inline == b.store_inline
}

@(private = "file")
receipt_continuity :: proc(a, b: ^Native_Cut) -> bool {
	return (!a.receipt || b.receipt && a.receipt_pin == b.receipt_pin) &&
		(!a.reservation || b.reservation && a.reservation_pin == b.reservation_pin) &&
		(!a.start_receipt || b.start_receipt && a.start_receipt_pin == b.start_receipt_pin)
}

@(private)
check_sample :: proc(s: Site, first: ^link.First_Cut, raw: ^Native_Cut) -> bool {
	if !precise(s, first, "native.store.clock", true, raw.store_start > 0 && raw.store_at >= raw.store_start) ||
	   !precise(s, first, "native.store.pin", true, raw.store_pin.inode != 0 && raw.store_pin.mode == 0o40700 &&
		raw.store_image_pin.inode != 0 && raw.store_image_pin.mode == 0o100600 &&
		raw.store_pin.device == raw.store_image_pin.device && raw.store_pin.uid == raw.store_image_pin.uid) ||
	   !precise(s, first, "native.store.selection", true, raw.store_view_at != 0 && raw.store_view_at <= raw.store_start && raw.selected &&
		raw.selected_revision == raw.revision && raw.selected_instance == raw.instance) {return false}
	if raw.store_length <= len(raw.store_inline) &&
	   !precise(s, first, "native.store.image", true, link.digest(raw.store_inline[:raw.store_length]) == raw.store_digest) {return false}
	if !check_slot_bytes(s, first, "native.named.record", &raw.named, raw.slot, &raw.wire) ||
	   !check_slot_bytes(s, first, "native.saved.record", &raw.saved, raw.slot, &raw.wire) {return false}
	if raw.temp.pin.inode != 0 && !check_slot_bytes(s, first, "native.temp.record", &raw.temp, raw.slot, &raw.wire) {return false}
	for pin in ([3]link.Pin{raw.receipt_pin, raw.reservation_pin, raw.start_receipt_pin}) {
		if pin != {} && !precise(s, first, "native.receipt.pin", true, pin.inode != 0 &&
			pin.uid == raw.store_pin.uid && pin.mode == 0o100600) {return false}
	}
	w := &raw.wire
	if w.child > 1 {
		if !precise(s, first, "native.wire.child", u64(w.child), raw.pid) ||
		   !precise(s, first, "native.wire.birth", w.child_birth, raw.birth) ||
		   !precise(s, first, "native.wire.ticket", w.ticket, raw.ticket) ||
		   !precise(s, first, "native.wire.generation", w.generation, raw.generation) ||
		   !precise(s, first, "native.wire.deadline", w.deadline, raw.deadline) ||
		   !precise(s, first, "native.wire.binding", true, w.grant == raw.grant &&
			w.binding.plan_revision == raw.revision && w.binding.plan_instance == raw.instance &&
			w.binding.store == (wh.Desktop_File{raw.store_pin.device, raw.store_pin.inode})) {return false}
	}
	return true
}

@(private)
check_slot_bytes :: proc(s: Site, first: ^link.First_Cut, field: string, image: ^Native_Slot, slot: u8, wire: ^wh.Desktop_Record, occurrence: u32 = max(u32)) -> bool {
	r := &image.record
	phases := [5]wh.Desktop_Slot_Phase{.Idle, .Intent, .Prepared, .Confirmed, .Acknowledged}
	raw := (cast(^[size_of(r^)]u8)r)[:]
	if !precise(s, first, field, true, image.pin.inode != 0 && image.pin.mode == 0o100600 &&
		r.magic == wh.DESKTOP_MAGIC && r.version == wh.DESKTOP_VERSION && r.slot == slot && r.lifetime.inode != 0 &&
		r.phase == phases[image.phase], occurrence) {return false}
	if !precise(s, first, "native.record.digest", true, image.digest == link.digest(raw), occurrence) ||
	   !precise(s, first, "native.record.checksum", true, r.checksum == link.digest(raw[:offset_of(wh.Desktop_Slot_Record, checksum)]), occurrence) {
		return false
	}
	if r.phase == .Idle {return true}
	want := wh.desktop_slot_record(wire^, r.phase)
	want.checksum = r.checksum
	return precise(s, first, field, true, want == r^, occurrence)
}

@(private)
check_callback :: proc(s: Site, first: ^link.First_Cut, raw: ^Native_Cut, predicted: Failure) -> bool {
	reserved := predicted == .Indeterminate
	if !precise(s, first, "native.callback.prediction", true, reserved || predicted == .AdmissionInterrupted) {return false}
	c := &raw.callback
	return precise(s, first, "native.callback.report", true, raw.report_ready) &&
		precise(s, first, "native.callback.phase", u64(4 if reserved else 2), c[0]) &&
		precise(s, first, "native.callback.session", raw.wire.binding.number, c[1]) &&
		precise(s, first, "native.callback.clock", true, c[2] != 0 && c[2] <= raw.hook_at &&
			c[2] <= c[3] && c[3] >= raw.lost_at && c[3] <= raw.store_at) &&
		precise(s, first, "native.callback.return", u64(0), c[4]) &&
		precise(s, first, "native.callback.identity", true, c[5] == raw.pid && c[6] == raw.birth &&
			c[7] == raw.ticket && c[8] == raw.generation && c[9] == raw.deadline && c[10] == (3 if reserved else 1)) &&
		precise(s, first, "native.callback.pins", true, raw.result_pin.inode != 0 && raw.completion_pin.inode != 0 &&
			raw.result_pin != raw.completion_pin && raw.result_pin.mode == 0o100600 && raw.completion_pin.mode == 0o100600 &&
			raw.result_pin.uid == raw.store_pin.uid && raw.completion_pin.uid == raw.store_pin.uid) &&
		precise(s, first, "native.callback.result", true,
			string(raw.result[:raw.result_size]) == ("true/Starting/1/Indeterminate" if reserved else "false/Starting/0/AdmissionInterrupted")) &&
		precise(s, first, "native.callback.lock_released", false, raw.store_locked) &&
		(!raw.child_exited || precise(s, first, "native.callback.wait", true,
			raw.exit_pid == i64(raw.pid) && raw.exit_status == 1))
}
