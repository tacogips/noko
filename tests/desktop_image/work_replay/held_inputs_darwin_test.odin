#+test

#+build darwin
#+vet explicit-allocators

package main

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
FIRST_LEAF :: "iwc_produce_0_probe_0001_run.itf.json"
@(private = "file")
SECOND_LEAF :: "iwc_produce_0_probe_0002_run.itf.json"
@(private = "file")
CASE_LEAF :: "IWC_produce_0_probe_0001_run.itf.json"
@(private = "file")
SMALL_TRACE :: `{"#meta":{"format":"ITF","status":"ok","source":"specs/desktopimagework.qnt",` +
	`"format-description":"","description":"","timestamp":0},"vars":["audit","input","output","state"],"states":[` +
	INIT_ROW_JSON + "]}"

@(private = "file")
Held_Input_Test_Dir :: struct {
	path: [1024]u8,
	parent, dir: posix.FD,
	created: bool,
}

@(private = "file")
held_input_test_open :: proc(t: ^testing.T, fixture: ^Held_Input_Test_Dir) -> bool {
	fixture.parent, fixture.dir = -1, -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	base := string(tmp)
	suffix :: "/noko-held-inputs.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(fixture.path) - len(suffix)) do return false
	copy(fixture.path[:], base)
	copy(fixture.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(fixture.path[:]))
	if !testing.expect(t, path != nil) do return false
	fixture.created = true
	fixture.parent = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fixture.parent >= 0) do return false
	if !testing.expect_value(t, posix.mkdirat(fixture.parent, "corpus", posix.S_IRWXU), posix.result.OK) do return false
	fixture.dir = posix.openat(fixture.parent, "corpus", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return testing.expect(t, fixture.dir >= 0)
}

@(private = "file")
held_input_test_remove :: proc(t: ^testing.T, dir: posix.FD, leaf: cstring, flags: posix.AT_Flags = {}) {
	status := posix.unlinkat(dir, leaf, flags)
	testing.expect(t, status == .OK || posix.errno() == .ENOENT)
}

@(private = "file")
held_input_test_close :: proc(t: ^testing.T, fixture: ^Held_Input_Test_Dir) {
	if fixture.dir >= 0 {
		for leaf in ([?]cstring{FIRST_LEAF, SECOND_LEAF, CASE_LEAF, "extra", "old"}) {
			held_input_test_remove(t, fixture.dir, leaf)
		}
		testing.expect_value(t, posix.close(fixture.dir), posix.result.OK)
	}
	if fixture.parent >= 0 {
		held_input_test_remove(t, fixture.parent, "alias")
		held_input_test_remove(t, fixture.parent, "corpus", {.REMOVEDIR})
		held_input_test_remove(t, fixture.parent, "moved", {.REMOVEDIR})
		testing.expect_value(t, posix.close(fixture.parent), posix.result.OK)
	}
	if fixture.created {
		testing.expect_value(t, posix.rmdir(cstring(raw_data(fixture.path[:]))), posix.result.OK)
	}
}

@(private = "file")
held_input_test_put :: proc(t: ^testing.T, dir: posix.FD, leaf: cstring, data: string) -> bool {
	fd := posix.openat(dir, leaf, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) do return false
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	bytes := transmute([]u8)data
	for at := 0; at < len(bytes); {
		remaining := len(bytes) - at
		n := posix.pwrite(fd, raw_data(bytes[at:]), uint(remaining), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, n > 0 && n <= len(bytes) - at) do return false
		at += int(n)
	}
	return true
}

@(private = "file")
held_input_test_entry :: proc(name, wire: string, rows: u64 = 1) -> Entry {
	return {name, rows, u64(len(wire)), dd.digest_bytes(transmute([]u8)wire)}
}

@(private = "file")
held_input_test_expect :: proc(t: ^testing.T, got: Retained_Input_Result,
	error: dd.Error, stage: Retained_Input_Stage, index: int,
) {
	testing.expect_value(t, got.first, Retained_Input_Issue{error, stage, index})
	testing.expect_value(t, got.cleanup.error, dd.Error.None)
}

@(test)
work_held_inputs_require_complete_public_inventory :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	one := []Entry{held_input_test_entry(FIRST_LEAF, SMALL_TRACE)}
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", one, .Directed, mem.nil_allocator()),
		.Membership, .Manifest, -1)
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", one, .Invalid, mem.nil_allocator()),
		.Invalid, .Manifest, -1)

	entries: [SEEDED_ENTRIES]Entry
	names: [SEEDED_ENTRIES][24]u8
	total :: 346524099
	for &entry, index in entries {
		entry.name = fmt.bprintf(names[index][:], "%d.itf.json", index)
		entry.rows = SEEDED_ROWS_PER_ENTRY
		entry.bytes = total / SEEDED_ENTRIES
		if index < total % SEEDED_ENTRIES do entry.bytes += 1
	}
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], .Seeded, context.allocator),
		.Membership, .Inventory, 0)
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], .Seeded, mem.nil_allocator()),
		.Allocation, .Inventory, -1)
	entries[1].rows -= 1
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], .Seeded, mem.nil_allocator()),
		.Membership, .Manifest, 1)
	entries[1].rows += 1
	entries[1].bytes -= 1
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], .Seeded, mem.nil_allocator()),
		.Membership, .Manifest, -1)
	entries[1].bytes = 346682
	held_input_test_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], .Seeded, mem.nil_allocator()),
		.Bounds, .Manifest, 1)
	parent_stat: posix.stat_t
	testing.expect_value(t, posix.fstat(fixture.parent, &parent_stat), posix.result.OK)
}

@(test)
work_held_inputs_validate_original_bytes_in_order :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	entries := [?]Entry{held_input_test_entry(FIRST_LEAF, SMALL_TRACE), held_input_test_entry(SECOND_LEAF, SMALL_TRACE)}
	// Reverse creation order and use identical bytes on distinct inodes.
	if !held_input_test_put(t, fixture.dir, SECOND_LEAF, SMALL_TRACE) do return
	if !held_input_test_put(t, fixture.dir, FIRST_LEAF, SMALL_TRACE) do return
	allocator := context.allocator
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], .Directed, allocator),
		.None, .None, 0)
	for &entry in entries do entry.sha256[0] ~= 1
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], .Directed, allocator),
		.Pin, .Validate_Trace, 0)
	entries[0].sha256[0] ~= 1
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], .Directed, allocator),
		.Pin, .Validate_Trace, 1)

	if !testing.expect_value(t, posix.unlinkat(fixture.dir, SECOND_LEAF, {}), posix.result.OK) do return
	bad :: SMALL_TRACE + "!"
	if !held_input_test_put(t, fixture.dir, SECOND_LEAF, bad) do return
	entries[1] = held_input_test_entry(SECOND_LEAF, bad)
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], .Directed, allocator),
		.Invalid, .Validate_Trace, 1)
}

@(test)
work_held_inputs_exact_names_and_links :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	entries := []Entry{held_input_test_entry(FIRST_LEAF, SMALL_TRACE)}
	allocator := context.allocator
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Membership, .Inventory, 0)
	if !held_input_test_put(t, fixture.dir, CASE_LEAF, SMALL_TRACE) do return
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Membership, .Inventory, -1)
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, CASE_LEAF, {}), posix.result.OK) do return
	if !held_input_test_put(t, fixture.dir, "old", SMALL_TRACE) do return
	if !testing.expect_value(t, posix.linkat(fixture.dir, "old", fixture.dir, FIRST_LEAF, {}), posix.result.OK) do return
	// Move the other link outside the corpus so exact membership alone would pass.
	if !testing.expect_value(t, posix.renameat(fixture.dir, "old", fixture.parent, "alias"), posix.result.OK) do return
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Identity, .Inventory, 0)
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, FIRST_LEAF, {}), posix.result.OK) do return
	if !testing.expect_value(t, posix.symlinkat("../alias", fixture.dir, FIRST_LEAF), posix.result.OK) do return
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Identity, .Inventory, 0)
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, FIRST_LEAF, {}), posix.result.OK) do return
	if !testing.expect_value(t, posix.mkfifoat(fixture.dir, FIRST_LEAF, {.IRUSR, .IWUSR}), posix.result.OK) do return
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Identity, .Inventory, 0)
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, FIRST_LEAF, {}), posix.result.OK) do return
	if !held_input_test_put(t, fixture.dir, FIRST_LEAF, SMALL_TRACE) do return
	if !held_input_test_put(t, fixture.dir, "extra", "") do return
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Membership, .Inventory, -1)
}

@(test)
work_held_inputs_directory_pin_and_movement :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	entries := []Entry{held_input_test_entry(FIRST_LEAF, SMALL_TRACE)}
	allocator := context.allocator
	for basename in ([?]string{"", ".", "..", "/corpus", "abc/def", "corpus\x00suffix"}) {
		held_input_test_expect(t, observe_retained_inputs(fixture.parent, basename, entries, .Directed, allocator),
			.Invalid, .Directory, -1)
	}
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "Corpus", entries, .Directed, allocator),
		.Identity, .Directory, -1)
	if !testing.expect_value(t, posix.symlinkat("corpus", fixture.parent, "alias"), posix.result.OK) do return
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "alias", entries, .Directed, allocator),
		.Identity, .Directory, -1)

	dir := Retained_Directory{parent = fixture.parent, fd = -1}
	err := retained_directory_open(&dir, "corpus")
	defer if dir.fd >= 0 do testing.expect_value(t, posix.close(dir.fd), posix.result.OK)
	if !testing.expect_value(t, err, dd.Error.None) do return
	if !testing.expect_value(t, posix.renameat(fixture.parent, "corpus", fixture.parent, "moved"), posix.result.OK) do return
	if !testing.expect_value(t, posix.mkdirat(fixture.parent, "corpus", posix.S_IRWXU), posix.result.OK) do return
	testing.expect_value(t, retained_directory_check(&dir), dd.Error.Identity)
}

@(test)
work_held_inputs_rechecks_after_read_and_consumption :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened || !held_input_test_put(t, fixture.dir, FIRST_LEAF, SMALL_TRACE) do return
	dir := Retained_Directory{parent = fixture.parent, fd = -1}
	err := retained_directory_open(&dir, "corpus")
	defer if dir.fd >= 0 do testing.expect_value(t, posix.close(dir.fd), posix.result.OK)
	if !testing.expect_value(t, err, dd.Error.None) do return
	fd := posix.openat(fixture.dir, FIRST_LEAF, {.NOFOLLOW, .RDWR, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)

	stamp, stat_error := retained_stat(fd)
	if !testing.expect_value(t, stat_error, dd.Error.None) do return
	bytes: [len(SMALL_TRACE)]u8
	if !testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.None) do return
	if !testing.expect_value(t, retained_file_check(&dir, fd, FIRST_LEAF, stamp), dd.Error.None) do return
	entry := held_input_test_entry(FIRST_LEAF, SMALL_TRACE)
	if !testing.expect_value(t, validate_trace(bytes[:], entry, .Directed), dd.Error.None) do return
	if !testing.expect_value(t, posix.renameat(fixture.dir, FIRST_LEAF, fixture.dir, "old"), posix.result.OK) do return
	if !held_input_test_put(t, fixture.dir, FIRST_LEAF, SMALL_TRACE) do return
	testing.expect_value(t, retained_file_check(&dir, fd, FIRST_LEAF, stamp), dd.Error.Identity)
}

@(test)
work_held_inputs_bounded_file_reads :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	cap :: 12095
	bytes: [cap]u8
	prefix := copy(bytes[:], SMALL_TRACE)
	for &b in bytes[prefix:] do b = ' '
	padded := string(bytes[:])
	entry := held_input_test_entry(FIRST_LEAF, padded)
	entries := []Entry{entry}
	if !held_input_test_put(t, fixture.dir, FIRST_LEAF, padded) do return
	allocator := context.allocator
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.None, .None, 0)
	fd := posix.openat(fixture.dir, FIRST_LEAF, {.NOFOLLOW, .RDWR, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	// Preserve a nonzero descriptor offset while checking full pread and EOF.
	if !testing.expect_value(t, posix.lseek(fd, 1, .SET), posix.off_t(1)) do return
	testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.None)
	testing.expect_value(t, posix.lseek(fd, 0, .CUR), posix.off_t(1))
	if !testing.expect_value(t, posix.ftruncate(fd, cap - 1), posix.result.OK) do return
	testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.Membership)
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Membership, .Inventory, 0)
	if !testing.expect_value(t, posix.ftruncate(fd, cap + 1), posix.result.OK) do return
	testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.Membership)
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.Bounds, .Inventory, 0)
	entries[0].bytes += 1
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, mem.nil_allocator()),
		.Bounds, .Manifest, 0)
}

@(private)
Held_Refusal :: struct {
	backing: mem.Allocator,
	at, calls: int,
	fault: enum { Error, Empty, Short, Owned_Error },
	owned: []u8,
	frees, freed_bytes: int,
	fail_release: bool,
}

@(private)
held_refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Held_Refusal)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		state.calls += 1
		if state.calls == state.at {
			switch state.fault {
			case .Error:
				return nil, .Out_Of_Memory
			case .Empty:
				return nil, nil
			case .Short, .Owned_Error:
				// Keep full backing storage to test the reported extent without an unsafe access.
				block, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
				if err != nil do return block, err
				state.owned = block
				if state.fault == .Short do return block[:size - 1], nil
				return block, .Out_Of_Memory
			}
		}
	}
	if mode == .Free && old != nil && old == raw_data(state.owned) {
		state.frees += 1
		state.freed_bytes = old_size
		_, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, len(state.owned), loc)
		state.owned = nil
		if err == nil && state.fail_release do return nil, .Invalid_Pointer
		return nil, err
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
work_held_inputs_allocation_refusal_and_first_error :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened || !held_input_test_put(t, fixture.dir, FIRST_LEAF, SMALL_TRACE) do return
	entries := []Entry{held_input_test_entry(FIRST_LEAF, SMALL_TRACE)}
	state := Held_Refusal{backing = context.allocator}
	// lifetime: each observation frees its buffers and parser arenas before state ends.
	allocator := mem.Allocator{procedure = held_refuse_allocation, data = &state}
	for stage, position in ([?]Retained_Input_Stage{.Inventory, .Read_Trace, .Validate_Trace}) {
		state.calls, state.at = 0, position + 1
		index := -1 if position == 0 else 0
		held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
			.Allocation, stage, index)
	}
	state.at = 0
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
		.None, .None, 0)

	prior := Retained_Input_Issue{.Pin, .Validate_Trace, 0}
	result := Retained_Input_Result{first = prior}
	retained_cleanup(&result, false, .Close_Trace, 0)
	retained_cleanup(&result, false, .Close_Directory, -1)
	testing.expect_value(t, result.first, prior)
	testing.expect_value(t, result.cleanup, Retained_Input_Issue{.IO, .Close_Trace, 0})
}

@(test)
work_held_inputs_require_storage_at_each_read_boundary :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened || !held_input_test_put(t, fixture.dir, FIRST_LEAF, SMALL_TRACE) do return
	entries := []Entry{held_input_test_entry(FIRST_LEAF, SMALL_TRACE)}
	held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, {}),
		.Allocation, .Inventory, -1)

	stages := [?]Retained_Input_Stage{.Inventory, .Read_Trace}
	lengths := [?]int{size_of(Retained_Stamp), len(SMALL_TRACE)}
	for stage, position in stages {
		index := position - 1
		state := Held_Refusal{backing = context.allocator, at = position + 1, fault = .Empty}
		// lifetime: the walk releases all of its storage before the allocator state ends.
		allocator := mem.Allocator{procedure = held_refuse_allocation, data = &state}
		held_input_test_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator),
			.Allocation, stage, index)
		testing.expect_value(t, state.calls, position + 1)

		state.calls, state.fault, state.fail_release = 0, .Short, true
		result := observe_retained_inputs(fixture.parent, "corpus", entries, .Directed, allocator)
		testing.expect_value(t, result.first, Retained_Input_Issue{.Allocation, stage, index})
		testing.expect_value(t, result.cleanup, Retained_Input_Issue{.IO, stage, index})
		testing.expect_value(t, state.calls, position + 1)
		testing.expect_value(t, state.frees, 1)
		testing.expect_value(t, state.freed_bytes, lengths[position] - 1)
	}
}
