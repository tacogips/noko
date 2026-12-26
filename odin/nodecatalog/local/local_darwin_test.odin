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

// The lowest free descriptor, to see that none is left open. ok is false when
// `from` cannot be duplicated, so two failures never compare equal.
@(private = "file")
next_descriptor :: proc(from := posix.FD(0)) -> (fd: posix.FD, ok: bool) {
	fd = posix.dup(from)
	if fd < 0 {return -1, false}
	posix.close(fd)
	return fd, true
}

@(private = "file")
write_fixture :: proc(home, name, data: string, a := context.temp_allocator) -> bool {
	path, err := strings.concatenate({home, "/", name}, a)
	slash := strings.last_index_byte(path, '/')
	if err != nil || slash < 0 {return false}
	if made := os.make_directory_all(path[:slash]); made != nil && made != .Exist {return false}
	return os.write_entire_file(path, transmute([]u8)data) == nil
}

@(private = "file")
put_file :: proc(t: ^testing.T, home, name, data: string) -> bool {
	return testing.expect(t, write_fixture(home, name, data))
}

@(private = "file")
refuse_setup :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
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
	// Each setup step fails on its own, before the load that is under test.
	testing.expect(t, !write_fixture(home, "x/y", "z", mem.Allocator{refuse_setup, nil}), "a refused path was used")
	testing.expect(t, !write_fixture(home, ".noko/workflows/a/workflow.json/below", "z"), "a refused mkdir was used")
	_, dup_ok := next_descriptor(-1)
	testing.expect(t, !dup_ok)
	roots := Roots{home = home}
	free_before, counted := next_descriptor()
	if !testing.expect(t, counted) {return}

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
				after, still := next_descriptor()
				testing.expect(t, still && after == free_before, "a descriptor stayed open")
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

@(test)
a_registry_without_memory_contributes_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home, made := testdir.make_private("node-catalog-registry", context.temp_allocator)
	if !testing.expect_value(t, made, testdir.Made.Ok) {return}
	defer os.remove_all(home)
	CONFIG :: "work/.noko/workflow-packages/registries.json"
	ONE :: `{"id":"zz-reg","url":"https://github.com/o/r","localPath":"reg"}`
	if !put_file(t, home, CONFIG, `{"registries":[` + ONE + `]}`) {return}
	// A user workflow gives the collector a row before the registry is read.
	if !put_file(t, home, ".noko/workflows/a/workflow.json", `{"nodes":[{"id":"zz-a"}]}`) {return}
	// One package lists its workflow ids, the other leaves one to be inferred.
	// Both carry the queried name, which a registry row needs.
	if !put_file(t, home, "work/reg/registry-index.json", `{"packages":[{"name":"zz","directory":"d1","workflowIds":["zz-x"]},{"name":"zz","directory":"d2","workflow":{"directory":"w/zz-y"}}]}`) {return}
	cwd, err := strings.concatenate({home, "/work"}, context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	roots := Roots{home = home, cwd = cwd}
	free_before, counted := next_descriptor()
	if !testing.expect(t, counted) {return}

	for action in ([?]nc.Action{.List, .Search}) {
		request := nc.Request{action = action, scope = .User, query = "zz", registry = "zz-reg", has_registry = true}
		// The registry id set, then the three candidate paths, then the
		// explicit and the inferred id.
		for target, i in ([?]string{"select_registry", "load_registry", "add_index"}) {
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
				after, still := next_descriptor()
				testing.expect(t, still && after == free_before, "a descriptor stayed open")
			}
			want := [3]int{1, 3, 2}
			testing.expectf(t, faults >= want[i], "%v %s: only %d faults", action, target, faults)
		}

		c: nc.Collector
		defer nc.destroy(&c)
		testing.expect(t, load(&c, request, roots))
		if testing.expect_value(t, len(c.rows), 3) {
			testing.expect(t, c.rows[0].id == "zz-a" && c.rows[1].id == "zz-x" && c.rows[2].id == "zz-y")
		}
	}

	if !put_file(t, home, CONFIG, `{"registries":[` + ONE + `,` + ONE + `]}`) {return}
	c: nc.Collector
	defer nc.destroy(&c)
	testing.expect(t, !load(&c, {scope = .User, query = "zz", registry = "zz-reg", has_registry = true}, roots))
	testing.expect_value(t, c.error, nc.Error.Invalid_Registry_Config)
	testing.expect_value(t, len(c.rows), 0)
}

// A registry checkout without an index: every growth of the unpacked discovery
// is refused in turn, after a row and, for the second package, after a valid one.
@(test)
an_unpacked_checkout_without_memory_contributes_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home, made := testdir.make_private("node-catalog-unpacked", context.temp_allocator)
	if !testing.expect_value(t, made, testdir.Made.Ok) {return}
	defer os.remove_all(home)
	CONFIG :: "work/.noko/workflow-packages/registries.json"
	ONE :: `{"id":"zz-reg","url":"https://github.com/o/r","localPath":"reg"}`
	if !put_file(t, home, CONFIG, `{"registries":[` + ONE + `]}`) {return}
	if !put_file(t, home, ".noko/workflows/a/workflow.json", `{"nodes":[{"id":"zz-a"}]}`) {return}
	// The first package names two nested directories, one of them twice. The
	// second has no selection and takes its directory's definition.
	if !put_file(t, home, "work/reg/packages/p1/noko-package.json", `{"name":"zz","version":"1","workflowDirectory":"flows/set","workflows":["one/workflow.json","two/deep","one"]}`) {return}
	if !put_file(t, home, "work/reg/packages/p1/flows/set/one/workflow.json", `{"id":"zz-one"}`) {return}
	if !put_file(t, home, "work/reg/packages/p1/flows/set/two/deep/workflow.json", `{"workflowId":"zz-two"}`) {return}
	if !put_file(t, home, "work/reg/packages/p2/noko-package.json", `{"name":"zz","version":"1"}`) {return}
	if !put_file(t, home, "work/reg/packages/p2/workflow.json", `{"id":"zz-zed"}`) {return}
	// A third one declares a native plugin beside a riela manifest, so its ID is
	// inferred from the workflow directory.
	if !put_file(t, home, "work/reg/packages/p3/riela-package.json", `{"name":"zz","version":"1","workflowDirectory":"kit/zz-kit","plugins":[{"execution":{"kind":"native-bundle"}}]}`) {return}
	if !put_file(t, home, "work/reg/packages/p3/kit/zz-kit/workflow.json", `{"id":"zz-hidden"}`) {return}
	cwd, err := strings.concatenate({home, "/work"}, context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	roots := Roots{home = home, cwd = cwd}
	free_before, counted := next_descriptor()
	if !testing.expect(t, counted) {return}

	want := [?]string{"zz-a", "zz-kit", "zz-one", "zz-two", "zz-zed"}
	for action in ([?]nc.Action{.List, .Search}) {
		request := nc.Request{action = action, scope = .User, query = "zz", registry = "zz-reg", has_registry = true}
		for target in ([?]string{"selections", "definition_id", "load_package"}) {
			faults := 0
			for k in 1 ..= 64 {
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
				after, still := next_descriptor()
				testing.expect(t, still && after == free_before, "a descriptor stayed open")
				testing.expectf(t, k < 64, "%v %s never completed", action, target)
			}
			testing.expectf(t, faults >= 2, "%v %s: only %d faults", action, target, faults)
		}

		c: nc.Collector
		defer nc.destroy(&c)
		testing.expect(t, load(&c, request, roots))
		if testing.expect_value(t, len(c.rows), len(want)) {
			for id, i in want {testing.expect_value(t, c.rows[i].id, id)}
		}
	}

	if !put_file(t, home, "work/reg/packages/p1/flows/set/two/deep/workflow.json", `{"id":"zz-one"}`) {return}
	c: nc.Collector
	defer nc.destroy(&c)
	testing.expect(t, !load(&c, {scope = .User, query = "zz", registry = "zz-reg", has_registry = true}, roots))
	testing.expect_value(t, c.error, nc.Error.Invalid_Package)
	testing.expect_value(t, len(c.rows), 0)
}
