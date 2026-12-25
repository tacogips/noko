#+test
#+build darwin
package meshserve

// A private mesh store and a runner that only counts. No agent, socket or
// network is involved.

import store "../meshstore"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
Mesh_Fixture :: struct {
	root:   string,
	config: store.Config,
}

@(private)
mesh_fixture :: proc(t: ^testing.T, f: ^Mesh_Fixture) {
	made, err := os.make_directory_temp("", "mesh-serve-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(made)
	name := strings.clone_to_cstring(made, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	buf: [posix.PATH_MAX]u8
	real := posix.realpath(name, raw_data(buf[:]))
	f.root = strings.clone(string(real))
	refusal, serr := store.initialize(f.root, {env_id = "sub-1", role = .Sub, has_listen = true, listen = "100.64.0.1:4000", socket = "/tmp/ts.sock"}, false)
	testing.expect(t, refusal == .None && serr == .None)
	testing.expect_value(t, prepare_sub_tasks(f.root), store.Error.None)
	config, found, cerr := store.read_config(f.root)
	testing.expect(t, found && cerr == .None)
	f.config = config
}

@(private)
mesh_done :: proc(f: ^Mesh_Fixture) {
	store.config_destroy(&f.config)
	_ = os.remove_all(f.root)
	delete(f.root)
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
fake_server :: proc(f: ^Mesh_Fixture, fake: ^Fake, max_drones: int) -> Server {
	return Server {
		root = f.root, config = &f.config, has_runner = true, work_due = true,
		runner = {
			ctx = fake, max_drones = max_drones, topic_ok = fake_topic_ok, start = fake_start,
			tick = fake_tick, cancel = fake_cancel, inspect = fake_inspect,
		},
	}
}

// The outbox payload of one key, or "" when there is none. Temporary.
@(private)
outbox_row :: proc(t: ^testing.T, root, key: string) -> string {
	db, err := open_db(root)
	testing.expect_value(t, err, store.Error.None)
	defer close_db(db)
	stmt, perr := prepare(db, "SELECT CAST(payload AS TEXT) FROM outbox WHERE message_key = ?1", {key})
	testing.expect_value(t, perr, store.Error.None)
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != 100 {return ""}
	text, _ := column(stmt, 0)
	return text
}

@(private)
phase_of :: proc(t: ^testing.T, root, id: string) -> (Phase, bool) {
	row, found, err := task_get(root, id)
	testing.expect_value(t, err, store.Error.None)
	return row.phase, found
}
