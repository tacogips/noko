#+build darwin
package handoff

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sys/posix"
import app "../../../../odin/appmodel"
import owner "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
import x "../../../../odin/instanceexecution"

import store "../../../../odin/instances"
import wh "../../../../odin/workerhost"

check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	context.allocator = allocator
	s := Site{path, 0}
	scratch: virtual.Arena
	if err := virtual.arena_init_growing(&scratch); err != nil {
		return fail(s, "trace.workspace", "arena", err)
	}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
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
			if !dispatch(s, &f, row.dispatched, stimulus(row.event), &last) ||
			   !compare_event(s, "last", row.event, last) {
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
