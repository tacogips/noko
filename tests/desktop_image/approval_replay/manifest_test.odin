#+test

package main

import "core:fmt"
import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

APPROVAL_TEST_HEX :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
APPROVAL_TEST_LINE :: "1\t0.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n"

Manifest_Test_Input :: struct {
	names: [1185][32]u8,
	order: [1185]Expected,
	wire: [1185 * 120]u8,
}

manifest_test_input :: proc(input: ^Manifest_Test_Input, corpus: Corpus, count: int) -> (Pin, []u8) {
	used := 0
	longest := 2 if corpus != .Seeded else 1025
	for index in 0..<count {
		stem := "iap_test_%04d_run.itf.json"
		switch corpus {
		case .Continuation: stem = "iap_test_%04d_witness.itf.json"
		case .Seeded: stem = "%d.itf.json"
		case .Invalid, .Directed:
		}
		name := fmt.bprintf(input.names[index][:], stem, index)
		input.order[index] = {name, 1}
		rows, size := 1, 2
		if index == 1 {
			input.order[index].rows = u64(longest)
			rows, size = longest, 3
		}
		line := fmt.bprintf(input.wire[used:], "%d\t%s\t%d\t%s\n", rows, name, size, APPROVAL_TEST_HEX)
		used += len(line)
	}
	wire := input.wire[:used]
	pin := Pin{
		corpus = corpus,
		key = dd.Digest{0 = 1},
		manifest = dd.digest_bytes(wire),
		limits = {
			count = count, depth = 8, manifest_bytes = u64(used),
			trace_rows = u64(longest), trace_bytes = 3, rows = u64(count - 1 + longest), bytes = u64(2 * count + 1),
		},
		order = input.order[:count],
	}
	return pin, wire
}

manifest_test_repin :: proc(pin: Pin, wire: []u8) -> Pin {
	copy_pin := pin
	copy_pin.manifest = dd.digest_bytes(wire)
	copy_pin.limits.manifest_bytes = u64(len(wire))
	return copy_pin
}

@(test)
approval_manifest_canonical_borrowed_values :: proc(t: ^testing.T) {
	line :: "18446744073709551615\t0.itf.json\t18446744073709551615\t" + APPROVAL_TEST_HEX + "\n"
	source: [len(line)]u8
	copy(source[:], line)
	entries: [2]Entry
	sentinel := Entry{name = "outside"}
	entries[1] = sentinel

	prior_allocator := context.allocator
	context.allocator = mem.nil_allocator()
	count, err := decode_manifest(source[:], entries[:])
	context.allocator = prior_allocator

	testing.expect_value(t, count, 1)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, entries[0].name, "0.itf.json")
	testing.expect(t, raw_data(entries[0].name) == &source[len("18446744073709551615\t")])
	testing.expect_value(t, entries[0].rows, max(u64))
	testing.expect_value(t, entries[0].bytes, max(u64))
	testing.expect_value(t, entries[0].sha256, dd.Digest{
		0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
		0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
		0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
		0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
	})
	testing.expect_value(t, entries[1], sentinel)
}

@(test)
approval_manifest_rejects_noncanonical_wire :: proc(t: ^testing.T) {
	input: Manifest_Test_Input
	pin, _ := manifest_test_input(&input, .Continuation, 60)
	cases := [?]struct { wire, field: string, err: dd.Error }{
		{"\n", "line", .Invalid},
		{"ROWS\tTRACE\tBYTES\tSHA256\n", "rows", .Invalid},
		{"1 1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "line", .Invalid},
		{"1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX, "line", .Invalid},
		{"1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\r\n", "sha256", .Invalid},
		{"1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\t\n", "sha256", .Invalid},
		{"1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX[:63] + "\n", "sha256", .Invalid},
		{"1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX[:63] + "F\n", "sha256", .Invalid},
		{"1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX[:63] + "g\n", "sha256", .Invalid},
		{"1\t\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\t.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\t../1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\tx\\1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\t0.ITF.JSON\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\tA.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\té.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\t\x001.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\t1.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{"1\t 1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "name", .Invalid},
		{APPROVAL_TEST_LINE, "name", .Identity},
		{"\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "rows", .Invalid},
		{"0\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "rows", .Invalid},
		{"01\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "rows", .Invalid},
		{"+1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "rows", .Invalid},
		{"-1\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "rows", .Invalid},
		{"18446744073709551616\t1.itf.json\t2\t" + APPROVAL_TEST_HEX + "\n", "rows", .Bounds},
		{"1\t1.itf.json\t00\t" + APPROVAL_TEST_HEX + "\n", "bytes", .Invalid},
		{"1\t1.itf.json\t 2\t" + APPROVAL_TEST_HEX + "\n", "bytes", .Invalid},
		{"1\t1.itf.json\t18446744073709551616\t" + APPROVAL_TEST_HEX + "\n", "bytes", .Bounds},
	}
	entries: [2]Entry
	sentinel := Entry{name = "outside"}
	for bad, index in cases {
		data: [2 * MANIFEST_LINE_BYTES]u8
		used := copy(data[:], APPROVAL_TEST_LINE)
		used += copy(data[used:], bad.wire)
		wire := data[:used]
		repinned := manifest_test_repin(pin, wire)
		entries = {sentinel, sentinel}
		issue := check_manifest(wire, entries[:], &repinned)
		testing.expectf(t, issue == (Issue{bad.err, "Manifest_Decode", bad.field, 1, -1}),
			"case %d: %v", index, issue)
		testing.expect_value(t, entries[0], Entry{})
		testing.expect_value(t, entries[1], sentinel)
	}
	count, err := decode_manifest(nil, entries[:])
	testing.expect_value(t, count, 0)
	testing.expect_value(t, err, dd.Error.Invalid)
}

@(test)
approval_manifest_framing_and_storage_bounds :: proc(t: ^testing.T) {
	name: [256]u8
	wire: [513]u8
	entries: [1]Entry
	for size in 255..=256 {
		for &byte in name do byte = 'a'
		copy(name[size-len(".itf.json"):size], ".itf.json")
		line := fmt.bprintf(wire[:], "1\t%s\t1\t%s\n", string(name[:size]), APPROVAL_TEST_HEX)
		count, err := decode_manifest(transmute([]u8)line, entries[:])
		testing.expect_value(t, count, 1 if size == 255 else 0)
		testing.expect_value(t, err, dd.Error.None if size == 255 else dd.Error.Bounds)
		if size == 255 do testing.expect_value(t, len(entries[0].name), 255)
	}
	// A 512-byte line reaches the grammar. A 513-byte line fails framing.
	for &byte in wire do byte = '1'
	wire[511] = '\n'
	_, err := decode_manifest(wire[:512], entries[:])
	testing.expect_value(t, err, dd.Error.Invalid)
	wire[511] = '1'
	wire[512] = '\n'
	_, err = decode_manifest(wire[:], entries[:])
	testing.expect_value(t, err, dd.Error.Bounds)

	@(static) large: [1184 * 512 + 1]u8
	large[0] = '\n'
	_, err = decode_manifest(large[:len(large) - 1], entries[:])
	testing.expect_value(t, err, dd.Error.Invalid) // First line reaches grammar.
	_, err = decode_manifest(large[:], entries[:])
	testing.expect_value(t, err, dd.Error.Bounds) // Overlong manifest.

	_, err = decode_manifest(transmute([]u8)string(APPROVAL_TEST_LINE), nil)
	testing.expect_value(t, err, dd.Error.Allocation)
}

@(test)
approval_manifest_exact_corpora_and_counts :: proc(t: ^testing.T) {
	input: Manifest_Test_Input
	entries: [1185]Entry
	for fixture in ([3]struct { corpus: Corpus, count: int }{{.Directed, 1184}, {.Continuation, 60}, {.Seeded, 1000}}) {
		pin, wire := manifest_test_input(&input, fixture.corpus, fixture.count)
		prior_allocator := context.allocator
		context.allocator = mem.nil_allocator()
		issue := check_manifest(wire, entries[:fixture.count], &pin)
		context.allocator = prior_allocator
		testing.expect_value(t, issue, Issue{})
		for expected, index in pin.order {
			testing.expect_value(t, entries[index].name, expected.name)
			testing.expect_value(t, entries[index].rows, expected.rows)
		}

		short_issue := check_manifest(wire, entries[:fixture.count - 1], &pin)
		testing.expect_value(t, short_issue, Issue{.Allocation, "Manifest_Decode", "entries", fixture.count - 1, -1})
		for entry in entries[:fixture.count - 1] do testing.expect_value(t, entry, Entry{})

		// Drop one complete line, then add an extra complete distinct line.
		last_start := len(wire) - 2
		for wire[last_start - 1] != '\n' do last_start -= 1
		missing := manifest_test_repin(pin, wire[:last_start])
		testing.expect_value(t, check_manifest(wire[:last_start], entries[:], &missing),
			Issue{.Membership, "Manifest_Order", "count", -1, -1})
		for entry in entries[:fixture.count - 1] do testing.expect_value(t, entry, Entry{})

		_, extended := manifest_test_input(&input, fixture.corpus, fixture.count + 1)
		extra := manifest_test_repin(pin, extended)
		expected_issue := Issue{.Membership, "Manifest_Order", "count", -1, -1}
		if fixture.corpus == .Directed {
			expected_issue = {.Bounds, "Manifest_Decode", "count", 1184, -1}
		}
		testing.expect_value(t, check_manifest(extended, entries[:], &extra), expected_issue)
		for entry in entries[:fixture.count] do testing.expect_value(t, entry, Entry{})
	}
}

@(test)
approval_manifest_pin_validation_is_independent :: proc(t: ^testing.T) {
	input: Manifest_Test_Input
	pin, _ := manifest_test_input(&input, .Continuation, 60)
	entries: [1]Entry
	sentinel := Entry{name = "untouched"}
	entries[0] = sentinel
	testing.expect_value(t, check_manifest(nil, entries[:], nil), Issue{.Authority, "Manifest_Pin", "pin", -1, -1})
	cases := [?]string{"corpus", "key", "sha256", "count", "order", "depth", "manifest_bytes", "trace_bytes", "rows", "trace_rows"}
	for field in cases {
		bad := pin
		switch field {
		case "corpus": bad.corpus = cast(Corpus)99
		case "key": bad.key = {}
		case "sha256": bad.manifest = {}
		case "count": bad.limits.count += 1
		case "order": bad.order = bad.order[:len(bad.order) - 1]
		case "depth": bad.limits.depth = 0
		case "manifest_bytes": bad.limits.manifest_bytes = 60 * 512 + 1
		case "trace_bytes": bad.limits.trace_bytes = bad.limits.bytes
		case "rows": bad.limits.rows -= 1
		case "trace_rows": bad.limits.trace_rows += 1
		}
		testing.expect_value(t, check_manifest(nil, entries[:], &bad), Issue{.Authority, "Manifest_Pin", field, -1, -1})
	}
	saved := pin.order[1]
	pin.order[1] = pin.order[0]
	testing.expect_value(t, check_manifest(nil, entries[:], &pin), Issue{.Identity, "Manifest_Pin", "name", 1, -1})
	pin.order[1] = {"BAD.itf.json", saved.rows}
	testing.expect_value(t, check_manifest(nil, entries[:], &pin), Issue{.Invalid, "Manifest_Pin", "name", 1, -1})
	pin.order[1] = {saved.name, 0}
	testing.expect_value(t, check_manifest(nil, entries[:], &pin), Issue{.Authority, "Manifest_Pin", "rows", 1, -1})
	pin.order[1] = {saved.name, 3}
	testing.expect_value(t, check_manifest(nil, entries[:], &pin), Issue{.Authority, "Manifest_Pin", "trace_rows", 1, -1})
	pin.order[1] = {saved.name, max(u64)}
	pin.limits.trace_rows = max(u64)
	testing.expect_value(t, check_manifest(nil, entries[:], &pin), Issue{.Bounds, "Manifest_Pin", "rows", 1, -1})

	pin, _ = manifest_test_input(&input, .Seeded, 1000)
	pin.limits.trace_rows = 1026
	testing.expect_value(t, check_manifest(nil, entries[:], &pin), Issue{.Authority, "Manifest_Pin", "trace_rows", -1, -1})
	testing.expect_value(t, entries[0], sentinel)
}

@(test)
approval_manifest_digest_order_and_truncation :: proc(t: ^testing.T) {
	input: Manifest_Test_Input
	pin, wire := manifest_test_input(&input, .Continuation, 60)
	entries: [61]Entry
	sentinel := Entry{name = "untouched"}
	entries[len(entries) - 1] = sentinel

	short := wire[:len(wire) - 1]
	_, err := decode_manifest(short, entries[:])
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, check_manifest(short, entries[:], &pin), Issue{.Pin, "Manifest", "manifest_bytes", -1, -1})
	repinned := manifest_test_repin(pin, short)
	testing.expect_value(t, check_manifest(short, entries[:], &repinned), Issue{.Invalid, "Manifest_Decode", "line", 59, -1})
	for entry in entries[:59] do testing.expect_value(t, entry, Entry{})

	bad := pin
	bad.manifest[31] ~= 1
	testing.expect_value(t, check_manifest(wire, entries[:], &bad), Issue{.Pin, "Manifest", "sha256", -1, -1})
	first_digest := 0
	for wire[first_digest] != '\n' do first_digest += 1
	first_digest -= 1
	last_digest := len(wire) - 2
	wire[first_digest] = '0'
	wire[last_digest] = '1'
	updated := manifest_test_repin(pin, wire)
	testing.expect_value(t, check_manifest(wire, entries[:], &updated), Issue{})
	for entry, index in entries[:60] {
		expected_digit: u8 = 0xef
		if index == 0 do expected_digit = 0xe0
		if index == 59 do expected_digit = 0xe1
		testing.expect_value(t, entry.sha256[31], expected_digit)
	}
	wire[first_digest], wire[last_digest] = wire[last_digest], wire[first_digest]
	testing.expect_value(t, check_manifest(wire, entries[:], &updated), Issue{.Pin, "Manifest", "sha256", -1, -1})
	testing.expect_value(t, check_manifest(wire, entries[:], &pin), Issue{.Pin, "Manifest", "sha256", -1, -1})
	wire[first_digest] = 'f'
	wire[last_digest] = 'f'

	line_size := 0
	for wire[line_size] != '\n' do line_size += 1
	line_size += 1
	testing.expect_value(t, wire[2 * line_size - 1], u8('\n'))
	line: [MANIFEST_LINE_BYTES]u8
	copy(line[:], wire[:line_size])
	copy(wire[:line_size], wire[line_size:2 * line_size])
	copy(wire[line_size:2 * line_size], line[:line_size])
	testing.expect_value(t, check_manifest(wire, entries[:], &pin), Issue{.Pin, "Manifest", "sha256", -1, -1})
	repinned = manifest_test_repin(pin, wire)
	testing.expect_value(t, check_manifest(wire, entries[:], &repinned), Issue{.Identity, "Manifest_Order", "name", 0, -1})
	for entry in entries[:60] do testing.expect_value(t, entry, Entry{})
	testing.expect_value(t, entries[60], sentinel)
}

@(test)
approval_manifest_exact_totals_and_maxima :: proc(t: ^testing.T) {
	input: Manifest_Test_Input
	pin, wire := manifest_test_input(&input, .Continuation, 60)
	entries: [60]Entry

	wire[0] = '2'
	repinned := manifest_test_repin(pin, wire)
	testing.expect_value(t, check_manifest(wire, entries[:], &repinned), Issue{.Membership, "Manifest_Order", "rows", 0, -1})
	for entry in entries do testing.expect_value(t, entry, Entry{})
	wire[0] = '1'

	bad := pin
	bad.limits.bytes += 1
	testing.expect_value(t, check_manifest(wire, entries[:], &bad), Issue{.Membership, "Manifest_Order", "bytes", -1, -1})
	bad = pin
	bad.limits.trace_bytes = 2
	testing.expect_value(t, check_manifest(wire, entries[:], &bad), Issue{.Membership, "Manifest_Order", "trace_bytes", 1, -1})
	bad.limits.trace_bytes = 4
	testing.expect_value(t, check_manifest(wire, entries[:], &bad), Issue{.Membership, "Manifest_Order", "trace_bytes", -1, -1})

	overflow: [60 * 120]u8
	two := fmt.bprintf(overflow[:], "1\t%s\t18446744073709551556\t%s\n2\t%s\t60\t%s\n",
		pin.order[0].name, APPROVAL_TEST_HEX, pin.order[1].name, APPROVAL_TEST_HEX)
	start := 0
	for newlines := 0; newlines < 2; start += 1 {
		if wire[start] == '\n' do newlines += 1
	}
	total := len(two) + copy(overflow[len(two):], wire[start:])
	wire = overflow[:total]
	repinned = manifest_test_repin(pin, wire)
	repinned.limits.trace_bytes = 18446744073709551556
	repinned.limits.bytes = max(u64)
	testing.expect_value(t, check_manifest(wire, entries[:], &repinned), Issue{.Bounds, "Manifest_Order", "bytes", 1, -1})
	for entry in entries do testing.expect_value(t, entry, Entry{})
}
