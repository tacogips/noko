#+build darwin
#+test
package nodecataloglocal

import nc ".."
import testdir "../../testdir"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Refuses the k-th allocation that the procedure `target` asks the request arena
// for, once the collector holds a row beside the built-ins the query drops.
@(private = "file")
Fault :: struct {
	c:       ^nc.Collector,
	arena:   mem.Allocator,
	target:  string,
	k, seen: int,
	reached: bool,
}

@(private = "file")
fault_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if len(f.c.rows) > 0 && loc.procedure == f.target {
			f.seen += 1
			if f.seen == f.k {
				f.reached = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return f.arena.procedure(f.arena.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
fault_wrap :: proc(ctx: rawptr, arena: mem.Allocator) -> mem.Allocator {
	(^Fault)(ctx).arena = arena
	return {fault_proc, ctx}
}

// The lowest free descriptor, to see that none is left open.
@(private = "file")
next_descriptor :: proc() -> posix.FD {
	fd := posix.dup(0)
	posix.close(fd)
	return fd
}

@(private = "file")
put_file :: proc(t: ^testing.T, home, name, data: string) -> bool {
	path := strings.concatenate({home, "/", name}, context.temp_allocator)
	slash := strings.last_index_byte(path, '/')
	os.make_directory_all(path[:slash])
	return testing.expect(t, os.write_entire_file(path, transmute([]u8)data) == nil)
}

@(test)
a_name_without_memory_fails_the_whole_load :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home, made := testdir.make_private("node-catalog", context.temp_allocator)
	if !testing.expect_value(t, made, testdir.Made.Ok) {return}
	defer os.remove_all(home)
	if !put_file(t, home, ".noko/workflows/a/workflow.json", `{"nodes":[{"id":"zz-a"}]}`) {return}
	if !put_file(t, home, ".noko/workflows/b/workflow.json", `{"nodes":[{"id":"zz-b","nodeFile":"nodes/node-zz-b.json"}]}`) {return}
	if !put_file(t, home, ".noko/workflows/b/nodes/node-zz-b.json", `{"id":"zz-b"}`) {return}
	roots := Roots{home = home}
	free_before := next_descriptor()

	for action in ([?]nc.Action{.List, .Search}) {
		request := nc.Request{action = action, scope = .User, query = "zz"}
		// The name clone and the list growth of the payload directory, then the
		// declared id set and the expected file name.
		for target in ([?]string{"list_dir", "load_bundle"}) {
			faults := 0
			for k in 1 ..= 16 {
				c: nc.Collector
				defer nc.destroy(&c)
				f := Fault{c = &c, target = target, k = k}
				ok := load_through(&c, request, roots, context.allocator, {ctx = &f, wrap = fault_wrap})
				if !f.reached {
					testing.expect(t, ok)
					break
				}
				faults += 1
				testing.expectf(t, !ok && c.error == .Out_Of_Memory && len(c.rows) == 0,
					"%v %s %d: %v %v %d rows", action, target, k, ok, c.error, len(c.rows))
				testing.expect_value(t, next_descriptor(), free_before)
			}
			testing.expectf(t, faults >= 2, "%v %s: only %d faults", action, target, faults)
		}

		c: nc.Collector
		defer nc.destroy(&c)
		testing.expect(t, load(&c, request, roots))
		if testing.expect_value(t, len(c.rows), 2) {
			testing.expect(t, c.rows[0].id == "zz-a" && c.rows[1].id == "zz-b")
		}
	}

	if !put_file(t, home, ".noko/workflows/c/workflow.json", `{"nodes":[{"id":"zz-c"},{"id":"zz-c"}]}`) {return}
	c: nc.Collector
	defer nc.destroy(&c)
	testing.expect(t, !load(&c, {scope = .User, query = "zz"}, roots))
	testing.expect_value(t, c.error, nc.Error.Invalid_Workflow)
	testing.expect_value(t, len(c.rows), 0)
}
