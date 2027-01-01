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
HELD_FIRST :: "first.itf.json"
@(private = "file")
HELD_SECOND :: "second.itf.json"
@(private = "file")
HELD_ALIAS :: "First.itf.json"
@(private = "file")
HELD_LIMITS :: Limits{depth = 5, trace_bytes = 136657, trace_rows = 305}
@(private = "file")
HELD_CURSOR :: `{"pc":{"#bigint":"1"},"lane":{"#bigint":"0"},"number":{"#bigint":"0"},"carry":{"#bigint":"0"},"scope":{"#bigint":"0"}}`
@(private = "file")
HELD_ROW_PREFIX :: `,"audit":` + HELD_CURSOR + `,"cursor":` + HELD_CURSOR
@(private = "file")
HELD_INIT :: `{"#meta":{"index":0}` + HELD_ROW_PREFIX +
	`,"edge":{"offer":{"#bigint":"0"},"sample":{"#bigint":"0"},"disposition":{"#bigint":"0"},"output":{"#bigint":"0"},"effect":{"#bigint":"0"},"next":{"#bigint":"1"}}}`
@(private = "file")
HELD_STEP :: HELD_ROW_PREFIX +
	`,"edge":{"offer":{"#bigint":"2"},"sample":{"#bigint":"1"},"disposition":{"#bigint":"4"},"output":{"#bigint":"0"},"effect":{"#bigint":"0"},"next":{"#bigint":"1"}}}`
@(private = "file")
HELD_TRACE_HEAD :: `{"#meta":{"format":"ITF","status":"ok","source":"specs/desktopimageapproval.qnt",` +
	`"format-description":"https://apalache-mc.org/docs/adr/015adr-trace.html",` +
	`"description":"Created by Quint on Fri Jan 01 2027 06:59:03 GMT+0900 (Japan Standard Time)","timestamp":1798754343440},` +
	`"vars":["audit","cursor","edge"],"states":[` + HELD_INIT
@(private = "file")
HELD_TRACE :: HELD_TRACE_HEAD + "]}"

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
		for leaf in ([?]cstring{HELD_FIRST, HELD_SECOND, HELD_ALIAS, "extra", "old"}) {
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
Held_Refusal :: struct {
	backing: mem.Allocator,
	at, calls: int,
	fault: enum { Error, Empty, Short, Owned_Error, Release_Error },
	owned: []u8,
	frees, freed_bytes: int,
	fail_release: bool,
}

@(private = "file")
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
			case .Short, .Owned_Error, .Release_Error:
				block, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
				if err != nil do return block, err
				state.owned = block
				if state.fault == .Short do return block[:size - 1], nil
				if state.fault == .Release_Error do return block, nil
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

@(private = "file")
held_expect :: proc(t: ^testing.T, result: Result, first: Issue, cleanup: Issue = {}) {
	testing.expect_value(t, result.first, first)
	testing.expect_value(t, result.cleanup, cleanup)
	testing.expect_value(t, result.matched, first.err == .None && cleanup.err == .None)
}

// A full-sized synthetic manifest exercises the production entry point.
// One generated trace reaches both continuation maxima. Nothing here
// stands in for an original Q file or gives retained corpus credit.
@(test)
approval_held_inventory_requires_complete_independent_pin :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return

	wire: [int(HELD_LIMITS.trace_bytes)]u8
	n := copy(wire[:], HELD_TRACE_HEAD)
	for index in 1 ..< int(HELD_LIMITS.trace_rows) {
		n += len(fmt.bprintf(wire[n:], `,{{"#meta":{{"index":%d}}`, index))
		n += copy(wire[n:], HELD_STEP)
	}
	n += copy(wire[n:], "]}")
	if !testing.expect(t, n < len(wire)) do return
	for &byte in wire[n:] do byte = ' '

	names: [APPROVAL_CONTINUATION_COUNT][32]u8
	entries: [APPROVAL_CONTINUATION_COUNT]Entry
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	limits := HELD_LIMITS
	limits.count = len(entries)
	limits.manifest_bytes = 1
	written := 0
	defer {
		for &name in names[:written] {
			held_input_test_remove(t, fixture.dir, cstring(raw_data(name[:])))
		}
	}
	for &entry, index in entries {
		name := fmt.bprintf(names[index][:], "trace_%d.itf.json", index)
		entry = held_input_test_entry(name, HELD_TRACE)
		if index == 0 do entry = held_input_test_entry(name, string(wire[:]), limits.trace_rows)
		order[index] = {name, entry.rows}
		limits.bytes += entry.bytes
		limits.rows += entry.rows
	}
	pin := Pin{corpus = .Continuation, limits = limits, order = order[:]}
	pin.key[0], pin.manifest[0] = 1, 2 // Synthetic independent pin for prevalidated entries.
	allocator := context.allocator
	// Invalid parent and allocator prove that rejection precedes acquisition.
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], nil, {}),
		{.Authority, "Manifest_Pin", "pin", -1, -1})
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[1:], &pin, {}),
		{.Membership, "Manifest_Order", "count", -1, -1})

	entries[1], entries[2] = entries[2], entries[1]
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], &pin, {}),
		{.Identity, "Manifest_Order", "name", 1, -1})
	entries[1], entries[2] = entries[2], entries[1]
	good := entries[1]
	entries[1].bytes = limits.trace_bytes + 1
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], &pin, {}),
		{.Bounds, "Manifest_Order", "trace_bytes", 1, -1})
	entries[1] = good
	entries[1].rows = limits.trace_rows + 1
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], &pin, {}),
		{.Bounds, "Manifest_Order", "trace_rows", 1, -1})
	entries[1] = good
	entries[1].bytes = 0
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], &pin, {}),
		{.Invalid, "Manifest_Order", "bytes", 1, -1})
	entries[1] = good
	entries[1].bytes += 1
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], &pin, {}),
		{.Membership, "Manifest_Order", "bytes", -1, -1})
	entries[1] = good

	pin.limits.bytes, pin.limits.trace_bytes = max(u64), max(u64) - u64(len(entries))
	held_expect(t, validate_retained_inputs(-1, "corpus", entries[:], &pin, {}),
		{.Bounds, "Manifest_Pin", "trace_bytes", -1, -1})
	pin.limits = limits

	for _, index in entries {
		data := string(wire[:]) if index == 0 else HELD_TRACE
		written += 1
		if !held_input_test_put(t, fixture.dir, cstring(raw_data(names[index][:])), data) do return
	}
	held_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], &pin, allocator), {})
	entries[1].sha256[0] ~= 1
	held_expect(t, validate_retained_inputs(fixture.parent, "corpus", entries[:], &pin, allocator),
		{.Pin, "Trace_Pin", "sha256", 1, -1})
}

@(test)
approval_held_checks_exact_order_and_decoder_row :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	entries := [?]Entry{held_input_test_entry(HELD_FIRST, HELD_TRACE), held_input_test_entry(HELD_SECOND, HELD_TRACE)}
	// Identical bytes are permitted on distinct inodes, independent of creation order.
	if !held_input_test_put(t, fixture.dir, HELD_SECOND, HELD_TRACE) do return
	if !held_input_test_put(t, fixture.dir, HELD_FIRST, HELD_TRACE) do return
	allocator := context.allocator
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], HELD_LIMITS, allocator), {})
	for &entry in entries do entry.sha256[0] ~= 1
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], HELD_LIMITS, allocator),
		{.Pin, "Trace_Pin", "sha256", 0, -1})
	entries[0].sha256[0] ~= 1
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], HELD_LIMITS, allocator),
		{.Pin, "Trace_Pin", "sha256", 1, -1})

	if !testing.expect_value(t, posix.unlinkat(fixture.dir, HELD_SECOND, {}), posix.result.OK) do return
	bad :: HELD_TRACE_HEAD + `,{"#meta":{"index":2}` + HELD_STEP + "]}"
	if !held_input_test_put(t, fixture.dir, HELD_SECOND, bad) do return
	entries[1] = held_input_test_entry(HELD_SECOND, bad, 2)
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries[:], HELD_LIMITS, allocator),
		{.Invalid, "Trace_Row", "states", 1, 1})
}

@(test)
approval_held_rejects_missing_extra_and_aliases :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	entries := []Entry{held_input_test_entry(HELD_FIRST, HELD_TRACE)}
	allocator := context.allocator
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Membership, "Retained_Inventory", "name", 0, -1})
	if !held_input_test_put(t, fixture.dir, HELD_ALIAS, HELD_TRACE) do return
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Membership, "Retained_Inventory", "name", -1, -1})
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, HELD_ALIAS, {}), posix.result.OK) do return
	if !held_input_test_put(t, fixture.parent, "alias", HELD_TRACE) do return
	if !testing.expect_value(t, posix.linkat(fixture.parent, "alias", fixture.dir, HELD_FIRST, {}), posix.result.OK) do return
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Identity, "Retained_Inventory", "identity", 0, -1})
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, HELD_FIRST, {}), posix.result.OK) do return
	if !testing.expect_value(t, posix.symlinkat("../alias", fixture.dir, HELD_FIRST), posix.result.OK) do return
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Identity, "Retained_Inventory", "identity", 0, -1})
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, HELD_FIRST, {}), posix.result.OK) do return
	if !testing.expect_value(t, posix.mkfifoat(fixture.dir, HELD_FIRST, {.IRUSR, .IWUSR}), posix.result.OK) do return
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Identity, "Retained_Inventory", "identity", 0, -1})
	if !testing.expect_value(t, posix.unlinkat(fixture.dir, HELD_FIRST, {}), posix.result.OK) do return
	if !held_input_test_put(t, fixture.dir, HELD_FIRST, HELD_TRACE) do return
	if !held_input_test_put(t, fixture.dir, "extra", "") do return
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Membership, "Retained_Inventory", "name", -1, -1})
}

@(test)
approval_held_rechecks_named_directory_and_parent :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	entries := []Entry{held_input_test_entry(HELD_FIRST, HELD_TRACE)}
	allocator := context.allocator
	for name in ([?]string{"", ".", "..", "/corpus", "name/leaf", "corpus\x00bad"}) {
		held_expect(t, observe_retained_inputs(fixture.parent, name, entries, HELD_LIMITS, allocator),
			{.Invalid, "Retained_Directory", "name", -1, -1})
	}
	held_expect(t, observe_retained_inputs(fixture.parent, "Corpus", entries, HELD_LIMITS, allocator),
		{.Identity, "Retained_Directory", "name", -1, -1})
	if !testing.expect_value(t, posix.symlinkat("corpus", fixture.parent, "alias"), posix.result.OK) do return
	held_expect(t, observe_retained_inputs(fixture.parent, "alias", entries, HELD_LIMITS, allocator),
		{.Identity, "Retained_Directory", "name", -1, -1})

	dir := Retained_Directory{parent = fixture.parent, fd = -1}
	err := retained_directory_open(&dir, "corpus")
	defer if dir.fd >= 0 do testing.expect_value(t, posix.close(dir.fd), posix.result.OK)
	if !testing.expect_value(t, err, dd.Error.None) do return
	if !testing.expect_value(t, posix.unlinkat(fixture.parent, "alias", {}), posix.result.OK) do return
	testing.expect_value(t, retained_directory_check(&dir), dd.Error.Identity)
	// Refresh only the parent to isolate replacement of the named directory.
	parent_stamp, stat_err := retained_stat(fixture.parent)
	if !testing.expect_value(t, stat_err, dd.Error.None) do return
	dir.parent_stamp = parent_stamp
	if !testing.expect_value(t, retained_directory_check(&dir), dd.Error.None) do return
	if !testing.expect_value(t, posix.renameat(fixture.parent, "corpus", fixture.parent, "moved"), posix.result.OK) do return
	if !testing.expect_value(t, posix.mkdirat(fixture.parent, "corpus", posix.S_IRWXU), posix.result.OK) do return
	parent_stamp, stat_err = retained_stat(fixture.parent)
	if !testing.expect_value(t, stat_err, dd.Error.None) do return
	dir.parent_stamp = parent_stamp
	testing.expect_value(t, retained_directory_check(&dir), dd.Error.Identity)
}

@(test)
approval_held_final_scan_detects_replacement :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened || !held_input_test_put(t, fixture.dir, HELD_FIRST, HELD_TRACE) do return
	dir := Retained_Directory{parent = fixture.parent, fd = -1}
	err := retained_directory_open(&dir, "corpus")
	defer if dir.fd >= 0 do testing.expect_value(t, posix.close(dir.fd), posix.result.OK)
	if !testing.expect_value(t, err, dd.Error.None) do return
	fd := posix.openat(fixture.dir, HELD_FIRST, {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)

	entry := held_input_test_entry(HELD_FIRST, HELD_TRACE)
	entries := []Entry{entry}
	stamps: [1]Retained_Stamp
	limit := int(HELD_LIMITS.trace_bytes)
	if !testing.expect_value(t, retained_scan(&dir, entries, stamps[:], limit, true), Result{}) do return
	bytes: [len(HELD_TRACE)]u8
	if !testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.None) do return
	if !testing.expect_value(t, retained_file_check(&dir, fd, HELD_FIRST, stamps[0]), dd.Error.None) do return

	rows: [1]Row
	count, issue := decode_trace(bytes[:], entry, HELD_LIMITS, rows[:])
	if !testing.expect_value(t, issue, Issue{}) || !testing.expect_value(t, count, 1) do return
	if !testing.expect_value(t, posix.renameat(fixture.dir, HELD_FIRST, fixture.parent, "alias"), posix.result.OK) do return
	if !held_input_test_put(t, fixture.dir, HELD_FIRST, HELD_TRACE) do return
	testing.expect_value(t, retained_file_check(&dir, fd, HELD_FIRST, stamps[0]), dd.Error.Identity)

	// The exact listing is restored, but the retained identity has changed.
	// Refresh the directory stamp to exercise the entry comparison directly.
	new_stamp, stat_err := retained_stat(dir.fd)
	if !testing.expect_value(t, stat_err, dd.Error.None) do return
	dir.stamp = new_stamp
	held_expect(t, retained_scan(&dir, entries, stamps[:], limit, false),
		{.Identity, "Retained_Final_Inventory", "stamp", 0, -1})
}

@(test)
approval_held_enforces_size_and_exact_eof :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened do return
	cap :: int(HELD_LIMITS.trace_bytes)
	bytes: [cap]u8
	n := copy(bytes[:], HELD_TRACE)
	for &byte in bytes[n:] do byte = ' '
	padded := string(bytes[:])
	entries := []Entry{held_input_test_entry(HELD_FIRST, padded)}
	if !held_input_test_put(t, fixture.dir, HELD_FIRST, padded) do return
	allocator := context.allocator
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator), {})
	fd := posix.openat(fixture.dir, HELD_FIRST, {.NOFOLLOW, .RDWR, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	if !testing.expect_value(t, posix.lseek(fd, 1, .SET), posix.off_t(1)) do return
	testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.None)
	testing.expect_value(t, posix.lseek(fd, 0, .CUR), posix.off_t(1))
	if !testing.expect_value(t, posix.ftruncate(fd, posix.off_t(cap - 1)), posix.result.OK) do return
	testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.Membership)
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Membership, "Retained_Inventory", "bytes", 0, -1})
	if !testing.expect_value(t, posix.ftruncate(fd, posix.off_t(cap + 1)), posix.result.OK) do return
	testing.expect_value(t, retained_read_bytes(fd, bytes[:]), dd.Error.Membership)
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Bounds, "Retained_Inventory", "bytes", 0, -1})
}

@(test)
approval_held_storage_and_cleanup_fail_closed :: proc(t: ^testing.T) {
	fixture: Held_Input_Test_Dir
	opened := held_input_test_open(t, &fixture)
	defer held_input_test_close(t, &fixture)
	if !opened || !held_input_test_put(t, fixture.dir, HELD_FIRST, HELD_TRACE) do return
	entries := []Entry{held_input_test_entry(HELD_FIRST, HELD_TRACE)}
	failures := [?]Issue{
		{.Allocation, "Retained_Inventory", "stamps", -1, -1},
		{.Allocation, "Retained_Read_Trace", "bytes", 0, -1},
		{.Allocation, "Trace_Output", "rows", 0, -1},
	}
	lengths := [?]int{size_of(Retained_Stamp), len(HELD_TRACE), size_of(Row)}
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, {}), failures[0])

	state := Held_Refusal{backing = context.allocator}
	// lifetime: the walk destroys every buffer and parser arena before state ends.
	allocator := mem.Allocator{procedure = held_refuse_allocation, data = &state}
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator), {})
	allocation_count := state.calls
	if !testing.expect(t, allocation_count > len(failures)) do return
	for at in 1 ..= allocation_count {
		state.calls, state.at = 0, at
		result := observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator)
		if at <= len(failures) {
			held_expect(t, result, failures[at - 1])
		} else {
			testing.expect(t, !result.matched)
			testing.expect_value(t, result.first.err, dd.Error.Allocation)
			testing.expect_value(t, result.first.entry, 0)
			testing.expect_value(t, result.cleanup, Issue{})
		}
	}
	for failure, position in failures {
		for fault in ([?]type_of(state.fault){.Empty, .Short, .Owned_Error}) {
			state.calls, state.at, state.frees = 0, position + 1, 0
			state.fault = fault
			state.fail_release = true
			cleanup := failure
			cleanup.err = .IO
			if fault == .Empty do cleanup = {}
			held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator), failure, cleanup)
			if fault != .Empty {
				testing.expect_value(t, state.frees, 1)
				testing.expect_value(t, state.freed_bytes, lengths[position] - 1 if fault == .Short else lengths[position])
			}
			testing.expect(t, state.owned == nil)
		}
	}

	// Simulate a reported release failure after the complete trace was read
	// and decoded. Even a successful decode cannot publish a match.
	state.calls, state.at, state.frees = 0, 2, 0
	state.fault, state.fail_release = .Release_Error, true
	release := Issue{.IO, "Retained_Read_Trace", "bytes", 0, -1}
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator), release, release)
	testing.expect_value(t, state.frees, 1)
	testing.expect_value(t, state.freed_bytes, len(HELD_TRACE))

	entries[0].sha256[0] ~= 1
	state.calls = 0
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator),
		{.Pin, "Trace_Pin", "sha256", 0, -1}, release)
	entries[0].sha256[0] ~= 1

	// Exercise the production close path on an invalid descriptor without
	// risking a second close of a descriptor the process could have reused.
	result := Result{first = {.Pin, "Trace_Pin", "sha256", 0, -1}}
	retained_close(&result, -1, "Retained_Close_Trace", 0)
	retained_close(&result, -1, "Retained_Close_Directory")
	held_expect(t, result, {.Pin, "Trace_Pin", "sha256", 0, -1}, {.IO, "Retained_Close_Trace", "fd", 0, -1})
	state.at = 0
	held_expect(t, observe_retained_inputs(fixture.parent, "corpus", entries, HELD_LIMITS, allocator), {})
	parent, err := retained_stat(fixture.parent)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect(t, posix.S_ISDIR(parent.mode))
}
