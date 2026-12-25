#+test
#+build darwin
package meshagent

import delegatehost "../delegate/host"
import dstore "../delegate/store"
import "../meshserve"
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
