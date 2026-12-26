#+test
#+build darwin
package pkgarchive

import "core:mem"
import vmem "core:mem/virtual"
import "core:testing"

@(private = "file")
TEST_LIMITS :: Limits{file = 10, total = 16, depth = 3}

@(private = "file")
file_entry :: proc(name: string, size: u64 = 1) -> Entry {
	return {name = name, size = size}
}

@(private = "file")
folder_entry :: proc(name: string) -> Entry {
	return {name = name, directory = true}
}

@(private = "file")
judged :: proc(entries: []Entry) -> Preflight {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return .Out_Of_Memory}
	defer vmem.arena_destroy(&arena)
	return preflight(entries, TEST_LIMITS, compose_nfc, vmem.arena_allocator(&arena))
}

@(test)
preflight_takes_one_spelling_and_one_kind_of_every_path :: proc(t: ^testing.T) {
	// A wrapper with prefixes that many entries share, listed or not.
	testing.expect_value(t, judged({folder_entry("pkg"), file_entry("pkg/a/one"), file_entry("pkg/a/two"), folder_entry("pkg/a")}), Preflight.Admitted)
	testing.expect_value(t, judged({file_entry("caf\u00e9/one"), file_entry("caf\u00e9/two")}), Preflight.Admitted)
	testing.expect_value(t, judged({folder_entry("d"), folder_entry("d")}), Preflight.Unsafe_Path)
	testing.expect_value(t, judged({file_entry("d"), file_entry("d")}), Preflight.Unsafe_Path)
	for name in ([]string{"", "/a", "a/", "a//b", "../a", "a/./b", "a\\b", "\xff"}) {
		testing.expectf(t, judged({file_entry(name)}) == .Unsafe_Path, "%q", name)
	}
	testing.expect_value(t, judged({file_entry("Sub/one"), file_entry("sub/two")}), Preflight.Duplicate_Path)
	testing.expect_value(t, judged({file_entry("a"), file_entry("A")}), Preflight.Duplicate_Path)
	testing.expect_value(t, judged({file_entry("caf\u00e9/one"), file_entry("cafe\u0301/two")}), Preflight.Duplicate_Path)
	testing.expect_value(t, judged({file_entry("\u00c9/one"), file_entry("e\u0301/two")}), Preflight.Duplicate_Path)
	testing.expect_value(t, judged({file_entry("a"), file_entry("a/b")}), Preflight.Duplicate_Path)
	testing.expect_value(t, judged({file_entry("a/b"), file_entry("a")}), Preflight.Duplicate_Path)
}

@(test)
preflight_bounds_depth_and_sizes :: proc(t: ^testing.T) {
	testing.expect_value(t, judged({file_entry("a/b/c")}), Preflight.Admitted)
	testing.expect_value(t, judged({file_entry("a/b/c/d")}), Preflight.Too_Deep)
	testing.expect_value(t, judged({file_entry("a", 10), file_entry("b", 6)}), Preflight.Admitted)
	testing.expect_value(t, judged({file_entry("a", 11)}), Preflight.Too_Large)
	testing.expect_value(t, judged({file_entry("a", 10), file_entry("b", 7)}), Preflight.Too_Large)
	testing.expect_value(t, judged({file_entry("a", max(u64))}), Preflight.Too_Large)
}

@(private = "file")
Refusing :: struct {
	backing:     mem.Allocator,
	calls, fail: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.fail {return nil, .Out_Of_Memory}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A refused allocation is never an admission and never a verdict on the names.
@(test)
preflight_reports_a_refused_allocation :: proc(t: ^testing.T) {
	entries := []Entry{file_entry("Caf\u00e9/one"), file_entry("Caf\u00e9/two")}
	for fail in 1 ..= 64 {
		arena: vmem.Arena
		if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
		defer vmem.arena_destroy(&arena)
		refusing := Refusing{backing = vmem.arena_allocator(&arena), fail = fail}
		result := preflight(entries, TEST_LIMITS, compose_nfc, {refusing_proc, &refusing})
		if refusing.calls < fail {
			testing.expect_value(t, result, Preflight.Admitted)
			testing.expect(t, fail > 2)
			return
		}
		testing.expectf(t, result == .Out_Of_Memory, "allocation %d: %v", fail, result)
	}
	testing.expect(t, false, "the sweep did not end")
}
