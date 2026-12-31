#+test

#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"
import q "../../../vendor/raven/quint-odin"

@(test)
work_inventory_cli_refuses_dispatch_and_nonexact_pins_before_io :: proc(t: ^testing.T) {
	pin := inventory_pin(.Directed)
	directed := []string{"inventory", "directed", pin.digest, "manifest", "corpus"}
	dead := Inventory_Parents{-1, -1}
	tests := [?]struct{args: []string, issue: Inventory_Issue, status: int}{
		{nil, {.Invalid, "Arguments", -1}, 2},
		{{"unknown"}, {.Invalid, "Arguments", 0}, 2},
		{{"candidate", "directed", pin.digest, "manifest", "corpus"}, {.Unsupported, "Field_Fixture_Inventory", 0}, 3},
		{{"replay"}, {.Unsupported, "Field_Fixture_Inventory", 0}, 3},
		{directed[:4], {.Invalid, "Arguments", -1}, 2},
		{{"inventory", "sim", pin.digest, "manifest", "corpus"}, {.Invalid, "Arguments", 1}, 2},
		{{"inventory", "directed", "1C4e075940a173a3877ad75864e100de9da2820cff39cbbe276abe5c42fc9c4b", "manifest", "corpus"}, {.Pin, "Caller_Pin", 2}, 2},
		{{"inventory", "seeded", pin.digest, "manifest", "corpus"}, {.Pin, "Caller_Pin", 2}, 2},
		{{"inventory", "directed", pin.digest, "../manifest", "corpus"}, {.Invalid, "Arguments", 3}, 2},
		{{"inventory", "directed", pin.digest, "manifest", "/corpus"}, {.Invalid, "Arguments", 4}, 2},
		{{"inventory", "directed", pin.digest, "manifest", "corpus\x00"}, {.Invalid, "Arguments", 4}, 2},
	}
	for fixture in tests {
		for allocator in ([?]mem.Allocator{mem.nil_allocator(), {}}) {
			_, result := inventory_command(fixture.args, dead, allocator)
			testing.expect_value(t, result.first, fixture.issue)
			testing.expect_value(t, result.cleanup, Inventory_Issue{})
			testing.expect_value(t, inventory_exit(result), fixture.status)
		}
	}
	_, result := inventory_command(directed, dead, mem.nil_allocator())
	testing.expect_value(t, result.first, Inventory_Issue{.IO, "Manifest_Parent", -1})
	testing.expect_value(t, result.cleanup, Inventory_Issue{.IO, "Close_Corpus_Parent", -1})
	testing.expect_value(t, inventory_exit(result), 3)

	_, issue := inventory_request({"inventory", "seeded", inventory_pin(.Seeded).digest, "manifest", "corpus"})
	testing.expect_value(t, issue.error, dd.Error.None)
	leaf: [MANIFEST_NAME_BYTES + 1]u8
	for &byte in leaf do byte = 'm'
	testing.expect_value(t, inventory_leaf(string(leaf[:MANIFEST_NAME_BYTES])), dd.Error.None)
	testing.expect_value(t, inventory_leaf(string(leaf[:])), dd.Error.Bounds)
}

@(test)
work_inventory_declaration_oracle_and_manifest_diagnostics :: proc(t: ^testing.T) {
	allocator := context.allocator
	data := transmute([]u8)INVENTORY_DIRECTED_DATA
	digest := dd.digest_bytes(data)
	encoded, allocation := hex.encode(digest[:], allocator)
	if !testing.expect(t, allocation == nil) do return
	defer testing.expect(t, delete(encoded, allocator) == nil)
	testing.expect_value(t, string(encoded), "1f13f36cdfbb781ea2759b7726ed83e3e11c2846aa327851d2b7ac2fffb0001f")

	directed: [DIRECTED_ENTRIES]Directed_Trace
	testing.expect_value(t, inventory_directed(INVENTORY_DIRECTED_DATA, directed[:]), Inventory_Issue{})
	testing.expect_value(t, directed[0], Directed_Trace{"iwc_produce_3_journey_clean_0001_run.itf.json", 22})
	testing.expect_value(t, directed[353], Directed_Trace{"iwc_verify_2_journey_clean_0354_run.itf.json", 16})
	testing.expect_value(t, directed[597], Directed_Trace{"iwc_handoff_4_journey_clean_0598_run.itf.json", 27})
	testing.expect_value(t, inventory_directed("0\tiwc_produce_3_journey_clean_0001_run.itf.json\n", directed[:]),
		Inventory_Issue{.Unsupported, "Directed_Declarations", 0})

	good :: "1\t0.itf.json\t1\t0000000000000000000000000000000000000000000000000000000000000000\n"
	malformed :: good + "01\t1.itf.json\t1\t0000000000000000000000000000000000000000000000000000000000000000\n"
	wire := transmute([]u8)string(malformed)
	entries: [2]Entry
	testing.expect_value(t, inventory_decode(wire, dd.digest_bytes(transmute([]u8)string(good)), entries[:], .Seeded, nil),
		Inventory_Issue{.Pin, "Manifest_Digest", -1})
	testing.expect_value(t, inventory_decode(wire, dd.digest_bytes(wire), entries[:], .Seeded, nil),
		Inventory_Issue{.Invalid, "Manifest_Decode", 1})
	wire = transmute([]u8)string(good)
	testing.expect_value(t, inventory_decode(wire, dd.digest_bytes(wire), entries[:], .Seeded, nil),
		Inventory_Issue{.Membership, "Manifest_Structure", -1})
	testing.expect_value(t, inventory_decode(wire, dd.digest_bytes(wire), nil, .Seeded, nil),
		Inventory_Issue{.Allocation, "Manifest_Decode", 0})
}

@(private = "file")
Inventory_Test_Dir :: struct {
	path: [1024]u8,
	parent, corpus: posix.FD,
	created: bool,
}

@(private = "file")
inventory_test_open :: proc(t: ^testing.T, fixture: ^Inventory_Test_Dir) -> bool {
	fixture.parent, fixture.corpus = -1, -1
	temp := posix.getenv("TMPDIR")
	if !testing.expect(t, temp != nil, "Use a private coordinator TMPDIR") do return false
	base := string(temp)
	tail :: "/noko-inventory.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(fixture.path) - len(tail)) do return false
	copy(fixture.path[:], base)
	copy(fixture.path[len(base):], tail)
	name := posix.mkdtemp(raw_data(fixture.path[:]))
	if !testing.expect(t, name != nil) do return false
	fixture.created = true
	fixture.parent = posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fixture.parent >= 0) do return false
	if !testing.expect_value(t, posix.mkdirat(fixture.parent, "corpus", posix.S_IRWXU), posix.result.OK) do return false
	fixture.corpus = posix.openat(fixture.parent, "corpus", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return testing.expect(t, fixture.corpus >= 0)
}

@(private = "file")
inventory_test_unlink :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring, flags: posix.AT_Flags = {}) {
	status := posix.unlinkat(parent, leaf, flags)
	testing.expect(t, status == .OK || posix.errno() == .ENOENT)
}

@(private = "file")
inventory_test_close :: proc(t: ^testing.T, fixture: ^Inventory_Test_Dir) {
	if fixture.corpus >= 0 do testing.expect_value(t, posix.close(fixture.corpus), posix.result.OK)
	if fixture.parent >= 0 {
		for leaf in ([?]cstring{"manifest", "moved", "alias"}) do inventory_test_unlink(t, fixture.parent, leaf)
		inventory_test_unlink(t, fixture.parent, "corpus", {.REMOVEDIR})
		testing.expect_value(t, posix.close(fixture.parent), posix.result.OK)
	}
	if fixture.created do testing.expect_value(t, posix.rmdir(cstring(raw_data(fixture.path[:]))), posix.result.OK)
}

@(private = "file")
inventory_test_put :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring, data: []u8) -> bool {
	fd := posix.openat(parent, leaf, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) do return false
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	for offset := 0; offset < len(data); {
		remaining := len(data) - offset
		count := posix.pwrite(fd, raw_data(data[offset:]), uint(remaining), posix.off_t(offset))
		if count < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, count > 0 && count <= len(data) - offset) do return false
		offset += int(count)
	}
	return true
}

@(private = "file")
inventory_test_manifest :: proc(t: ^testing.T, parent: posix.FD, name: string) -> Inventory_Manifest {
	value := Inventory_Manifest{parent = parent}
	stamp, err := inventory_parent(parent)
	testing.expect_value(t, err, dd.Error.None)
	value.parent_stamp = stamp
	copy(value.leaf[:], name)
	return value
}

@(test)
work_inventory_manifest_file_shape_and_custody :: proc(t: ^testing.T) {
	fixture: Inventory_Test_Dir
	ok := inventory_test_open(t, &fixture)
	defer { inventory_test_close(t, &fixture) }
	if !ok do return
	parent, allocator := fixture.parent, context.allocator
	bytes := []u8{1, 2, 3}
	if !inventory_test_put(t, parent, "manifest", bytes) do return

	manifest := inventory_test_manifest(t, parent, "manifest")
	source, result := inventory_read_manifest(&manifest, "manifest", 3, allocator)
	testing.expect_value(t, result.first.error, dd.Error.None)
	if !testing.expect_value(t, len(source), 3) do return
	for byte, index in source do testing.expect_value(t, byte, bytes[index])
	testing.expect(t, delete(source, allocator) == nil)

	for probe in ([?]struct{length: int, allocator: mem.Allocator, expected: Inventory_Issue}{
		{2, allocator, {.Bounds, "Open_Manifest", -1}},
		{4, allocator, {.Membership, "Open_Manifest", -1}},
		{3, mem.nil_allocator(), {.Allocation, "Read_Manifest", -1}},
	}) {
		source, result = inventory_read_manifest(&manifest, "manifest", probe.length, probe.allocator)
		testing.expect(t, source == nil)
		testing.expect_value(t, result.first, probe.expected)
		testing.expect_value(t, result.cleanup, Inventory_Issue{})
	}

	for name in ([?]string{"Manifest", "alias"}) {
		if name == "alias" {
			if !testing.expect_value(t, posix.symlinkat("manifest", parent, "alias"), posix.result.OK) do return
		}
		alias := inventory_test_manifest(t, parent, name)
		_, result = inventory_read_manifest(&alias, name, 3, allocator)
		testing.expect_value(t, result.first, Inventory_Issue{.Identity, "Open_Manifest", -1})
	}
	if !testing.expect_value(t, posix.renameat(parent, "manifest", parent, "moved"), posix.result.OK) do return
	if !testing.expect_value(t, posix.mkfifoat(parent, "manifest", {.IRUSR, .IWUSR}), posix.result.OK) do return
	testing.expect_value(t, inventory_manifest_named(&manifest), dd.Error.Identity)
	fifo := inventory_test_manifest(t, parent, "manifest")
	_, result = inventory_read_manifest(&fifo, "manifest", 3, allocator)
	testing.expect_value(t, result.first, Inventory_Issue{.Identity, "Open_Manifest", -1})

	fd := posix.openat(parent, "moved", {.RDWR, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	short, excess: [2]u8
	testing.expect_value(t, retained_read_bytes(fd, excess[:]), dd.Error.Membership)
	if !testing.expect_value(t, posix.ftruncate(fd, 1), posix.result.OK) do return
	testing.expect_value(t, retained_read_bytes(fd, short[:]), dd.Error.Membership)
}

@(test)
work_inventory_cli_preserves_first_issue_and_reports_cleanup :: proc(t: ^testing.T) {
	fixture: Inventory_Test_Dir
	ok := inventory_test_open(t, &fixture)
	defer { inventory_test_close(t, &fixture) }
	if !ok do return
	dup := posix.dup(fixture.parent)
	if !testing.expect(t, dup >= 0) do return
	args := []string{"inventory", "directed", inventory_pin(.Directed).digest, "manifest", "corpus"}
	_, result := inventory_command(args, {dup, -1}, context.allocator)
	testing.expect_value(t, result.first, Inventory_Issue{.IO, "Corpus_Parent", -1})
	testing.expect_value(t, result.cleanup, Inventory_Issue{.IO, "Close_Corpus_Parent", -1})
	_, stat_error := retained_stat(dup)
	testing.expect_value(t, stat_error, dd.Error.IO)
	testing.expect_value(t, inventory_exit(result), 3)

	buffer: [8192]u8
	report := inventory_report(buffer[:], .Directed, result)
	backing := context.allocator
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)
	_, parse_error := q.json_parse(transmute([]u8)report, mem.dynamic_arena_allocator(&arena))
	testing.expect(t, parse_error == nil)
	testing.expect(t, strings.contains(report, `"accepted":false`))
	testing.expect(t, strings.contains(report, `"nativeComparisons":0`))
	testing.expect(t, strings.contains(report, `"stage":"Corpus_Parent","index":-1`))
	testing.expect(t, strings.contains(report, `"stage":"Close_Corpus_Parent","index":-1`))
	testing.expect(t, !inventory_write_report(-1, .Directed, result))

	matched := Inventory_Result{matched = true}
	report = inventory_report(buffer[:], .Seeded, matched)
	testing.expect_value(t, inventory_exit(matched), 0)
	testing.expect(t, strings.contains(report, `"accepted":false,"inventoryMatched":true,"exit":0`))
	testing.expect(t, strings.contains(report, `"validated":{"entries":1000,"rows":1025000,"manifestBytes":89890,"traceBytes":346524099}`))
}

@(private = "file")
inventory_test_trace :: proc(buffer: []u8, rows: u64) -> int {
	header :: `{"#meta":{"format":"ITF","status":"ok","source":"specs/desktopimagework.qnt",` +
		`"format-description":"","description":"","timestamp":0},"vars":["audit","input","output","state"],"states":[`
	inspect :: `,{{"#meta":{{"index":%d}},"audit":%s,` +
		`"input":{{"op":"inspect","sample":{{"#bigint":"0"}}}},"state":%s,` +
		`"output":{{"reply":{{"#bigint":"6"}},"change":{{"#bigint":"0"}}}}}}`
	at := copy(buffer, header + INIT_ROW_JSON)
	if rows > 1 do at += copy(buffer[at:], "," + BAD_BIND_ROW_JSON)
	for row in 2 ..< rows {
		at += len(fmt.bprintf(buffer[at:], inspect, row, STOPPED_PRODUCE_JSON, STOPPED_PRODUCE_JSON))
	}
	return at + copy(buffer[at:], "]}")
}

@(private = "file")
inventory_test_remove_traces :: proc(t: ^testing.T, corpus: posix.FD, directed: []Directed_Trace) {
	for declaration in directed {
		leaf: [MANIFEST_NAME_BYTES + 1]u8
		copy(leaf[:], declaration.name)
		inventory_test_unlink(t, corpus, cstring(raw_data(leaf[:])))
	}
}

@(private = "file")
inventory_test_populate :: proc(t: ^testing.T, corpus: posix.FD, directed: []Directed_Trace,
	manifest: []u8, created: ^int, allocator: mem.Allocator,
) -> int {
	limits := retained_limits(.Directed)
	remaining := int(limits.bytes) - 330 * int(limits.rows)
	at := 0
	buffer: [12095]u8
	for declaration, index in directed {
		// Independently generated equal-sized padding for each declared row.
		// Variations in declaration lengths still hit the exact approved total.
		length := int(declaration.rows) * 330 + remaining / len(directed)
		if index < remaining % len(directed) do length += 1
		if !testing.expect(t, length <= len(buffer)) do return 0
		filled := inventory_test_trace(buffer[:], declaration.rows)
		if !testing.expect(t, filled < length) do return 0
		for &byte in buffer[filled:length] do byte = ' '

		leaf: [MANIFEST_NAME_BYTES + 1]u8
		copy(leaf[:], declaration.name)
		created^ += 1
		if !inventory_test_put(t, corpus, cstring(raw_data(leaf[:])), buffer[:length]) do return 0
		digest := dd.digest_bytes(buffer[:length])
		encoded, err := hex.encode(digest[:], allocator)
		if !testing.expect(t, err == nil) do return 0
		line := fmt.bprintf(manifest[at:], "%d\t%s\t%d\t%s\n", declaration.rows, declaration.name, length, string(encoded))
		testing.expect(t, delete(encoded, allocator) == nil)
		if !testing.expect(t, len(line) > 0 && line[len(line)-1] == '\n') do return 0
		at += len(line)
	}
	return at
}

@(test)
work_inventory_composes_the_full_passive_reader_on_private_synthetic_inputs :: proc(t: ^testing.T) {
	fixture: Inventory_Test_Dir
	ok := inventory_test_open(t, &fixture)
	defer { inventory_test_close(t, &fixture) }
	if !ok do return
	directed: [DIRECTED_ENTRIES]Directed_Trace
	if !testing.expect_value(t, inventory_directed(INVENTORY_DIRECTED_DATA, directed[:]), Inventory_Issue{}) do return
	created := 0
	defer { inventory_test_remove_traces(t, fixture.corpus, directed[:created]) }
	allocator := context.allocator
	wire, allocation := make([]u8, MANIFEST_BYTES, allocator)
	if !testing.expect(t, allocation == nil) do return
	defer testing.expect(t, delete(wire, allocator) == nil)
	count := inventory_test_populate(t, fixture.corpus, directed[:], wire, &created, allocator)
	if !testing.expect(t, count > 0) do return
	manifest := wire[:count]
	if !inventory_test_put(t, fixture.parent, "manifest", manifest) do return
	digest := dd.digest_bytes(manifest)
	encoded, allocation_error := hex.encode(digest[:], allocator)
	if !testing.expect(t, allocation_error == nil) do return
	defer testing.expect(t, delete(encoded, allocator) == nil)
	pin := inventory_pin(.Directed)
	pin.digest = string(encoded)
	pin.manifest_bytes = count
	request := Inventory_Request{.Directed, "manifest", "corpus"}
	parents := Inventory_Parents{fixture.parent, fixture.parent} // Borrow both roles in this test.

	// The public entry refuses the synthetic digest. The composed reader
	// observes the independently pinned fixture with full corpus limits.
	_, rejected := inventory_command({"inventory", "directed", pin.digest, "manifest", "corpus"}, parents, allocator)
	testing.expect_value(t, rejected.first, Inventory_Issue{.Pin, "Caller_Pin", 2})
	observed := inventory_observe(request, parents, pin, allocator)
	testing.expect_value(t, observed.first, Inventory_Issue{})
	testing.expect_value(t, observed.cleanup, Inventory_Issue{})

	// Make the same-length first manifest row structurally wrong, then pin
	// the negative control independently so the digest cannot mask it.
	manifest[1] = '3'
	negative_digest := dd.digest_bytes(manifest)
	entries: [DIRECTED_ENTRIES]Entry
	testing.expect_value(t, inventory_decode(manifest, negative_digest, entries[:], .Directed, directed[:]),
		Inventory_Issue{.Membership, "Manifest_Structure", 0})
	manifest[1] = '2'

	leaf: [MANIFEST_NAME_BYTES + 1]u8
	copy(leaf[:], directed[0].name)
	trace := posix.openat(fixture.corpus, cstring(raw_data(leaf[:])), {.RDWR, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, trace >= 0) do return
	defer testing.expect_value(t, posix.close(trace), posix.result.OK)
	bad: u8 = '!'
	if !testing.expect_value(t, posix.pwrite(trace, &bad, 1, 0), 1) do return
	observed = inventory_observe(request, parents, pin, allocator)
	testing.expect_value(t, observed.first, Inventory_Issue{.Pin, "Retained_Validate_Trace", 0})
	testing.expect_value(t, observed.cleanup, Inventory_Issue{})

	// Independently rebind the malformed fixture's bytes in a test-only
	// manifest. This reaches the original wire validator with a match.
	first_trace: [12095]u8
	first_bytes := int(directed[0].rows) * 330 + (5880113 - 330 * DIRECTED_ROWS) / DIRECTED_ENTRIES + 1
	if !testing.expect_value(t, retained_read_bytes(trace, first_trace[:first_bytes]), dd.Error.None) do return
	bad_trace_digest := dd.digest_bytes(first_trace[:first_bytes])
	bad_trace_hex, hex_error := hex.encode(bad_trace_digest[:], allocator)
	if !testing.expect(t, hex_error == nil) do return
	defer testing.expect(t, delete(bad_trace_hex, allocator) == nil)
	first_line := strings.index_byte(string(manifest), '\n')
	if !testing.expect(t, first_line >= len(bad_trace_hex)) do return
	copy(manifest[first_line-len(bad_trace_hex):first_line], bad_trace_hex)
	bad_manifest_digest := dd.digest_bytes(manifest)
	bad_manifest_hex, manifest_hex_error := hex.encode(bad_manifest_digest[:], allocator)
	if !testing.expect(t, manifest_hex_error == nil) do return
	defer testing.expect(t, delete(bad_manifest_hex, allocator) == nil)
	inventory_test_unlink(t, fixture.parent, "manifest")
	if !inventory_test_put(t, fixture.parent, "manifest", manifest) do return
	pin.digest = string(bad_manifest_hex)
	observed = inventory_observe(request, parents, pin, allocator)
	testing.expect_value(t, observed.first, Inventory_Issue{.Invalid, "Retained_Validate_Trace", 0})
	testing.expect_value(t, observed.cleanup, Inventory_Issue{})

	if !inventory_test_put(t, fixture.corpus, "extra", nil) do return
	defer inventory_test_unlink(t, fixture.corpus, "extra")
	observed = inventory_observe(request, parents, pin, allocator)
	testing.expect_value(t, observed.first, Inventory_Issue{.Membership, "Retained_Inventory", -1})
	testing.expect_value(t, observed.cleanup, Inventory_Issue{})
}

@(test)
work_inventory_fixed_manifest_limit_and_digest_on_cli_path :: proc(t: ^testing.T) {
	fixture: Inventory_Test_Dir
	ok := inventory_test_open(t, &fixture)
	defer { inventory_test_close(t, &fixture) }
	if !ok do return
	pin := inventory_pin(.Seeded)
	fd := posix.openat(fixture.parent, "manifest", {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)

	args := []string{"inventory", "seeded", pin.digest, "manifest", "corpus"}
	backing := context.allocator
	refused := Held_Refusal{backing = backing, at = 1}
	short := Held_Refusal{backing = backing, at = 1, fault = .Short}
	owned_error := Held_Refusal{backing = backing, at = 1, fault = .Owned_Error, fail_release = true}
	// lifetime: each command returns only its report and releases the allocation before these states end.
	for probe in ([?]struct{
		length: int,
		allocator: mem.Allocator,
		issue, cleanup: Inventory_Issue,
		status: int,
	}{
		{pin.manifest_bytes + 1, backing, {.Bounds, "Open_Manifest", -1}, {}, 2},
		{pin.manifest_bytes - 1, backing, {.Membership, "Open_Manifest", -1}, {}, 2},
		{pin.manifest_bytes, backing, {.Pin, "Manifest_Digest", -1}, {}, 2},
		{pin.manifest_bytes, mem.nil_allocator(), {.Allocation, "Read_Manifest", -1}, {}, 3},
		{pin.manifest_bytes, {}, {.Allocation, "Read_Manifest", -1}, {}, 3},
		{pin.manifest_bytes, {held_refuse_allocation, &refused}, {.Allocation, "Read_Manifest", -1}, {}, 3},
		{pin.manifest_bytes, {held_refuse_allocation, &short}, {.Allocation, "Read_Manifest", -1}, {}, 3},
		{pin.manifest_bytes, {held_refuse_allocation, &owned_error}, {.Allocation, "Read_Manifest", -1},
			{.Allocation, "Manifest_Release", -1}, 3},
	}) {
		if !testing.expect_value(t, posix.ftruncate(fd, posix.off_t(probe.length)), posix.result.OK) do return
		first, second := posix.dup(fixture.parent), posix.dup(fixture.parent)
		if first < 0 || second < 0 {
			if first >= 0 do testing.expect_value(t, posix.close(first), posix.result.OK)
			if second >= 0 do testing.expect_value(t, posix.close(second), posix.result.OK)
			testing.expect(t, false, "Could not duplicate fixture parent descriptors")
			return
		}
		corpus, result := inventory_command(args, {first, second}, probe.allocator)
		testing.expect_value(t, corpus, Corpus.Seeded)
		testing.expect_value(t, result.first, probe.issue)
		testing.expect_value(t, result.cleanup, probe.cleanup)
		testing.expect_value(t, inventory_exit(result), probe.status)
		for closed in ([?]posix.FD{first, second}) {
			_, err := retained_stat(closed)
			testing.expect_value(t, err, dd.Error.IO)
		}
	}
	testing.expect_value(t, refused.calls, 1)
	testing.expect_value(t, short.calls, 1)
	testing.expect_value(t, short.frees, 1)
	testing.expect_value(t, short.freed_bytes, pin.manifest_bytes - 1)
	testing.expect_value(t, owned_error.calls, 1)
	testing.expect_value(t, owned_error.frees, 1)
	testing.expect_value(t, owned_error.freed_bytes, pin.manifest_bytes)
}
