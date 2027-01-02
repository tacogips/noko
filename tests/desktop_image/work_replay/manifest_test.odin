#+test

package main

import "core:fmt"
import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

MANIFEST_TEST_HEX :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
MANIFEST_TEST_FIRST :: "22\tiwc_produce_3_journey_clean_0001_run.itf.json\t18446744073709551615\t" + MANIFEST_TEST_HEX + "\n"
MANIFEST_TEST_SECOND :: "16\tiwc_verify_2_journey_clean_0354_run.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n"

@(test)
manifest_canonical_order_borrow_and_pin :: proc(t: ^testing.T) {
	source: [len(MANIFEST_TEST_FIRST + MANIFEST_TEST_SECOND)]u8
	copy(source[:], MANIFEST_TEST_FIRST + MANIFEST_TEST_SECOND)
	entries: [2]Entry
	count, err := decode_manifest(source[:], entries[:])
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, count, 2)
	testing.expect_value(t, entries[0].name, "iwc_produce_3_journey_clean_0001_run.itf.json")
	testing.expect_value(t, entries[0].rows, u64(22))
	testing.expect_value(t, entries[0].bytes, max(u64))
	testing.expect_value(t, entries[0].sha256[0], u8(0x01))
	testing.expect_value(t, entries[0].sha256[31], u8(0xef))
	testing.expect(t, raw_data(entries[0].name) == &source[3])
	testing.expect_value(t, entries[1].name, "iwc_verify_2_journey_clean_0354_run.itf.json")
	testing.expect_value(t, entries[1].rows, u64(16))
	testing.expect_value(t, entries[1].bytes, u64(1))

	// Frozen independently for the exact literal above.
	trusted_pin := dd.Digest{
		0x4d, 0x2e, 0xf8, 0x80, 0x02, 0xd8, 0x49, 0x81, 0xdf, 0x2f, 0x01, 0x5d, 0xac, 0x9e, 0xde, 0xdf,
		0x51, 0xc3, 0x65, 0x7b, 0x2a, 0xee, 0xd2, 0xf6, 0x5d, 0xdc, 0x59, 0xc3, 0xe8, 0xbe, 0x43, 0xe0,
	}
	testing.expect_value(t, verify_manifest_digest(source[:], trusted_pin), dd.Error.None)
	bad_pin := trusted_pin
	bad_pin[31] = 0xe1
	testing.expect_value(t, verify_manifest_digest(source[:], bad_pin), dd.Error.Pin)
	testing.expect_value(t, verify_manifest_digest(source[:len(MANIFEST_TEST_FIRST)], trusted_pin), dd.Error.Pin)
	copy(source[:], MANIFEST_TEST_SECOND + MANIFEST_TEST_FIRST)
	count, err = decode_manifest(source[:], entries[:])
	testing.expect_value(t, count, 2)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, entries[0].rows, u64(16))
	testing.expect_value(t, verify_manifest_digest(source[:], trusted_pin), dd.Error.Pin)
}

@(test)
manifest_refuses_malformed_wire :: proc(t: ^testing.T) {
	bad := [?]string{
		"",
		"\n",
		"\n" + MANIFEST_TEST_FIRST,
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX,
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\r\n",
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\t\n",
		"1\t0.itf.json\t\n",
		"1\t\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\t0.itf.json 1\t" + MANIFEST_TEST_HEX + "\n",
		"1\t\x000.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\t../0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\tfoo\\0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\tIWc.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\té.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"0\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"01\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"+1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"-1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\t0.itf.json\t0\t" + MANIFEST_TEST_HEX + "\n",
		"1\t0.itf.json\t 1\t" + MANIFEST_TEST_HEX + "\n",
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "a\n",
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX[:63] + "\n",
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX[:63] + "A\n",
		"1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX[:63] + "g\n",
	}
	for wire, index in bad {
		entries: [1]Entry
		count, err := decode_manifest(transmute([]u8)wire, entries[:])
		testing.expectf(t, err == .Invalid && count == 0 && entries[0] == {}, "wire case %d", index)
	}
	overflow := [?]string{
		"18446744073709551616\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n",
		"1\t0.itf.json\t18446744073709551616\t" + MANIFEST_TEST_HEX + "\n",
	}
	for wire in overflow {
		entries: [1]Entry
		count, err := decode_manifest(transmute([]u8)wire, entries[:])
		testing.expect_value(t, err, dd.Error.Bounds)
		testing.expect_value(t, count, 0)
	}
}

@(test)
manifest_refuses_short_storage_without_allocating :: proc(t: ^testing.T) {
	text := MANIFEST_TEST_FIRST + MANIFEST_TEST_SECOND
	wire := transmute([]u8)text
	entries: [2]Entry
	prior_allocator := context.allocator
	context.allocator = mem.nil_allocator()
	count, err := decode_manifest(wire, nil)
	short_count, short_err := decode_manifest(wire, entries[:1])
	cleared := entries[0] == {}
	full_count, full_err := decode_manifest(wire, entries[:])
	context.allocator = prior_allocator
	testing.expect_value(t, err, dd.Error.Allocation)
	testing.expect_value(t, count, 0)
	testing.expect_value(t, short_err, dd.Error.Allocation)
	testing.expect_value(t, short_count, 0)
	testing.expect(t, cleared)
	testing.expect_value(t, full_err, dd.Error.None)
	testing.expect_value(t, full_count, 2)

	wrong_text := MANIFEST_TEST_FIRST + "\n"
	wrong := transmute([]u8)wrong_text
	count, err = decode_manifest(wrong, entries[:])
	testing.expect_value(t, count, 0)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect(t, entries[0] == {})
	testing.expect_value(t, entries[1].rows, u64(16))
}

@(test)
manifest_enforces_exact_capacity_limits :: proc(t: ^testing.T) {
	name: [MANIFEST_NAME_BYTES + 1]u8
	line: [MANIFEST_LINE_BYTES + 1]u8
	entries: [1]Entry
	for size in ([2]int{MANIFEST_NAME_BYTES, MANIFEST_NAME_BYTES + 1}) {
		for &byte_at in name do byte_at = 'a'
		copy(name[size-len(".itf.json"):size], ".itf.json")
		wire := fmt.bprintf(line[:], "1\t%s\t1\t%s\n", string(name[:size]), MANIFEST_TEST_HEX)
		count, err := decode_manifest(transmute([]u8)wire, entries[:])
		if size == MANIFEST_NAME_BYTES {
			testing.expect_value(t, err, dd.Error.None)
			testing.expect_value(t, count, 1)
			testing.expect_value(t, len(entries[0].name), MANIFEST_NAME_BYTES)
		} else {
			testing.expect_value(t, err, dd.Error.Bounds)
			testing.expect_value(t, count, 0)
		}
	}

	// A maximum-width line can reach the grammar checks. One extra byte
	// fails at the framing layer, independently of field contents.
	for &byte_at in line do byte_at = '1'
	line[MANIFEST_LINE_BYTES-1] = '\n'
	_, boundary_err := decode_manifest(line[:MANIFEST_LINE_BYTES], entries[:])
	line[MANIFEST_LINE_BYTES-1] = '1'
	line[MANIFEST_LINE_BYTES] = '\n'
	_, long_err := decode_manifest(line[:], entries[:])
	testing.expect_value(t, boundary_err, dd.Error.Invalid)
	testing.expect_value(t, long_err, dd.Error.Bounds)

	@(static) extra: [MANIFEST_BYTES + 1]u8
	_, bytes_err := decode_manifest(extra[:], entries[:])
	testing.expect_value(t, bytes_err, dd.Error.Bounds)
	testing.expect_value(t, verify_manifest_digest(extra[:], {}), dd.Error.Bounds)

	canonical_line :: "1\t0.itf.json\t1\t" + MANIFEST_TEST_HEX + "\n"
	many: [(DIRECTED_ENTRIES + 1) * len(canonical_line)]u8
	full: [DIRECTED_ENTRIES + 1]Entry
	for start := 0; start < len(many); start += len(canonical_line) {
		copy(many[start:], canonical_line)
	}
	count, err := decode_manifest(many[:len(many)-len(canonical_line)], full[:])
	testing.expect_value(t, count, DIRECTED_ENTRIES)
	testing.expect_value(t, err, dd.Error.None)
	count, err = decode_manifest(many[:], full[:])
	testing.expect_value(t, count, 0)
	testing.expect_value(t, err, dd.Error.Bounds)
	testing.expect(t, full[0] == {} && full[DIRECTED_ENTRIES-1] == {})
}

@(test)
manifest_validates_seeded_sequence_and_totals :: proc(t: ^testing.T) {
	wire: [1000 * 90]u8
	used := 0
	for sequence in 0..<1000 {
		line := fmt.bprintf(wire[used:], "1025\t%d.itf.json\t1\t%s\n", sequence, MANIFEST_TEST_HEX)
		used += len(line)
	}
	entries: [1000]Entry
	count, err := decode_manifest(wire[:used], entries[:])
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, count, 1000)
	testing.expect_value(t, entries[999].name, "999.itf.json")
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.None)
	testing.expect_value(t, validate_manifest(entries[:999], .Seeded, nil), dd.Error.Membership)
	testing.expect_value(t, validate_manifest(entries[:], .Invalid, nil), dd.Error.Invalid)

	first := entries[0]
	entries[0] = entries[1]
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.Identity)
	entries[0] = first
	entries[0].name = "00.itf.json"
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.Invalid)
	entries[0] = first
	entries[999].name = "1000.itf.json"
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.Invalid)
	entries[999].name = "999.itf.json"
	entries[999].rows = 1024
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.Membership)
	entries[999].rows = 1026
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.Membership)
	entries[999].rows = 1025
	entries[0].bytes = max(u64) - 999
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.None)
	entries[0].bytes += 1
	testing.expect_value(t, validate_manifest(entries[:], .Seeded, nil), dd.Error.Bounds)
}

@(test)
manifest_checks_directed_against_supplied_inventory :: proc(t: ^testing.T) {
	// Synthetic full-sized list with the three reviewed clean name/count
	// pairs. The expected name and count table is supplied independently.
	inventory: [1062]Directed_Trace
	names: [1062][72]u8
	wire: [1062 * 128]u8
	used := 0
	for &trace, index in inventory {
		ordinal := index + 1
		trace.name = fmt.bprintf(names[index][:], "iwc_produce_0_test_%04d_run.itf.json", ordinal)
		trace.rows = 16 if ordinal >= 2 && ordinal <= 521 else 15
		switch ordinal {
		case 1: trace = {"iwc_produce_3_journey_clean_0001_run.itf.json", 22}
		case 354: trace = {"iwc_verify_2_journey_clean_0354_run.itf.json", 16}
		case 598: trace = {"iwc_handoff_4_journey_clean_0598_run.itf.json", 27}
		case 1062: trace = {"iwc_produce_0_control_workcross_1062_run.itf.json", 15}
		}
		line := fmt.bprintf(wire[used:], "%d\t%s\t1\t%s\n", trace.rows, trace.name, MANIFEST_TEST_HEX)
		used += len(line)
	}
	entries: [1062]Entry
	count, err := decode_manifest(wire[:used], entries[:])
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, count, 1062)
	testing.expect_value(t, validate_manifest(entries[:], .Directed, inventory[:]), dd.Error.None)
	testing.expect_value(t, validate_manifest(entries[:], .Directed, nil), dd.Error.Authority)
	testing.expect_value(t, validate_manifest(entries[:1061], .Directed, inventory[:]), dd.Error.Membership)

	first, second := entries[0], entries[1]
	entries[0], entries[1] = second, first
	testing.expect_value(t, validate_manifest(entries[:], .Directed, inventory[:]), dd.Error.Identity)
	entries[0], entries[1] = first, second
	entries[0].name = "iwc_produce_3_journey_other_0001_run.itf.json"
	testing.expect_value(t, validate_manifest(entries[:], .Directed, inventory[:]), dd.Error.Identity)
	entries[0].name = "iwc_produce_3_journey_clean_001_run.itf.json"
	testing.expect_value(t, validate_manifest(entries[:], .Directed, inventory[:]), dd.Error.Invalid)
	entries[0] = first
	entries[0].rows -= 1
	entries[1].rows += 1
	testing.expect_value(t, validate_manifest(entries[:], .Directed, inventory[:]), dd.Error.Membership)
	entries[1] = second
	// A matching per-entry count still needs the reviewed aggregate.
	inventory[0].rows -= 1
	testing.expect_value(t, validate_manifest(entries[:], .Directed, inventory[:]), dd.Error.Membership)
}
