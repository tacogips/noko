#+test
#+build darwin
package meshserve

// A private mesh store and a runner that only counts. No agent, socket or
// network is involved.

import store "../meshstore"
import "../specialisthost/testfds"
import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
Mesh_Fixture :: struct {
	// lifetime: in allocator, which the setup was given. Both live until mesh_done,
	// and so does what the allocator keeps its data in.
	root:      string,
	allocator: runtime.Allocator, // of root, set with it
	config:    store.Config,
}

// What a setup is made from. The tests of the setup refuse each part.
@(private)
Mesh_Setup :: struct {
	base, env_id: string,
}

// Makes a private directory in base with a sub node store in it. On failure f is
// empty and the directory is gone. scratch holds the paths of the setup, and the
// root and the config are owned by f until mesh_done.
@(private)
mesh_setup :: proc(f: ^Mesh_Fixture, setup: Mesh_Setup, scratch := context.temp_allocator, allocator := context.allocator) -> bool {
	name, unnamed := strings.clone_to_cstring(setup.base, scratch)
	if unnamed != nil {return false}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(name, raw_data(resolved[:])) == nil {return false}
	template, unjoined := strings.concatenate({string(cstring(raw_data(resolved[:]))), "/mesh-serve-XXXXXX", "\x00"}, scratch)
	if unjoined != nil {return false}
	// mkdtemp makes it for this user alone.
	made := posix.mkdtemp(raw_data(template))
	if made == nil {return false}
	// owned is unwound until it has moved to f.
	owned: Mesh_Fixture
	done := false
	defer if !done {mesh_drop(&owned, string(made))}
	root, uncloned := strings.clone(string(made), allocator)
	if uncloned != nil {return false}
	owned.root, owned.allocator = root, allocator
	refusal, serr := store.initialize(root, {env_id = setup.env_id, role = .Sub, has_listen = true, listen = "100.64.0.1:4000", socket = "/tmp/ts.sock"}, false)
	if refusal != .None || serr != .None || prepare_sub_tasks(root) != .None {return false}
	config, found, cerr := store.read_config(root)
	if !found || cerr != .None {return false}
	owned.config = config
	f^ = owned
	done = true
	return true
}

// Removes the directory a setup made and releases what it owns of it. directory
// may be f.root, so it goes first. Without a root there is nothing to free.
@(private = "file")
mesh_drop :: proc(f: ^Mesh_Fixture, directory: string) {
	store.config_destroy(&f.config)
	_ = os.remove_all(directory)
	if f.root != "" {delete(f.root, f.allocator)}
	f^ = {}
}

@(private)
mesh_fixture :: proc(t: ^testing.T, f: ^Mesh_Fixture) -> bool {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	ok := mesh_setup(f, {base, "sub-1"})
	testing.expect(t, ok, "the mesh fixture was not made")
	return ok
}

@(private)
mesh_done :: proc(f: ^Mesh_Fixture) {
	if f.root == "" {return}
	mesh_drop(f, f.root)
}

// Refuses one allocation, counted from one, of a setup.
// lifetime: the test owns it while the allocator it backs is in use.
@(private = "file")
Setup_Memory :: struct {
	calls, fail_at: int,
	inner:          mem.Allocator,
}

@(private = "file")
setup_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Setup_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	return m.inner.procedure(m.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// Each boundary of the setup fails in turn, the store after the root exists
// included. The base stays empty, no descriptor stays open and the next setup
// succeeds.
@(test)
a_failed_mesh_setup_keeps_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the paths
	outer: Mesh_Fixture
	if !mesh_fixture(t, &outer) {return}
	defer mesh_done(&outer)
	base, unjoined := strings.concatenate({outer.root, "/base"}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil) {return}
	name, uncloned := strings.clone_to_cstring(base, context.temp_allocator)
	if !testing.expect(t, uncloned == nil) {return}
	if !testing.expect(t, posix.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	defer _ = posix.rmdir(name)

	f: Mesh_Fixture
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	// The two paths of the setup, then the owned root.
	for fail_at in 1 ..= 2 {
		memory := Setup_Memory{fail_at = fail_at, inner = context.temp_allocator}
		testing.expect(t, !mesh_setup(&f, {base, "sub-1"}, scratch = {setup_proc, &memory}))
		testing.expect_value(t, memory.calls, fail_at)
	}
	memory := Setup_Memory{fail_at = 1, inner = context.allocator}
	testing.expect(t, !mesh_setup(&f, {base, "sub-1"}, allocator = {setup_proc, &memory}))
	testing.expect_value(t, memory.calls, 1)
	testing.expect(t, !mesh_setup(&f, {"/nonexistent-noko-mesh", "sub-1"}))
	// A device is no directory to make one in.
	testing.expect(t, !mesh_setup(&f, {"/dev/null", "sub-1"}))
	// Only the root comes from roots. A release with any other allocator leaves
	// it there, as its backing is the ambient one, which would accept the free.
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	tracker.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&tracker)
	roots := mem.tracking_allocator(&tracker)
	// The store refuses an empty environment after the root was made.
	testing.expect(t, !mesh_setup(&f, {base, ""}, allocator = roots))
	testing.expect_value(t, tracker.total_allocation_count, 1)
	testing.expect_value(t, len(tracker.allocation_map), 0)
	testing.expect_value(t, len(tracker.bad_free_array), 0)
	testing.expect_value(t, f.root, "")
	testing.expect(t, testfds.same(before), "a failed setup kept a descriptor")
	// rmdir takes only an empty directory.
	testing.expect_value(t, posix.rmdir(name), posix.result.OK)
	testing.expect_value(t, posix.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)

	if !testing.expect(t, mesh_setup(&f, {base, "sub-1"}, allocator = roots)) {return}
	testing.expect_value(t, len(tracker.allocation_map), 1)
	testing.expect(t, rawptr(raw_data(f.root)) in tracker.allocation_map, "the root is not from its allocator")
	mesh_done(&f)
	mesh_done(&f)
	testing.expect_value(t, len(tracker.allocation_map), 0)
	testing.expect_value(t, len(tracker.bad_free_array), 0)
	testing.expect_value(t, f.root, "")
	testing.expect(t, testfds.same(before))
	testing.expect_value(t, posix.rmdir(name), posix.result.OK)
}

// The runner double. Views and answers are set by the test.
@(private)
Fake :: struct {
	accept:    bool,
	recorded:  bool, // a refused start leaves a drone row
	view:      Drone_View,
	state:     string, // of a settled view
	answer:    string,
	starts:    int,
	inspects:  int,
	seen:      bool, // the last start got the expected task
	live:      int,
	finished:  bool,
	drone_id:  string, // owned
	cancelled: string, // owned
	// A stop signal arrives inside the next start or look.
	stop_on_start, stop_on_inspect: bool,
	// A stop signal arrives inside this many topic checks from now, zero never.
	stop_on_topic: int,
	// The witness, when a test wires it: unproven names one drone it does not prove.
	proves:        bool,
	unproven:      string, // borrowed from the test
	witnesses:     int,
}

@(private)
fake_release :: proc(f: ^Fake) {
	delete(f.drone_id)
	delete(f.cancelled)
}

@(private)
fake_topic_ok :: proc(ctx: rawptr, topic: string) -> bool {
	f := cast(^Fake)ctx
	if f.stop_on_topic > 0 {
		f.stop_on_topic -= 1
		if f.stop_on_topic == 0 {on_stop(.SIGTERM)}
	}
	return strings.has_prefix(topic, "topic:")
}

@(private)
fake_start :: proc(ctx: rawptr, task: Run_Task) -> Launch_Result {
	f := cast(^Fake)ctx
	f.starts += 1
	if f.stop_on_start {on_stop(.SIGTERM)}
	f.seen = task.task_id == "t-1" && task.topic == "topic:a" && task.payload == "go"
	delete(f.drone_id)
	f.drone_id = strings.clone(task.drone_id)
	if f.accept {
		f.live += 1
		return .Started
	}
	return f.recorded ? .Recorded_Failure : .Not_Recorded
}

@(private)
fake_tick :: proc(ctx: rawptr, stop: bool) -> (int, bool) {
	f := cast(^Fake)ctx
	return f.live, f.finished
}

@(private)
fake_cancel :: proc(ctx: rawptr, drone_id: string) {
	f := cast(^Fake)ctx
	delete(f.cancelled)
	f.cancelled = strings.clone(drone_id)
}

@(private)
fake_inspect :: proc(ctx: rawptr, drone_id: string, out: ^Run_Result) -> Drone_View {
	f := cast(^Fake)ctx
	f.inspects += 1
	if f.stop_on_inspect {on_stop(.SIGTERM)}
	if f.view == .Settled {
		out^ = {
			state = strings.clone(f.state), reason = strings.clone(""), answer = strings.clone(f.answer),
			total = i64(len(f.answer)), allocator = context.allocator,
		}
	}
	return f.view
}

@(private)
fake_witness :: proc(ctx: rawptr, drone_id: string) -> bool {
	f := cast(^Fake)ctx
	f.witnesses += 1
	return f.proves && drone_id != f.unproven
}

@(private)
fake_server :: proc(f: ^Mesh_Fixture, fake: ^Fake, max_drones: int) -> Server {
	return Server {
		root = f.root, config = &f.config, has_runner = true, work_due = true,
		runner = {
			ctx = fake, max_drones = max_drones, topic_ok = fake_topic_ok, start = fake_start,
			tick = fake_tick, cancel = fake_cancel, inspect = fake_inspect,
		},
	}
}

// The first column of the row that sql, with key as ?1, gives. present is false
// only when the query ran to its end without a row, so a failed open, step or
// copy is never read as absence. The text is temporary.
@(private)
read_value :: proc(root: string, sql: cstring, key: string) -> (text: string, present: bool, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	stmt := prepare(db, sql, {key}) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return "", false, .None}
	if rc != 100 {return "", false, rc_error(rc)}
	copied_text, copied := column(stmt, 0)
	if !copied {return "", true, .Out_Of_Memory}
	return copied_text, true, .None
}

@(private)
OUTBOX_PAYLOAD :: "SELECT CAST(payload AS TEXT) FROM outbox WHERE message_key = ?1"

// The outbox payload of one key and whether its row is there. A read that fails
// fails the calling test. Temporary.
@(private)
outbox_row :: proc(t: ^testing.T, root, key: string, loc := #caller_location) -> (text: string, present: bool) #optional_ok {
	err: store.Error
	text, present, err = read_value(root, OUTBOX_PAYLOAD, key)
	testing.expect_value(t, err, store.Error.None, loc = loc)
	return
}

@(private)
expect_no_row :: proc(t: ^testing.T, root, key: string, loc := #caller_location) {
	_, present := outbox_row(t, root, key, loc)
	testing.expectf(t, !present, "the outbox holds %s", key, loc = loc)
}

@(private)
phase_of :: proc(t: ^testing.T, root, id: string) -> (Phase, bool) {
	row, found, err := task_get(root, id)
	testing.expect_value(t, err, store.Error.None)
	return row.phase, found
}
