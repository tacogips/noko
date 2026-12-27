#+test
#+build darwin
package pkgarchive

import "core:fmt"
import "core:mem"
import "core:strings"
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

@(private = "file")
repeated_prefix_storage :: proc(t: ^testing.T, prefix: string, count: int) {
	fixture, actual, unique_arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&fixture) == nil) {return}
	defer vmem.arena_destroy(&fixture)
	if !testing.expect(t, vmem.arena_init_growing(&actual) == nil) {return}
	defer vmem.arena_destroy(&actual)
	if !testing.expect(t, vmem.arena_init_growing(&unique_arena) == nil) {return}
	defer vmem.arena_destroy(&unique_arena)
	fixture_alloc := vmem.arena_allocator(&fixture)
	ref := vmem.arena_allocator(&unique_arena)
	entries, err := make([]Entry, count, fixture_alloc)
	if !testing.expect(t, err == nil) {return}
	claims := make(map[string]Claim, ref)
	listed := make(map[string]bool, ref)
	for _, i in entries {
		name := fmt.aprintf("%s/%03d", prefix, i, allocator = fixture_alloc)
		entries[i] = file_entry(name)
		_, list_err := map_insert(&listed, name, true)
		if !testing.expect(t, list_err == nil) {return}
		for end in 1 ..= len(name) {
			if end != len(name) && (i != 0 || name[end] != '/') {continue}
			raw := name[:end]
			canonical, status := compose_nfc(raw, fixture_alloc)
			if !testing.expect_value(t, status, Compose_Status.Composed) {return}
			key, clone_err := strings.clone(canonical, ref)
			if !testing.expect(t, clone_err == nil) {return}
			_, claim_err := map_insert(&claims, key, Claim{raw, end != len(name)})
			if !testing.expect(t, claim_err == nil) {return}
		}
	}
	admitted := preflight(entries, {1, u64(count), 16}, compose_nfc, vmem.arena_allocator(&actual))
	if !testing.expect_value(t, admitted, Preflight.Admitted) {return}
	// These fixtures use lowercase ASCII and NFC Latin characters. Their
	// composed UTF-16 length never exceeds the input's UTF-8 byte length.
	// Each doubling chain retains less than twice its final buffer in an arena.
	longest := len(entries[0].name)
	scratch := 4 * (max(64, 3 * longest + 1) + max(64, 4 * longest))
	used, unique := vmem.arena_total_used(&actual), vmem.arena_total_used(&unique_arena)
	testing.expectf(t, used <= unique + uint(scratch),
		"%d entries: retained %d bytes, distinct claims %d, scratch ceiling %d",
		count, used, unique, scratch)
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
	for prefix in ([]string{"ascii", "cafe\u0301"}) {
		deep := fmt.tprintf("%s/aaaa/bbbb/cccc/dddd/eeee/ffff/gggg/hhhh/iiii/jjjj/kkkk", prefix)
		for count in ([]int{1, 16, 128}) {repeated_prefix_storage(t, deep, count)}
	}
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
	entries := []Entry{file_entry("Caf\u00e9/one"), file_entry("Caf\u00e9/longer-than-the-first-leaf-by-enough-to-grow-the-workspace")}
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
