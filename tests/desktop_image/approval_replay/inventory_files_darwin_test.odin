#+test

#+build darwin
#+vet explicit-allocators

package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
OBSERVE_TEST_LEAF :: "manifest.tsv"
@(private = "file")
OBSERVE_TEST_WIRE :: "invalid line\n"

@(private = "file")
Observe_Test_Dir :: struct {
	path: [1024]u8,
	manifest, corpus: posix.FD,
	created: bool,
}

@(private = "file")
observe_test_open :: proc(t: ^testing.T, fixture: ^Observe_Test_Dir) -> bool {
	fixture.manifest, fixture.corpus = -1, -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	base := string(tmp)
	suffix :: "/noko-approval-observe.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(fixture.path) - len(suffix)) do return false
	copy(fixture.path[:], base)
	copy(fixture.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(fixture.path[:]))
	if !testing.expect(t, path != nil) do return false
	fixture.created = true
	fixture.corpus = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fixture.corpus >= 0) do return false
	if !testing.expect_value(t, posix.mkdirat(fixture.corpus, "manifests", posix.S_IRWXU), posix.result.OK) do return false
	fixture.manifest = posix.openat(fixture.corpus, "manifests", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return testing.expect(t, fixture.manifest >= 0)
}

@(private = "file")
observe_test_remove :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring, flags: posix.AT_Flags = {}) {
	status := posix.unlinkat(parent, leaf, flags)
	testing.expect(t, status == .OK || posix.errno() == .ENOENT)
}

@(private = "file")
observe_test_close :: proc(t: ^testing.T, fixture: ^Observe_Test_Dir) {
	if fixture.manifest >= 0 {
		for leaf in ([?]cstring{OBSERVE_TEST_LEAF, "hard", "sym", "old"}) {
			observe_test_remove(t, fixture.manifest, leaf)
		}
		testing.expect_value(t, posix.close(fixture.manifest), posix.result.OK)
	}
	if fixture.corpus >= 0 {
		observe_test_remove(t, fixture.corpus, "extra", {.REMOVEDIR})
		observe_test_remove(t, fixture.corpus, "manifests", {.REMOVEDIR})
		testing.expect_value(t, posix.close(fixture.corpus), posix.result.OK)
	}
	if fixture.created {
		testing.expect_value(t, posix.rmdir(cstring(raw_data(fixture.path[:]))), posix.result.OK)
	}
}

@(private = "file")
observe_test_write :: proc(t: ^testing.T, parent: posix.FD, wire: string,
	flags: posix.O_Flags = {.CREAT, .EXCL},
) -> bool {
	fd := posix.openat(parent, OBSERVE_TEST_LEAF, flags | {.WRONLY, .NOFOLLOW, .CLOEXEC},
		posix.mode_t{.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) do return false
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	bytes := transmute([]u8)wire
	for offset := 0; offset < len(bytes); {
		remaining := len(bytes) - offset
		n := posix.pwrite(fd, raw_data(bytes[offset:]), uint(remaining), posix.off_t(offset))
		if n < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, n > 0 && n <= remaining) do return false
		offset += int(n)
	}
	return true
}

@(private = "file")
observe_test_repin :: proc(pin: ^Pin, wire: string) {
	// Only private negative tests repin tiny inputs. Retain the independent
	// order and other bounds, and pin these literal bytes before touching disk.
	pin.limits.manifest_bytes = u64(len(wire))
	pin.manifest = dd.digest_bytes(transmute([]u8)wire)
}

@(private = "file")
observe_test_expect :: proc(t: ^testing.T, result: Result, first: Issue, cleanup: Issue = {}) {
	testing.expect_value(t, result.first, first)
	testing.expect_value(t, result.cleanup, cleanup)
	testing.expect_value(t, result.matched, false)
}

@(test)
approval_inventory_files_preflight_borrows_distinct_parents :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, issue, Issue{}) do return
	for leaf in ([?]string{"", ".", "..", "a b", "a/b", "a\x00b", "a\x1fb", "a\x7fb", "é"}) {
		observe_test_expect(t, inventory_observe(-1, -1, leaf, "corpus", &pin, context.allocator),
			{.Invalid, "Arguments", "manifest", -1, -1})
		observe_test_expect(t, inventory_observe(-1, -1, OBSERVE_TEST_LEAF, leaf, &pin, context.allocator),
			{.Invalid, "Arguments", "directory", -1, -1})
	}
	long_leaf: [MANIFEST_NAME_BYTES + 1]u8
	for &b in long_leaf do b = 'a'
	observe_test_expect(t, inventory_observe(-1, -1, string(long_leaf[:]), "corpus", &pin, context.allocator),
		{.Bounds, "Arguments", "manifest", -1, -1})
	observe_test_expect(t, inventory_observe(-1, -1, OBSERVE_TEST_LEAF, string(long_leaf[:]), &pin, context.allocator),
		{.Bounds, "Arguments", "directory", -1, -1})
	observe_test_expect(t, inventory_observe(-1, -1, OBSERVE_TEST_LEAF, "corpus", nil, context.allocator),
		{.Authority, "Manifest_Pin", "pin", -1, -1})
	invalid := pin
	invalid.limits.manifest_bytes = max(u64)
	observe_test_expect(t, inventory_observe(-1, -1, OBSERVE_TEST_LEAF, "corpus", &invalid, context.allocator),
		{.Authority, "Manifest_Pin", "manifest_bytes", -1, -1})
	observe_test_expect(t, inventory_observe(-1, -1, OBSERVE_TEST_LEAF, "corpus", &pin, {}),
		{.Allocation, "Read_Manifest", "bytes", -1, -1})

	fixture: Observe_Test_Dir
	opened := observe_test_open(t, &fixture)
	defer observe_test_close(t, &fixture)
	if !opened do return
	duplicate := posix.dup(fixture.manifest)
	if !testing.expect(t, duplicate >= 0) do return
	defer testing.expect_value(t, posix.close(duplicate), posix.result.OK)
	observe_test_expect(t, inventory_observe(fixture.manifest, duplicate, OBSERVE_TEST_LEAF, "corpus", &pin, context.allocator),
		{.Identity, "Corpus_Parent", "identity", -1, -1})
	observe_test_expect(t, inventory_observe(fixture.manifest, -1, OBSERVE_TEST_LEAF, "corpus", &pin, context.allocator),
		{.IO, "Corpus_Parent", "fd", -1, -1})
	observe_test_expect(t, inventory_observe(fixture.manifest, fixture.corpus, string(long_leaf[:MANIFEST_NAME_BYTES]),
		"corpus", &pin, context.allocator), {.Identity, "Open_Manifest", "name", -1, -1})
	// All borrowed descriptors are closed by their test owners.
}

@(test)
approval_inventory_files_rejects_aliases_special_files_and_size_drift :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, issue, Issue{}) do return
	observe_test_repin(&pin, OBSERVE_TEST_WIRE)
	fixture: Observe_Test_Dir
	opened := observe_test_open(t, &fixture)
	defer observe_test_close(t, &fixture)
	if !opened do return
	m, c := fixture.manifest, fixture.corpus
	allocator := context.allocator

	if !observe_test_write(t, m, "") do return
	observe_test_expect(t, inventory_observe(m, c, OBSERVE_TEST_LEAF, "corpus", &pin, allocator),
		{.Membership, "Open_Manifest", "bytes", -1, -1})
	if !observe_test_write(t, m, OBSERVE_TEST_WIRE + "x", {.TRUNC}) do return
	observe_test_expect(t, inventory_observe(m, c, OBSERVE_TEST_LEAF, "corpus", &pin, allocator),
		{.Bounds, "Open_Manifest", "bytes", -1, -1})
	if !observe_test_write(t, m, OBSERVE_TEST_WIRE, {.TRUNC}) do return
	observe_test_expect(t, inventory_observe(m, c, "Manifest.tsv", "corpus", &pin, allocator),
		{.Identity, "Open_Manifest", "name", -1, -1})
	if !testing.expect_value(t, posix.symlinkat(OBSERVE_TEST_LEAF, m, "sym"), posix.result.OK) do return
	observe_test_expect(t, inventory_observe(m, c, "sym", "corpus", &pin, allocator),
		{.Identity, "Open_Manifest", "identity", -1, -1})
	if !testing.expect_value(t, posix.linkat(m, OBSERVE_TEST_LEAF, m, "hard", {}), posix.result.OK) do return
	observe_test_expect(t, inventory_observe(m, c, OBSERVE_TEST_LEAF, "corpus", &pin, allocator),
		{.Identity, "Open_Manifest", "identity", -1, -1})
	observe_test_expect(t, inventory_observe(m, c, "hard", "corpus", &pin, allocator),
		{.Identity, "Open_Manifest", "identity", -1, -1})
	observe_test_expect(t, inventory_observe(m, c, "missing", "corpus", &pin, allocator),
		{.Identity, "Open_Manifest", "name", -1, -1})
	observe_test_expect(t, inventory_observe(c, m, "manifests", "corpus", &pin, allocator),
		{.Identity, "Open_Manifest", "identity", -1, -1})
}

@(test)
approval_inventory_files_checks_digest_before_manifest_syntax :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, issue, Issue{}) do return
	fixture: Observe_Test_Dir
	opened := observe_test_open(t, &fixture)
	defer observe_test_close(t, &fixture)
	if !opened do return
	// An exact-length clone with bad bytes must fail on the compiled pin.
	wire, allocation := strings.repeat(" ", int(pin.limits.manifest_bytes), context.allocator)
	if !testing.expect_value(t, allocation, mem.Allocator_Error(nil)) do return
	defer delete(wire, context.allocator)
	if !observe_test_write(t, fixture.manifest, wire) do return
	observe_test_expect(t, inventory_observe(fixture.manifest, fixture.corpus, OBSERVE_TEST_LEAF, "corpus", &pin,
		context.allocator), {.Pin, "Manifest", "sha256", -1, -1})

	observe_test_repin(&pin, OBSERVE_TEST_WIRE)
	if !observe_test_write(t, fixture.manifest, OBSERVE_TEST_WIRE, {.TRUNC}) do return
	observe_test_expect(t, inventory_observe(fixture.manifest, fixture.corpus, OBSERVE_TEST_LEAF, "corpus", &pin,
		context.allocator), {.Invalid, "Manifest_Decode", "line", 0, -1})
}

@(private = "file")
Observe_Test_Fault :: enum {
	Empty, Error, Short, Owned_Error, Release_Error, Replace, Truncate, Grow, Corpus_Parent, Close,
}

@(private = "file")
Observe_Test_Allocator :: struct {
	t: ^testing.T,
	backing: mem.Allocator,
	manifest, corpus, probe_fd: posix.FD,
	fault: Observe_Test_Fault,
	owned: []u8,
	requested, freed, calls, frees: int,
}

@(private = "file")
observe_test_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Observe_Test_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		state.calls += 1
		state.requested = size
		#partial switch state.fault {
		case .Empty:
			return nil, nil
		case .Error:
			return nil, .Out_Of_Memory
		case .Replace:
			if testing.expect_value(state.t, posix.renameat(state.manifest, OBSERVE_TEST_LEAF,
				state.manifest, "old"), posix.result.OK) {
				observe_test_write(state.t, state.manifest, OBSERVE_TEST_WIRE)
				testing.expect_value(state.t, posix.unlinkat(state.manifest, "old", {}), posix.result.OK)
			}
		case .Truncate:
			observe_test_write(state.t, state.manifest, "", {.TRUNC})
		case .Grow:
			observe_test_write(state.t, state.manifest, OBSERVE_TEST_WIRE + "x", {.TRUNC})
		case .Corpus_Parent:
			testing.expect_value(state.t, posix.mkdirat(state.corpus, "extra", posix.S_IRWXU), posix.result.OK)
		}
		block, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
		if err != nil do return block, err
		state.owned = block
		if state.fault == .Short do return block[:size - 1], nil
		if state.fault == .Owned_Error do return block, .Out_Of_Memory
		return block, nil
	case .Free:
		state.frees += 1
		state.freed = old_size
		testing.expect_value(state.t, old, rawptr(raw_data(state.owned)))
		_, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, len(state.owned), loc)
		state.owned = nil
		if err != nil do return nil, err
		if state.fault == .Release_Error do return nil, .Invalid_Pointer
		if state.fault == .Close {
			// The serial test reserved this slot before invoking the reader.
			// Verify it is the exact manifest vnode before faulting its close.
			held, held_error := retained_stat(state.probe_fd)
			named, named_error := retained_stat(state.manifest, OBSERVE_TEST_LEAF)
			if testing.expect_value(state.t, held_error, dd.Error.None) &&
			   testing.expect_value(state.t, named_error, dd.Error.None) &&
			   testing.expect_value(state.t, held, named) {
				testing.expect_value(state.t, posix.close(state.probe_fd), posix.result.OK)
			}
		}
		return nil, nil
	case:
		return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	}
}

@(test)
approval_inventory_files_rechecks_after_exact_read :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, issue, Issue{}) do return
	observe_test_repin(&pin, OBSERVE_TEST_WIRE)
	for test in ([?]struct {fault: Observe_Test_Fault, issue: Issue}{
		{.Replace, {.Identity, "After_Manifest_Read", "held", -1, -1}},
		{.Truncate, {.Membership, "Read_Manifest", "bytes", -1, -1}},
		{.Grow, {.Membership, "Read_Manifest", "bytes", -1, -1}},
		{.Corpus_Parent, {.Identity, "Corpus_Parent", "stamp", -1, -1}},
	}) {
		fixture: Observe_Test_Dir
		opened := observe_test_open(t, &fixture)
		defer observe_test_close(t, &fixture)
		if !opened || !observe_test_write(t, fixture.manifest, OBSERVE_TEST_WIRE) do return
		state := Observe_Test_Allocator{t = t, backing = context.allocator, manifest = fixture.manifest,
			corpus = fixture.corpus, fault = test.fault}
		observe_test_expect(t, inventory_observe(fixture.manifest, fixture.corpus, OBSERVE_TEST_LEAF, "corpus", &pin,
			{observe_test_allocator, &state}), test.issue)
		testing.expect_value(t, state.calls, 1)
		testing.expect_value(t, state.frees, 1)
		testing.expect_value(t, state.freed, len(OBSERVE_TEST_WIRE))
	}
}

@(test)
approval_inventory_files_releases_exact_allocator_storage :: proc(t: ^testing.T) {
	order: [APPROVAL_CONTINUATION_COUNT]Expected
	pin, issue := inventory_pin(.Continuation, order[:])
	if !testing.expect_value(t, issue, Issue{}) do return
	observe_test_repin(&pin, OBSERVE_TEST_WIRE)
	fixture: Observe_Test_Dir
	opened := observe_test_open(t, &fixture)
	defer observe_test_close(t, &fixture)
	if !opened || !observe_test_write(t, fixture.manifest, OBSERVE_TEST_WIRE) do return
	for test in ([?]struct {fault: Observe_Test_Fault, frees, freed: int}{
		{.Empty, 0, 0}, {.Error, 0, 0}, {.Short, 1, len(OBSERVE_TEST_WIRE) - 1},
		{.Owned_Error, 1, len(OBSERVE_TEST_WIRE)}, {.Release_Error, 1, len(OBSERVE_TEST_WIRE)},
	}) {
		state := Observe_Test_Allocator{t = t, backing = context.allocator, fault = test.fault}
		result := inventory_observe(fixture.manifest, fixture.corpus, OBSERVE_TEST_LEAF, "corpus", &pin,
			{observe_test_allocator, &state})
		if test.fault == .Release_Error {
			observe_test_expect(t, result, {.Invalid, "Manifest_Decode", "line", 0, -1},
				{.IO, "Manifest_Release", "bytes", -1, -1})
		} else {
			observe_test_expect(t, result, {.Allocation, "Read_Manifest", "bytes", -1, -1})
		}
		testing.expect_value(t, state.calls, 1)
		testing.expect_value(t, state.requested, len(OBSERVE_TEST_WIRE))
		testing.expect_value(t, state.frees, test.frees)
		testing.expect_value(t, state.freed, test.freed)
	}
}

// Only perform an actual descriptor fault with a serial runner so another
// test cannot allocate the released descriptor number before cleanup.
when #config(ODIN_TEST_THREADS, 0) == 1 {
	@(test)
	approval_inventory_files_holds_manifest_through_release_and_reports_close_fault :: proc(t: ^testing.T) {
		order: [APPROVAL_CONTINUATION_COUNT]Expected
		pin, issue := inventory_pin(.Continuation, order[:])
		if !testing.expect_value(t, issue, Issue{}) do return
		observe_test_repin(&pin, OBSERVE_TEST_WIRE)
		fixture: Observe_Test_Dir
		opened := observe_test_open(t, &fixture)
		defer observe_test_close(t, &fixture)
		if !opened || !observe_test_write(t, fixture.manifest, OBSERVE_TEST_WIRE) do return

		slot := posix.dup(fixture.manifest)
		if !testing.expect(t, slot >= 0) do return
		if !testing.expect_value(t, posix.close(slot), posix.result.OK) do return
		state := Observe_Test_Allocator{t = t, backing = context.allocator, manifest = fixture.manifest,
			probe_fd = slot, fault = .Close}
		observe_test_expect(t, inventory_observe(fixture.manifest, fixture.corpus, OBSERVE_TEST_LEAF, "corpus", &pin,
			{observe_test_allocator, &state}), {.Invalid, "Manifest_Decode", "line", 0, -1},
			{.IO, "Close_Manifest", "fd", -1, -1})
		testing.expect_value(t, state.frees, 1)
	}
}
