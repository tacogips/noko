#+test
#+build darwin
package delegatehost

import delegate "../"
import dstore "../store"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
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

@(test)
a_refused_launch_is_recorded_and_settled :: proc(t: ^testing.T) {
	f: Fixture
	fixture(t, &f)
	defer done(&f)
	buffer: [36]u8
	id := new_id(&buffer)
	slot: Slot
	began := start(&f.host, &slot, id, {
		text = "look", executable = "/nonexistent/agent", home = f.host.path, model = "m",
		topic = "topic:general", agent = .Claude_Code, access = {.Read_Only, .Stated},
		deadline_ms = 60_000,
	})
	testing.expect(t, began == .Started || began == .Failed)
	waited := time.tick_now()
	for !tick(&f.host, &slot, false) && time.tick_since(waited) < 60 * time.Second {
		time.sleep(10 * time.Millisecond)
	}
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
	slot_release(&f.host, &slot)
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
