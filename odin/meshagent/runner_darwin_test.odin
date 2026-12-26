#+test
#+build darwin
package meshagent

import delegatehost "../delegate/host"
import dstore "../delegate/store"
import "../meshserve"
import store "../meshstore"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// Fails exactly one allocation, after left others, and serves every later one.
@(private = "file")
Fail_Once :: struct {
	backing: mem.Allocator,
	left:    int,
	failed:  bool,
}

@(private = "file")
fail_once :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail_Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && !f.failed {
			if f.left == 0 {
				f.failed = true
				return nil, .Out_Of_Memory
			}
			f.left -= 1
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
Setup_Kind :: enum {
	Lock, // a stored drone and the name of its run lock
	Refusal, // a file where the work folder of the drone belongs
	Answer, // a drone that completed with "kept answer"
}

// lifetime: the test owns it from setup to setup_release and does not move it,
// for id is a slice of id_buffer. leaf borrows the scratch allocator of setup,
// which the test keeps until its last use.
@(private = "file")
Setup :: struct {
	root:      string,
	s:         ^State,
	open:      bool,
	id_buffer: [36]u8,
	id:        string,
	leaf:      cstring,
}

// Makes the drone folder of one case, copying its paths with scratch. false
// stops before whatever needs the thing that failed; setup_release takes back
// what was made until then.
@(private = "file")
setup :: proc(f: ^Setup, kind: Setup_Kind, scratch: mem.Allocator) -> bool {
	root, err := os.make_directory_temp("", "mesh-agent-*", context.allocator)
	if err != nil {return false}
	f.root = root
	name, unnamed := strings.clone_to_cstring(root, scratch)
	if unnamed != nil || posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) != .OK {return false}
	f.s = create({}, context.allocator)
	if f.s == nil || delegatehost.open_root(&f.s.host, root, f.s.a) != .Ok {return false}
	f.open = true
	f.id = delegatehost.new_id(&f.id_buffer)
	if kind != .Refusal {
		record := dstore.Record {
			id = f.id, topic = "topic:general", working_dir = f.s.host.path, model = "m", agent = .Claude_Code,
			access = {.Read_Only, .Stated}, started_ms = 1, deadline_ms = 1,
		}
		_, inserted := dstore.insert(&f.s.host.store, record, {"look", "/nonexistent/agent", f.s.host.path}, .Starting)
		if inserted != .Ok {return false}
	}
	if kind == .Answer {
		return dstore.settle(&f.s.host.store, f.id, .Completed, "", "", "", "kept answer", 11) == .Ok
	}
	path, unjoined := strings.concatenate(
		{f.s.host.path, "/run-" if kind == .Lock else "/work-", f.id, ".lock" if kind == .Lock else ""}, scratch)
	if unjoined != nil {return false}
	leaf, unleafed := strings.clone_to_cstring(path, scratch)
	if unleafed != nil {return false}
	f.leaf = leaf
	if kind == .Refusal {
		fd := posix.open(leaf, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
		if fd < 0 || posix.close(fd) != .OK {return false}
	}
	return true
}

@(private = "file")
setup_release :: proc(t: ^testing.T, f: ^Setup) {
	if f.open {delegatehost.close(&f.s.host)}
	if f.s != nil {destroy(f.s)}
	if f.root != "" {
		testing.expect(t, os.remove_all(f.root) == nil)
		delete(f.root)
	}
	f^ = {}
}

// Refuses each of the copies the setup of a case makes, in turn. The first is
// for the chmod, before there is a server; the two of a path come before the
// step that uses it. With all of them served the setup is whole.
@(private = "file")
expect_setup_stops :: proc(t: ^testing.T, kind: Setup_Kind, copies: int) {
	for point in 0 ..= copies {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		f: Setup
		defer setup_release(t, &f)
		made := setup(&f, kind, {fail_once, &failing})
		testing.expect_value(t, made, point == copies)
		testing.expect_value(t, failing.failed, point < copies)
		if point == copies {continue}
		testing.expect_value(t, f.s == nil, point == 0)
		testing.expect(t, f.leaf == nil)
		if point > 0 && kind == .Refusal {
			// A setup that stopped early has no host path to build from.
			if !testing.expect(t, failing.failed && f.s != nil && f.open) {continue}
			taken, unjoined := strings.concatenate({f.s.host.path, "/work-", f.id}, context.temp_allocator)
			testing.expect(t, unjoined == nil && !os.exists(taken), "a file was made for a refused path")
		}
	}
}

// A lock check that fails must reach the server as Unknown, never as Live.
@(test)
a_failed_lock_check_is_unknown_to_the_server :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the paths
	expect_setup_stops(t, .Lock, 3)
	f: Setup
	defer setup_release(t, &f)
	if !testing.expect(t, setup(&f, .Lock, context.temp_allocator)) {return}

	out: meshserve.Run_Result
	defer meshserve.run_result_release(&out)
	if !testing.expect(t, posix.mkdir(f.leaf, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	testing.expect_value(t, inspect_drone(f.s, f.id, &out), meshserve.Drone_View.Unknown)
	if !testing.expect(t, posix.rmdir(f.leaf) == .OK) {return}
	testing.expect_value(t, inspect_drone(f.s, f.id, &out), meshserve.Drone_View.Settled)
}

// A drone recorded and settled without ever running is not a live one.
@(test)
a_refused_launch_is_a_recorded_failure :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the paths
	expect_setup_stops(t, .Refusal, 3)
	f: Setup
	defer setup_release(t, &f)
	// A file where the work folder belongs refuses the launch.
	if !testing.expect(t, setup(&f, .Refusal, context.temp_allocator)) {return}

	launch := start_task(f.s, {task_id = "t-1", drone_id = f.id, topic = "topic:general", payload = "look"})
	testing.expect_value(t, launch, meshserve.Launch_Result.Recorded_Failure)
	live, _ := tick_drones(f.s, false)
	testing.expect_value(t, live, 0)
	out: meshserve.Run_Result
	defer meshserve.run_result_release(&out)
	testing.expect_value(t, inspect_drone(f.s, f.id, &out), meshserve.Drone_View.Settled)
	testing.expect_value(t, out.state, "FailedError")
}

// A completed drone whose stored answer cannot be copied proves nothing: an
// empty answer would be recorded as the result.
@(test)
a_failed_answer_copy_settles_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the paths
	expect_setup_stops(t, .Answer, 1)
	f: Setup
	defer setup_release(t, &f)
	if !testing.expect(t, setup(&f, .Answer, context.temp_allocator)) {return}

	failures := 0
	recovered := false
	for point in 0 ..< 64 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		out: meshserve.Run_Result
		view: meshserve.Drone_View
		{
			context.temp_allocator = {fail_once, &failing}
			view = inspect_drone(f.s, f.id, &out)
		}
		if !failing.failed {
			testing.expect_value(t, view, meshserve.Drone_View.Settled)
			testing.expect_value(t, out.answer, "kept answer")
			testing.expect_value(t, out.total, i64(11))
			recovered = view == .Settled && out.answer == "kept answer" && out.total == 11
			meshserve.run_result_release(&out)
			break
		}
		failures += 1
		testing.expect_value(t, view, meshserve.Drone_View.Unknown)
		testing.expect_value(t, out.answer, "")
	}
	testing.expect(t, failures >= 3, "too few copies were failed")
	testing.expect(t, recovered, "the sweep ended without an unrefused copy")
}

// What close_runner leaves: no worker, used slot, retained ID or open host.
@(private = "file")
expect_runner_closed :: proc(t: ^testing.T, s: ^State, loc := #caller_location) {
	for &slot in s.slots {
		testing.expect(t, slot.worker == nil && !slot.used, "a worker was not joined", loc = loc)
		testing.expect_value(t, delegatehost.slot_id(&slot), "", loc = loc)
	}
	testing.expect(t, !s.host.ready, "the drone folder stayed open", loc = loc)
}

// The witness proves only a drone that a slot of this host drives, whose row is
// active and whose run lock is held. The first round leaves right after the
// start, with the slot still used: the same cleanup must join it.
@(test)
a_witness_needs_a_slot_an_active_row_and_a_held_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the paths
	root, err := os.make_directory_temp("", "mesh-agent-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	name, unnamed := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, unnamed == nil) {return}
	if !testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	for early in ([2]bool{true, false}) {
		req: Request
		req.launch.executable = "/nonexistent/agent"
		s := create(req, context.allocator)
		if !testing.expect(t, s != nil) {return}
		// lifetime: a worker borrows the turn of its slot inside s, so s goes
		// only after close_runner, the defer below, joined every worker.
		defer destroy(s)
		_, exit := open_runner(s, root, 2)
		if !testing.expect_value(t, exit, 0) {return}
		defer {
			close_runner(s)
			expect_runner_closed(t, s)
		}

		buffer: [36]u8
		id := delegatehost.new_id(&buffer)
		testing.expect(t, !witness_drone(s, id))
		if !testing.expect_value(t, start_task(s, {task_id = "t-1", drone_id = id, topic = "topic:general", payload = "look"}), meshserve.Launch_Result.Started) {return}
		if early {
			testing.expect(t, s.slots[0].used, "the start used no slot")
			continue
		}
		// The row stays active until a tick settles it, whatever the worker did.
		testing.expect(t, witness_drone(s, id))
		other: [36]u8
		testing.expect(t, !witness_drone(s, delegatehost.new_id(&other)))

		// A lock that is not held, and one that cannot be asked, prove nothing.
		path, unjoined := strings.concatenate({s.host.path, "/run-", id, ".lock"}, context.temp_allocator)
		if !testing.expect(t, unjoined == nil) {return}
		leaf, unleafed := strings.clone_to_cstring(path, context.temp_allocator)
		if !testing.expect(t, unleafed == nil) {return}
		testing.expect(t, posix.unlink(leaf) == .OK)
		testing.expect(t, !witness_drone(s, id))
		testing.expect(t, posix.mkdir(leaf, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
		testing.expect(t, !witness_drone(s, id))
		// The release of the slot's lock at the end of the turn unlinks the name.
		testing.expect(t, posix.rmdir(leaf) == .OK)

		live := 1
		for _ in 0 ..< 3000 {
			live, _ = tick_drones(s, false)
			if live == 0 {break}
			time.sleep(10 * time.Millisecond)
		}
		testing.expect_value(t, live, 0)
		testing.expect(t, !witness_drone(s, id))
	}
}

// Refuses every allocation of one size and serves the rest.
@(private = "file")
Refuse_Size :: struct {
	backing: mem.Allocator,
	size:    int,
	refused: int,
}

@(private = "file")
refuse_size :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refuse_Size)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == r.size {
		r.refused += 1
		return nil, .Out_Of_Memory
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old, old_size, loc)
}

// The adapter and the reconciliation of the server together. An answer that
// cannot be copied leaves the task running with no result; once it can, the
// task ends once with that answer, also after the runner was opened again.
@(test)
a_refused_answer_copy_is_recovered_by_reconciliation :: proc(t: ^testing.T) {
	// The template and the directory name live in temporary memory until the
	// removal below, so the reset is deferred first and runs last.
	defer free_all(context.temp_allocator)
	// The adapter's answer and its SHA-256, computed apart from this code.
	ANSWER :: "kept answer"
	RECORD :: `{"task_id":"t-1","attempt_id":1,"receipt":{"status":"Completed","exit_code":null,"steps_completed":1,"artifact_count":0},"output":{"purpose":"output","task_id":"t-1","attempt_id":1,"sha256":"ce5a3634b4dab395b6f8aecbea1fa507214abfbef867018e0f6a162009407de1","byte_len":11,"media_type":"text/plain"},"patch":null,"epoch":0}`
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template, unjoined := strings.concatenate({base, "/mesh-adapter-XXXXXX", "\x00"}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil) {return}
	made := posix.mkdtemp(raw_data(template))
	if !testing.expect(t, made != nil) {return}
	defer _ = os.remove_all(string(made))
	resolved: [posix.PATH_MAX]u8
	if !testing.expect(t, posix.realpath(made, raw_data(resolved[:])) != nil) {return}
	root := string(cstring(raw_data(resolved[:])))

	s := create({max_drones = 1}, context.allocator)
	if !testing.expect(t, s != nil) {return}
	defer destroy(s)
	runner, exit := open_runner(s, root, 2)
	if !testing.expect_value(t, exit, 0) {return}
	open := true
	defer if open {close_runner(s)}

	buffer: [36]u8
	id := delegatehost.new_id(&buffer)
	record := dstore.Record {
		id = id, topic = "topic:general", working_dir = s.host.path, model = "m", agent = .Claude_Code,
		access = {.Read_Only, .Stated}, started_ms = 1, deadline_ms = 1,
	}
	_, inserted := dstore.insert(&s.host.store, record, {"look", "/nonexistent/agent", s.host.path}, .Starting)
	if !testing.expect_value(t, inserted, dstore.Status.Ok) {return}
	if !testing.expect_value(t, dstore.settle(&s.host.store, id, .Completed, "", "", "", ANSWER, len(ANSWER)), dstore.Status.Ok) {return}
	if !testing.expect_value(t, meshserve.claim_for_test(root, id), store.Error.None) {return}

	expect_unsettled :: proc(t: ^testing.T, root: string, loc := #caller_location) {
		phase, queued, err := meshserve.result_for_test(root)
		testing.expect_value(t, err, store.Error.None, loc = loc)
		testing.expect_value(t, phase, meshserve.Phase.Running, loc = loc)
		testing.expect_value(t, queued, "", loc = loc)
	}
	kept := s.host.a
	refusal := Refuse_Size{backing = kept, size = len(ANSWER)}
	s.host.a = {refuse_size, &refusal}
	out: meshserve.Run_Result
	testing.expect_value(t, inspect_drone(s, id, &out), meshserve.Drone_View.Unknown)
	testing.expect_value(t, meshserve.reconcile_for_test(root, runner), store.Error.IO)
	s.host.a = kept
	testing.expect_value(t, refusal.refused, 2)
	expect_unsettled(t, root)

	for _ in 0 ..< 2 {
		// The runner is opened again over the same folder.
		close_runner(s)
		open = false
		runner, exit = open_runner(s, root, 2)
		if !testing.expect_value(t, exit, 0) {return}
		open = true
		testing.expect_value(t, meshserve.reconcile_for_test(root, runner), store.Error.None)
		phase, queued, err := meshserve.result_for_test(root)
		testing.expect_value(t, err, store.Error.None)
		testing.expect_value(t, phase, meshserve.Phase.Terminal)
		testing.expect_value(t, queued, RECORD)
	}
}
