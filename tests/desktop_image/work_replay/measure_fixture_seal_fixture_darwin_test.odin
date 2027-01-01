#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_FIXTURE_SEAL_TEST_WORKSPACE :: dd.Root_ID{0x01020304, 1}

// Literal copies of the independently reviewed .riela/incoming/wire vectors
// at 36c115824adf2b40a3acf6080067a042ec5477a0.
@(private = "file")
MEASURE_FIXTURE_SEAL_TEST_ALTERNATING_SEAL ::
	"4e4f4b4f2d53544147452d4d4554414441544100010000000001020304000000000000000199aabbccddeeff0011223344" +
	"556677887ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a00000000010203040000000000" +
	"00010801000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010902f838751dbd71eee140b67adcc7d120f8cd6a785c170df45b017c41d1e33bc29700000000010203040000000000" +
	"00010a01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010b02f838751dbd71eee140b67adcc7d120f8cd6a785c170df45b017c41d1e33bc29700000000010203040000000000" +
	"00010c01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010d02f838751dbd71eee140b67adcc7d120f8cd6a785c170df45b017c41d1e33bc29700000000010203040000000000" +
	"00010e01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010f02f838751dbd71eee140b67adcc7d120f8cd6a785c170df45b017c41d1e33bc29700000000010203040000000000" +
	"000110010000000000000000000000000000000000000000000000000000000000000000276246121add1e257ffccfa3a4" +
	"5208785e36c0f78f2df20f96d66b0966443def"
@(private = "file")
MEASURE_FIXTURE_SEAL_TEST_ABSENT_SEAL ::
	"4e4f4b4f2d53544147452d4d4554414441544100010000000001020304000000000000000199aabbccddeeff0011223344" +
	"556677887ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a00000000010203040000000000" +
	"00010801000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010901000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010a01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010b01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010c01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010d01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010e01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"00010f01000000000000000000000000000000000000000000000000000000000000000000000000010203040000000000" +
	"000110010000000000000000000000000000000000000000000000000000000000000000a049defd5e76825eedce4b48dc" +
	"6a862b59982eb6226c390b6a3c342274a3c18c"
@(private = "file")
MEASURE_FIXTURE_SEAL_TEST_PROVENANCE_1 ::
	"0260568eb59a5e4de9f0d7eac693a2470656d546d489801f64f3f68202c1314b9d"
@(private = "file")
MEASURE_FIXTURE_SEAL_TEST_PROVENANCE_4096 ::
	"0272c494605e7b1d6d70ac853f569083f1862fa7b723491ad7cda108ae2221a05d"

@(private = "file")
measure_fixture_seal_test_decode :: proc(t: ^testing.T, spelling: string, out: []u8) -> bool {
	decoded, ok := hex.decode_into_buffer(transmute([]u8)spelling, out)
	return testing.expect(t, ok) && testing.expect_value(t, len(decoded), len(out))
}

@(private = "file")
measure_fixture_seal_test_pin :: proc(t: ^testing.T) -> (pin: dd.Bundle_Pin) {
	pin.generation = {0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00,
		0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88}
	measure_fixture_seal_test_decode(t,
		"7ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a", pin.digest[:])
	return
}

@(private = "file")
measure_fixture_seal_test_init :: proc(t: ^testing.T, captures: ^[9]FWitness, alternating: bool) {
	for &capture, slot in captures {
		capture.id = {0x01020304, 0x108 + u64(slot)}
		capture.meta = {tag = 1}
		if alternating && slot % 2 == 1 {
			capture.meta.tag = 2
			capture.meta.length = 3
			copy(capture.meta.raw[:], "\x00\xffA")
			measure_fixture_seal_test_decode(t,
				"f838751dbd71eee140b67adcc7d120f8cd6a785c170df45b017c41d1e33bc297",
				capture.meta.digest[:])
		}
	}
}

@(private = "file")
measure_fixture_seal_test_checksum :: proc(wire: ^[558]u8) {
	// Re-seal test mutations directly with SHA-256, without the writer
	// or any helper used by the verifier.
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, wire[:21])
	sha2.update(&hash, wire[21:85])
	sha2.update(&hash, wire[85:526])
	sha2.final(&hash, wire[526:558])
}

@(test)
work_measure_fixture_seal_literal_vectors :: proc(t: ^testing.T) {
	allocator := context.allocator
	captures, err := new([9]FWitness, allocator)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) || !testing.expect(t, captures != nil) {
		return
	}
	defer testing.expect_value(t, free(captures, allocator), mem.Allocator_Error.None)
	workspace := MEASURE_FIXTURE_SEAL_TEST_WORKSPACE
	pin := measure_fixture_seal_test_pin(t)

	for spelling, vector in ([2]string{MEASURE_FIXTURE_SEAL_TEST_ABSENT_SEAL, MEASURE_FIXTURE_SEAL_TEST_ALTERNATING_SEAL}) {
		measure_fixture_seal_test_init(t, captures, vector == 1)
		want, encoded: [558]u8
		if !measure_fixture_seal_test_decode(t, spelling, want[:]) {
			return
		}
		testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &encoded), dd.Error.None)
		testing.expect_value(t, encoded, want)
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(want[:])), dd.Error.None)
		checked := want
		measure_fixture_seal_test_checksum(&checked)
		testing.expect_value(t, checked, want)
		testing.expect(t, captures[0].meta.raw == {})
		testing.expect_value(t, captures[1].meta.length, 3 * vector)
	}
}

@(test)
work_measure_fixture_seal_recomputes_provenance :: proc(t: ^testing.T) {
	allocator := context.allocator
	captures, err := new([9]FWitness, allocator)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) || !testing.expect(t, captures != nil) {
		return
	}
	defer testing.expect_value(t, free(captures, allocator), mem.Allocator_Error.None)
	workspace := MEASURE_FIXTURE_SEAL_TEST_WORKSPACE
	pin := measure_fixture_seal_test_pin(t)

	for size, example in ([2]int{1, 4096}) {
		measure_fixture_seal_test_init(t, captures, false)
		want, encoded: [558]u8
		stamp: [33]u8
		spelling := MEASURE_FIXTURE_SEAL_TEST_PROVENANCE_1 if example == 0 else MEASURE_FIXTURE_SEAL_TEST_PROVENANCE_4096
		if !measure_fixture_seal_test_decode(t, spelling, stamp[:]) ||
		   !measure_fixture_seal_test_decode(t, MEASURE_FIXTURE_SEAL_TEST_ABSENT_SEAL, want[:]) {
			return
		}
		meta := &captures[8].meta
		meta.tag, meta.length = 2, size
		copy(meta.digest[:], stamp[1:])
		for i in 0..<size {
			meta.raw[i] = u8(i % 256)
		}
		copy(want[493:526], stamp[:])
		measure_fixture_seal_test_checksum(&want)
		testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &encoded), dd.Error.None)
		testing.expect_value(t, encoded, want)
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(want[:])), dd.Error.None)

		meta.raw[size-1] ~= 0xff
		encoded = {}
		testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &encoded), dd.Error.Metadata)
		testing.expect(t, encoded == {})
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(want[:])), dd.Error.Metadata)
	}
}

@(test)
work_measure_fixture_seal_rejects_wire_mutations :: proc(t: ^testing.T) {
	allocator := context.allocator
	captures, err := new([9]FWitness, allocator)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) || !testing.expect(t, captures != nil) {
		return
	}
	defer testing.expect_value(t, free(captures, allocator), mem.Allocator_Error.None)
	workspace := MEASURE_FIXTURE_SEAL_TEST_WORKSPACE
	pin := measure_fixture_seal_test_pin(t)
	measure_fixture_seal_test_init(t, captures, true)
	want: [558]u8
	if !measure_fixture_seal_test_decode(t, MEASURE_FIXTURE_SEAL_TEST_ALTERNATING_SEAL, want[:]) {
		return
	}

	for original, at in want {
		wire := want
		wire[at] = original ~ 0x80
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(wire[:])), dd.Error.Pin)
		if at >= 526 {
			continue
		}
		measure_fixture_seal_test_checksum(&wire)
		expected: dd.Error
		switch {
		case at < 21: expected = .Record
		case at < 37: expected = .Identity
		case at < 85: expected = .Pin
		case (at - 85) % 49 < 16: expected = .Identity
		case: expected = .Metadata
		}
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(wire[:])), expected)
	}

	// Valid stamps of the opposite presence from another reviewed vector
	// must fail even with a valid checksum and unchanged identity fields.
	absent: [558]u8
	if !measure_fixture_seal_test_decode(t, MEASURE_FIXTURE_SEAL_TEST_ABSENT_SEAL, absent[:]) {
		return
	}
	for slot in 0..<9 {
		wire := want
		at := 101 + 49 * slot
		if slot % 2 == 0 {
			copy(wire[at:at+33], want[150:183])
		} else {
			copy(wire[at:at+33], absent[at:at+33])
		}
		measure_fixture_seal_test_checksum(&wire)
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(wire[:])), dd.Error.Metadata)
	}

	swapped := want
	copy(swapped[85:134], want[134:183])
	copy(swapped[134:183], want[85:134])
	measure_fixture_seal_test_checksum(&swapped)
	testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(swapped[:])), dd.Error.Identity)
}

@(test)
work_measure_fixture_seal_rejects_invalid_captures :: proc(t: ^testing.T) {
	allocator := context.allocator
	captures, err := new([9]FWitness, allocator)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) || !testing.expect(t, captures != nil) {
		return
	}
	defer testing.expect_value(t, free(captures, allocator), mem.Allocator_Error.None)
	workspace := MEASURE_FIXTURE_SEAL_TEST_WORKSPACE
	pin := measure_fixture_seal_test_pin(t)
	measure_fixture_seal_test_init(t, captures, true)
	want: [558]u8
	if !measure_fixture_seal_test_decode(t, MEASURE_FIXTURE_SEAL_TEST_ALTERNATING_SEAL, want[:]) {
		return
	}

	out: [558]u8
	for bad_id in ([?]dd.Root_ID{{}, {0, 1}, {workspace.device, 0}, {1 << 32, 1}}) {
		testing.expect_value(t, measure_fixture_seal(bad_id, pin, captures, &out), dd.Error.Identity)
		testing.expect_value(t, measure_fixture_check_seal(bad_id, pin, captures, string(want[:])), dd.Error.Identity)
		testing.expect(t, out == {})
	}
	for bad_pin in ([2]dd.Bundle_Pin{{{}, pin.digest}, {pin.generation, {}}}) {
		testing.expect_value(t, measure_fixture_seal(workspace, bad_pin, captures, &out), dd.Error.Pin)
		testing.expect_value(t, measure_fixture_check_seal(workspace, bad_pin, captures, string(want[:])), dd.Error.Pin)
		testing.expect(t, out == {})
	}

	last := &captures[8]
	valid_id := last.id
	for bad_id in ([?]dd.Root_ID{{}, {0, valid_id.inode}, {workspace.device, 0},
		{workspace.device+1, valid_id.inode}, workspace, captures[0].id, captures[7].id}) {
		last.id = bad_id
		testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &out), dd.Error.Identity)
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(want[:])), dd.Error.Identity)
		testing.expect(t, out == {})
	}
	last.id = valid_id

	for fault in 0..<14 {
		measure_fixture_seal_test_init(t, captures, true)
		absent, present := &captures[8].meta, &captures[7].meta
		switch fault {
		case 0: absent.tag = 0
		case 1: absent.tag = 255
		case 2: absent.length = 1
		case 3: absent.raw[4095] = 1
		case 4: absent.digest[31] = 1
		case 5: present.tag = 1
		case 6: present.length = 0
		case 7: present.length = -1
		case 8: present.length = 4097
		case 9: present.length = max(int)
		case 10: present.digest = {}
		case 11: present.digest[31] ~= 1
		case 12: present.raw[4095] = 1
		case 13: present.length += 1
		}
		testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &out), dd.Error.Metadata)
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(want[:])), dd.Error.Metadata)
		testing.expect(t, out == {})
	}
}

@(private = "file")
Measure_Fixture_Seal_Test_Storage :: struct {
	before: [size_of(FWitness)]u8,
	captures: [9]FWitness,
	after: [558]u8,
}

@(test)
work_measure_fixture_seal_rejects_storage_and_lengths :: proc(t: ^testing.T) {
	allocator := context.allocator
	storage, err := new(Measure_Fixture_Seal_Test_Storage, allocator)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) || !testing.expect(t, storage != nil) {
		return
	}
	defer testing.expect_value(t, free(storage, allocator), mem.Allocator_Error.None)
	captures := &storage.captures
	workspace := MEASURE_FIXTURE_SEAL_TEST_WORKSPACE
	pin := measure_fixture_seal_test_pin(t)
	measure_fixture_seal_test_init(t, captures, false)
	want: [558]u8
	if !measure_fixture_seal_test_decode(t, MEASURE_FIXTURE_SEAL_TEST_ABSENT_SEAL, want[:]) {
		return
	}

	out: [558]u8
	testing.expect_value(t, measure_fixture_seal(workspace, pin, nil, &out), dd.Error.Invalid)
	testing.expect(t, out == {})
	testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, nil), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_check_seal(workspace, pin, nil, string(want[:])), dd.Error.Invalid)
	missing := transmute(string)mem.Raw_String{nil, 558}
	testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, missing), dd.Error.Invalid)
	wire: [559]u8
	copy(wire[:], want[:])
	for size in ([?]int{0, 1, 20, 21, 85, 525, 526, 557, 559}) {
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(wire[:size])), dd.Error.Bounds)
	}

	out[557] = 1
	dirty := out
	testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &out), dd.Error.Invalid)
	testing.expect_value(t, out, dirty)

	// Test both overlap directions and an interior span whose bytes are
	// all zero. Each entire candidate span is backed by the same owner.
	bytes := mem.ptr_to_bytes(storage)
	start :: int(offset_of(Measure_Fixture_Seal_Test_Storage, captures))
	end :: int(offset_of(Measure_Fixture_Seal_Test_Storage, after))
	inside :: start + int(offset_of(FWitness, meta)) + int(offset_of(FMeta, raw))
	for at in ([3]int{start-557, end-1, inside}) {
		span := bytes[at:at+558]
		alias := cast(^[558]u8)raw_data(span)
		before := alias^
		testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, alias), dd.Error.Invalid)
		testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(span)), dd.Error.Invalid)
		testing.expect_value(t, alias^, before)
	}

	testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &storage.after), dd.Error.None)
	testing.expect_value(t, storage.after, want)
	testing.expect_value(t, measure_fixture_check_seal(workspace, pin, captures, string(storage.after[:])), dd.Error.None)
	testing.expect_value(t, measure_fixture_seal(workspace, pin, captures, &storage.after), dd.Error.Invalid)
	testing.expect_value(t, storage.after, want)
}
