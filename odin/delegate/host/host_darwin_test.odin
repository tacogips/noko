#+test
#+build darwin
package delegatehost

import delegate "../"
import delegateagent "../agent"
import dstore "../store"
import "base:intrinsics"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Fixture :: struct {
	root: string,
	host: Host,
}

// A private mode 0700 folder whose drones folder the host makes.
@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture) {
	made, err := os.make_directory_temp("", "delegate-host-*", context.allocator)
	testing.expect(t, err == nil)
	f.root = made
	name := strings.clone_to_cstring(made, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect_value(t, open_root(&f.host, made, context.allocator), dstore.Status.Ok)
}

@(private = "file")
done :: proc(f: ^Fixture) {
	close(&f.host)
	_ = os.remove_all(f.root)
	delete(f.root)
}

@(private = "file")
file_exists :: proc(f: ^Fixture, leaf: string) -> bool {
	path := strings.concatenate({f.host.path, "/", leaf}, context.temp_allocator)
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

// Drives the slot until it runs nothing or limit passes.
@(private = "file")
await :: proc(h: ^Host, slot: ^Slot, limit: time.Duration) -> bool {
	waited := time.tick_now()
	for !tick(h, slot, false) {
		if time.tick_since(waited) >= limit {return false}
		time.sleep(time.Millisecond)
	}
	return true
}

// Deferred right after a start, so it runs before the host closes and while the
// slot the worker borrows is still in scope: ask the turn to stop, join it
// through the tick path, then release the slot.
@(private = "file")
reap :: proc(h: ^Host, slot: ^Slot) {
	for !tick(h, slot, true) {
		time.sleep(time.Millisecond)
	}
	slot_release(h, slot)
}

@(test)
a_refused_launch_is_recorded_and_settled :: proc(t: ^testing.T) {
	f: Fixture
	fixture(t, &f)
	defer done(&f)
	if !f.host.ready {return}
	buffer: [36]u8
	id := new_id(&buffer)
	slot: Slot
	defer reap(&f.host, &slot)
	began := start(&f.host, &slot, id, {
		text = "look", executable = "/nonexistent/agent", home = f.host.path, model = "m",
		topic = "topic:general", agent = .Claude_Code, access = {.Read_Only, .Stated},
		deadline_ms = 60_000,
	})
	if !testing.expect(t, began == .Started || began == .Failed) {return}
	// An unfinished drone has no outcome to inspect.
	if !testing.expect(t, await(&f.host, &slot, 60 * time.Second)) {return}
	testing.expect(t, !slot.used)
	testing.expect_value(t, slot_id(&slot), id)
	testing.expect_value(t, slot.outcome.state, delegate.State.Failed_Error)
	testing.expect(t, slot.outcome.stored)
	testing.expect_value(t, slot.outcome.answer, "")

	view: View
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Ok)
	testing.expect(t, view.found && !view.live)
	testing.expect_value(t, view.state, delegate.State.Failed_Error)
	view_release(&f.host, &view)
	lock := strings.concatenate({"run-", id, ".lock"}, context.temp_allocator)
	testing.expect(t, !file_exists(&f, lock))
	free_all(context.temp_allocator)
}

// A worker that cannot end before it is asked to stop: the barrier that forces
// the timeout path. The bound only keeps a broken test from hanging.
@(private = "file")
Held_Worker :: struct {
	stopped, returned: bool, // atomic
}

@(private = "file")
held_turn :: proc(turn: ^delegateagent.Turn, probe: ^Held_Worker) {
	started := time.tick_now()
	for !intrinsics.atomic_load(&turn.stop) && time.tick_since(started) < 30 * time.Second {
		time.sleep(time.Millisecond)
	}
	intrinsics.atomic_store(&probe.stopped, intrinsics.atomic_load(&turn.stop))
	// Read the borrowed slot once more before leaving it.
	intrinsics.atomic_store(&probe.returned, len(turn.id) == 36)
	intrinsics.atomic_store(&turn.done, true)
}

// A used slot as start leaves it, with the held worker in place of the adapter.
@(private = "file")
start_held :: proc(t: ^testing.T, h: ^Host, slot: ^Slot, id: string, probe: ^Held_Worker) -> bool {
	spec := Spec{text = "look", executable = "/nonexistent/agent", home = h.path, model = "m", topic = "topic:general", agent = .Claude_Code, access = {.Read_Only, .Stated}, deadline_ms = 60_000}
	turn, own, copied := copy_turn(h, id, spec)
	if !testing.expect(t, copied) {return false}
	buffer: [64]u8
	name, named := dstore.run_lock_name(&buffer, id)
	lock: dstore.Lock
	record := dstore.Record {
		id = turn.id, topic = spec.topic, working_dir = turn.working_dir, model = turn.model, agent = spec.agent,
		access = spec.access, started_ms = 1, deadline_ms = spec.deadline_ms,
	}
	locked := named && dstore.lock_acquire(&lock, h.fd, name, false) == .Free
	inserted := dstore.Status.Io
	if locked {
		_, inserted = dstore.insert(&h.store, record, {turn.text, turn.executable, turn.home}, .Starting)
	}
	if !testing.expect(t, locked && inserted == .Ok) {
		dstore.lock_release(&lock)
		free_turn(&turn, h.a)
		delete(own, h.a)
		return false
	}
	slot^ = {id = own, turn = turn, lock = lock, started = time.tick_now(), used = true}
	// lifetime: reap joins the worker before the slot or the host goes away
	slot.worker = thread.create_and_start_with_poly_data2(&slot.turn, probe, held_turn)
	if slot.worker == nil {
		slot.used = false
		dstore.lock_release(&slot.lock)
		free_turn(&slot.turn, h.a)
		slot_release(h, slot)
		return testing.expect(t, false)
	}
	return true
}

// Leaves on the timeout path, as a test with a slow drone would.
@(private = "file")
give_up :: proc(t: ^testing.T, h: ^Host, slot: ^Slot, id: string, probe: ^Held_Worker) {
	if !start_held(t, h, slot, id, probe) {return}
	defer reap(h, slot)
	if !testing.expect(t, !await(h, slot, 20 * time.Millisecond)) {return}
	testing.expect(t, slot.used && !intrinsics.atomic_load(&probe.returned))
}

@(test)
a_timed_out_drone_is_stopped_and_joined_before_teardown :: proc(t: ^testing.T) {
	f: Fixture
	fixture(t, &f)
	defer done(&f)
	if !f.host.ready {return}
	buffer: [36]u8
	id := new_id(&buffer)
	slot: Slot
	probe: Held_Worker
	give_up(t, &f.host, &slot, id, &probe)
	// The host is still open: the worker was stopped and joined and the slot
	// released, with no lock left and nothing borrowed.
	testing.expect(t, intrinsics.atomic_load(&probe.stopped) && intrinsics.atomic_load(&probe.returned))
	testing.expect(t, !slot.used && slot.worker == nil && slot.id == "" && slot.turn.id == "" && !slot.lock.held)
	testing.expect(t, !file_exists(&f, strings.concatenate({"run-", id, ".lock"}, context.temp_allocator)))
	view: View
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Ok)
	testing.expect(t, view.found && !view.live)
	view_release(&f.host, &view)
	free_all(context.temp_allocator)
}

@(test)
a_lost_owner_is_unknown :: proc(t: ^testing.T) {
	f: Fixture
	fixture(t, &f)
	defer done(&f)
	buffer: [36]u8
	id := new_id(&buffer)
	record := dstore.Record {
		id = id, topic = "topic:general", working_dir = f.host.path, model = "m", agent = .Claude_Code,
		access = {.Read_Only, .Stated}, started_ms = 1, deadline_ms = 1,
	}
	_, inserted := dstore.insert(&f.host.store, record, {"look", "/nonexistent/agent", f.host.path}, .Starting)
	testing.expect_value(t, inserted, dstore.Status.Ok)
	view: View
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Ok)
	testing.expect(t, view.found && !view.live)
	testing.expect_value(t, view.state, delegate.State.Unknown)
	testing.expect_value(t, view.reason, "owner_lost")
	view_release(&f.host, &view)
	free_all(context.temp_allocator)
}

// A lock check that fails proves neither a live owner nor a lost one.
@(test)
a_failed_lock_check_is_a_read_failure :: proc(t: ^testing.T) {
	f: Fixture
	fixture(t, &f)
	defer done(&f)
	if !f.host.ready {return}
	buffer: [36]u8
	id := new_id(&buffer)
	record := dstore.Record {
		id = id, topic = "topic:general", working_dir = f.host.path, model = "m", agent = .Claude_Code,
		access = {.Read_Only, .Stated}, started_ms = 1, deadline_ms = 1,
	}
	_, inserted := dstore.insert(&f.host.store, record, {"look", "/nonexistent/agent", f.host.path}, .Starting)
	testing.expect_value(t, inserted, dstore.Status.Ok)
	name_buffer: [64]u8
	name, named := dstore.run_lock_name(&name_buffer, id)
	if !testing.expect(t, named) {return}
	leaf := strings.clone_to_cstring(strings.concatenate({f.host.path, "/", name}, context.temp_allocator), context.temp_allocator)

	// A held lock is a live drone.
	view: View
	held: dstore.Lock
	testing.expect_value(t, dstore.lock_acquire(&held, f.host.fd, name, false), dstore.Lock_State.Free)
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Ok)
	testing.expect(t, view.found && view.live)
	view_release(&f.host, &view)
	dstore.lock_release(&held)

	// A leaf that is no regular file fails the probe.
	testing.expect(t, posix.mkdir(leaf, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Io)
	testing.expect(t, !view.found && !view.live && view.reason == "")
	testing.expect(t, posix.rmdir(leaf) == .OK)

	// A read-only leaf probes free and then cannot be taken.
	fd := posix.open(leaf, {.CREAT, .EXCL, .WRONLY}, {.IRUSR})
	if !testing.expect(t, fd >= 0) {return}
	_ = posix.close(fd)
	testing.expect_value(t, dstore.lock_probe(f.host.fd, name), dstore.Lock_State.Free)
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Io)
	testing.expect(t, !view.found && !view.live)
	row, got := dstore.get(&f.host.store, id)
	testing.expect(t, got == .Ok && row.state == .Starting)

	// Recovered: the released lock can be taken and the owner is lost.
	testing.expect(t, posix.chmod(leaf, {.IRUSR, .IWUSR}) == .OK)
	testing.expect_value(t, inspect(&f.host, id, &view), dstore.Status.Ok)
	testing.expect(t, view.found && !view.live)
	testing.expect_value(t, view.reason, "owner_lost")
	view_release(&f.host, &view)
	free_all(context.temp_allocator)
}

@(test)
inspect_tells_absent_from_failure :: proc(t: ^testing.T) {
	f: Fixture
	fixture(t, &f)
	defer done(&f)
	view: View
	testing.expect_value(t, inspect(&f.host, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", &view), dstore.Status.Ok)
	testing.expect(t, !view.found)
	close(&f.host)
	testing.expect(t, inspect(&f.host, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b", &view) != .Ok)
	testing.expect(t, !view.found)
	free_all(context.temp_allocator)
}
