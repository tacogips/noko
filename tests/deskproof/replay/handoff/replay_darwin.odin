#+build darwin
package handoff

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sys/posix"
import app "../../../../odin/appmodel"
import owner "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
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
	rows := decode_trace(s, data, allocator) or_return
	defer delete(rows, allocator)
	return replay(path, rows, allocator)
}

@(private)
stimulus :: proc(e: Event) -> Stimulus {
	return {op = e.op, arg = e.arg, key = e.key, review = e.input if e.op == .review else {}}
}

@(private)
replay :: proc(path: string, rows: []Row, allocator: mem.Allocator) -> bool {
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
	passed := open_fixture(s, &f, home, virtual.arena_allocator(&workspace))
	if passed {
		for row, i in rows {
			s.step = i
			// Deliberately pass only the action operands to production.
			// Observed results and advertised post-state remain comparison data.
			got, ok := apply(s, &f, stimulus(row.event))
			if !ok || !compare_event(s, "last", row.event, got) {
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
next_session :: proc(data: rawptr, view: ^store.Key_View) -> store.Change {
	(^u64)(data)^ = view.next
	return {}
}

@(private)
observe :: proc(s: Site, f: ^Fixture) -> (Projection, bool) {
	if !same(s, "offer.start.calls", 0, f.offer_starts) {return {}, false}
	slot_index := max(0, f.slot)
	disk, disk_status := wh.desktop_slot_read(f.dir, u8(slot_index))
	if !same(s, "disk.read", wh.Desktop_Slot_Read.Valid, disk_status) {return {}, false}
	if !same(s, "disk.phase", wh.Desktop_Slot_Phase.Idle, disk.phase) ||
	   !same(s, "disk.child", i32(0), disk.child) ||
	   !same(s, "disk.ticket", u64(0), disk.ticket) ||
	   !same(s, "disk.generation", u64(0), disk.generation) ||
	   !same(s, "disk.binding", wh.Desktop_Binding{}, disk.binding) {return {}, false}
	b := f.target.binding
	pin := store.Root_Pin{b.root.device, b.root.inode}
	next: u64
	err := store.execution_transact(store_target(f), IDENTITY, false, &pin, &next, next_session)
	if !same(s, "store.next.read", store.Error.None, err) {return {}, false}
	observed := owner.desktop_owner_observe(f.owner)
	projection := Projection{
		phase = f.phase, mode = projection_mode(f.review.choice.mode),
		status = f.status, owner = owner.desktop_stamp_valid(observed), live = observed == f.stamp,
		offer = jobs.offer_snapshot(&f.table, f.stamp).serial,
		serial = f.table.offer_serial, ticket = f.taken.serial,
		generation = disk.generation, nextSession = next,
		frozen = f.binding, actual = f.binding, reviewed = f.approved,
	}
	if f.peer_tickets != 0 {
		for row in jobs.snapshot(&f.table, f.stamp) {
			if row.busy && row.ticket > 0 && row.ticket <= f.peer_tickets {
				projection.peer = .Full
			} else {
				projection.peer = .None
				break
			}
		}
	}
	if f.table.last_ticket < f.peer_tickets {
		return {}, fail(s, "launch.last_ticket", f.peer_tickets, f.table.last_ticket)
	}
	projection.lastTicket = f.table.last_ticket - f.peer_tickets
	if f.slot >= 0 {
		view := jobs.snapshot(&f.table, f.stamp)[f.slot]
		projection.blocked, projection.reaped, projection.orphan = view.blocked, view.reaped, view.orphan_exited
		if !same(s, "slot.pid", i32(0), view.pid) ||
		   !same(s, "slot.run", app.Run_Reference{}, view.outcome.run) {return {}, false}
	}
	return projection, true
}
