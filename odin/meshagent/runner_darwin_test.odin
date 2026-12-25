#+test
#+build darwin
package meshagent

import delegatehost "../delegate/host"
import dstore "../delegate/store"
import "../meshserve"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// A lock check that fails must reach the server as Unknown, never as Live.
@(test)
a_failed_lock_check_is_unknown_to_the_server :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "mesh-agent-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	name := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	s := create({}, context.allocator)
	if !testing.expect(t, s != nil) {return}
	defer destroy(s)
	if !testing.expect_value(t, delegatehost.open_root(&s.host, root, s.a), dstore.Status.Ok) {return}
	defer delegatehost.close(&s.host)

	buffer: [36]u8
	id := delegatehost.new_id(&buffer)
	record := dstore.Record {
		id = id, topic = "topic:general", working_dir = s.host.path, model = "m", agent = .Claude_Code,
		access = {.Read_Only, .Stated}, started_ms = 1, deadline_ms = 1,
	}
	_, inserted := dstore.insert(&s.host.store, record, {"look", "/nonexistent/agent", s.host.path}, .Starting)
	testing.expect_value(t, inserted, dstore.Status.Ok)
	leaf := strings.clone_to_cstring(strings.concatenate({s.host.path, "/run-", id, ".lock"}, context.temp_allocator), context.temp_allocator)

	out: meshserve.Run_Result
	testing.expect(t, posix.mkdir(leaf, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect_value(t, inspect_drone(s, id, &out), meshserve.Drone_View.Unknown)
	testing.expect(t, posix.rmdir(leaf) == .OK)
	testing.expect_value(t, inspect_drone(s, id, &out), meshserve.Drone_View.Settled)
	meshserve.run_result_release(&out)
	free_all(context.temp_allocator)
}

// A drone recorded and settled without ever running is not a live one.
@(test)
a_refused_launch_is_a_recorded_failure :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "mesh-agent-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	name := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	s := create({}, context.allocator)
	if !testing.expect(t, s != nil) {return}
	defer destroy(s)
	if !testing.expect_value(t, delegatehost.open_root(&s.host, root, s.a), dstore.Status.Ok) {return}
	defer delegatehost.close(&s.host)

	buffer: [36]u8
	id := delegatehost.new_id(&buffer)
	// A file where the work folder belongs refuses the launch.
	taken := strings.clone_to_cstring(strings.concatenate({s.host.path, "/work-", id}, context.temp_allocator), context.temp_allocator)
	fd := posix.open(taken, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) {return}
	posix.close(fd)

	launch := start_task(s, {task_id = "t-1", drone_id = id, topic = "topic:general", payload = "look"})
	testing.expect_value(t, launch, meshserve.Launch_Result.Recorded_Failure)
	live, _ := tick_drones(s, false)
	testing.expect_value(t, live, 0)
	out: meshserve.Run_Result
	testing.expect_value(t, inspect_drone(s, id, &out), meshserve.Drone_View.Settled)
	testing.expect_value(t, out.state, "FailedError")
	meshserve.run_result_release(&out)
	free_all(context.temp_allocator)
}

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

// A completed drone whose stored answer cannot be copied proves nothing: an
// empty answer would be recorded as the result.
@(test)
a_failed_answer_copy_settles_nothing :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "mesh-agent-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	name := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	s := create({}, context.allocator)
	if !testing.expect(t, s != nil) {return}
	defer destroy(s)
	if !testing.expect_value(t, delegatehost.open_root(&s.host, root, s.a), dstore.Status.Ok) {return}
	defer delegatehost.close(&s.host)

	buffer: [36]u8
	id := delegatehost.new_id(&buffer)
	record := dstore.Record {
		id = id, topic = "topic:general", working_dir = s.host.path, model = "m", agent = .Claude_Code,
		access = {.Read_Only, .Stated}, started_ms = 1, deadline_ms = 1,
	}
	_, inserted := dstore.insert(&s.host.store, record, {"look", "/nonexistent/agent", s.host.path}, .Starting)
	testing.expect_value(t, inserted, dstore.Status.Ok)
	testing.expect_value(t, dstore.settle(&s.host.store, id, .Completed, "", "", "", "kept answer", 11), dstore.Status.Ok)

	failures := 0
	for point in 0 ..< 64 {
		failing := Fail_Once{backing = context.temp_allocator, left = point}
		out: meshserve.Run_Result
		view: meshserve.Drone_View
		{
			context.temp_allocator = {fail_once, &failing}
			view = inspect_drone(s, id, &out)
		}
		if !failing.failed {
			testing.expect_value(t, view, meshserve.Drone_View.Settled)
			testing.expect_value(t, out.answer, "kept answer")
			testing.expect_value(t, out.total, i64(11))
			meshserve.run_result_release(&out)
			break
		}
		failures += 1
		testing.expect_value(t, view, meshserve.Drone_View.Unknown)
		testing.expect_value(t, out.answer, "")
	}
	testing.expect(t, failures >= 3, "too few copies were failed")
	free_all(context.temp_allocator)
}
