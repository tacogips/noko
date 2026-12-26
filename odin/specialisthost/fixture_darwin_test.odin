#+test
#+build darwin
package specialisthost

// The private root and store of the service and Matrix tests. Every step that
// can fail is checked, and a setup that fails leaves no root and no handle.
// TMPDIR must have no ancestor that others can write, as open_store refuses such
// a root; the gate supplies a private one.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "testfds"

@(private)
Fixture :: struct {
	root:  string, // lifetime: in the allocator of the setup, kept until close
	store: Store,
}

// No allocation: the name is terminated in a buffer of this frame.
@(private)
open_directory_fixture :: proc(path: string) -> i32 {
	buffer: [posix.PATH_MAX]u8
	if len(path) >= len(buffer) {return -1}
	copy(buffer[:], path)
	return i32(posix.open(cstring(&buffer[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

// Makes a private directory in base and a store in it. On failure f is empty
// and nothing is left.
@(private)
fixture_setup :: proc(base, prefix: string, open_directory: proc(path: string) -> i32, allocator: runtime.Allocator) -> (f: Fixture, ok: bool) {
	name, unnamed := strings.clone_to_cstring(base, allocator)
	if unnamed != nil {return}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(name, raw_data(resolved[:])) == nil {return}
	template, unjoined := strings.concatenate({string(cstring(raw_data(resolved[:]))), "/", prefix, ".XXXXXX", "\x00"}, allocator)
	if unjoined != nil {return}
	made := posix.mkdtemp(raw_data(template))
	if made == nil {return}
	root := string(made)
	store, status := open_store(root, .Create, open_directory)
	if status != .Ok {
		fixture_remove(root)
		return
	}
	return {root, store}, true
}

@(private)
fixture_open :: proc(t: ^testing.T, prefix := "specialist-store") -> (f: Fixture, ok: bool) {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	f, ok = fixture_setup(base, prefix, open_directory_fixture, context.temp_allocator)
	testing.expect(t, ok, "the fixture was not made")
	return
}

// Removes only what a fixture made below its root, without allocating, so that
// it also runs after a refused allocation.
@(private)
fixture_remove :: proc(root: string) {
	for leaf in ([3]string{"/" + DATABASE_NAME, "/" + DATABASE_NAME + "-journal", ""}) {
		buffer: [posix.PATH_MAX]u8
		if root == "" || len(root) + len(leaf) >= len(buffer) {continue}
		n := copy(buffer[:], root)
		copy(buffer[n:], leaf)
		if leaf == "" {
			_ = posix.rmdir(cstring(&buffer[0]))
		} else {
			_ = posix.unlink(cstring(&buffer[0]))
		}
	}
}

@(private)
fixture_close :: proc(f: ^Fixture) {
	close_store(&f.store)
	fixture_remove(f.root)
	f.root = ""
}

// The root a refusing opener was given.
@(private = "file", thread_local)
refused_root: [posix.PATH_MAX]u8

@(private = "file")
refuse_directory :: proc(path: string) -> i32 {
	refused_root = {}
	copy(refused_root[:len(refused_root) - 1], path)
	return -1
}

// Refuses one allocation, counted from one.
// lifetime: the test owns it while the allocator it backs is in use.
@(private = "file")
Setup_Memory :: struct {
	calls, fail_at: int,
	inner:          runtime.Allocator,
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

// Each boundary of the setup fails in turn: the two allocations, the resolution,
// the new directory and the store after the root exists. None keeps a root or a
// descriptor, and the next setup succeeds.
@(test)
a_failed_fixture_setup_keeps_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	before, listed := testfds.take()
	if !testing.expect(t, listed, "the open descriptors were not listed") {return}
	defer testfds.destroy(&before)
	refused_setup :: proc(t: ^testing.T, base: string, open: proc(path: string) -> i32, allocator: runtime.Allocator, loc := #caller_location) {
		f, ok := fixture_setup(base, "specialist-boundary", open, allocator)
		testing.expect(t, !ok, loc = loc)
		testing.expect_value(t, f.root, "", loc = loc)
		testing.expect(t, f.store.db == nil, loc = loc)
	}
	for fail_at in 1 ..= 2 {
		memory := Setup_Memory{fail_at = fail_at, inner = context.temp_allocator}
		refused_setup(t, base, open_directory_fixture, {setup_proc, &memory})
		testing.expect_value(t, memory.calls, fail_at)
	}
	refused_setup(t, "/nonexistent-noko-fixture", open_directory_fixture, context.temp_allocator)
	// A device is no directory to make one in.
	refused_setup(t, "/dev/null", open_directory_fixture, context.temp_allocator)
	refused_setup(t, base, refuse_directory, context.temp_allocator)
	left: posix.stat_t
	testing.expect(t, refused_root[0] == '/', "no root was made before the refusal")
	testing.expect(t, posix.lstat(cstring(&refused_root[0]), &left) != .OK && posix.errno() == .ENOENT)
	testing.expect(t, testfds.same(before), "a failed setup kept a descriptor")

	f, ok := fixture_open(t, "specialist-boundary")
	if !ok {return}
	fixture_close(&f)
	testing.expect(t, testfds.same(before))
}
