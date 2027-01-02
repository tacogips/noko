#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_FIXTURE_WIRE_TEST_ALT :: #load("testdata/alternating-baseline.hex", string)
@(private = "file")
MEASURE_FIXTURE_WIRE_TEST_ABSENT :: #load("testdata/absent-baseline.hex", string)

@(private = "file")
Measure_Fixture_Wire_Test_Vector :: struct {
	text, text_pin, wire_pin, seal_pin, nodes_pin: string,
}

@(private = "file")
MEASURE_FIXTURE_WIRE_TEST_VECTORS :: [2]Measure_Fixture_Wire_Test_Vector{
	{
		MEASURE_FIXTURE_WIRE_TEST_ALT,
		"3979807c0a3d28bbab74524c0188777cfdb1ca8cc8415ddab8b5d8c7a07ecc16",
		"eef6aa24ad4f1dc23acf335adba2cef917f9e79cbc3172ad75a0579026488ab6",
		"539f90e590720cd4638a95773da35d26cbb737e3a99d1d68ffa12fdf25821769",
		"9cd7da1a1f66ad5b1d6d8fb57b74806e500a6c46bbf55f87d6b18eb701270a4c",
	},
	{
		MEASURE_FIXTURE_WIRE_TEST_ABSENT,
		"0e30404825ebb276e30bff4d9deaf1828c02cd9a8dae676437bccdde614e484a",
		"cbeb789de46d1313726cac09fffe85d2e6bcb5cab0c52d0f59dcef466ad76c97",
		"b7887f9a99bd05a2557b208ae14be4c4357271196489ccc1f0c239d92928aa27",
		"c72929606507ff26cc0c27af993236fdba83aa2b4465f246e1cfdff626e2cec0",
	},
}

@(private = "file")
measure_fixture_wire_test_decode :: proc(t: ^testing.T, text: string, out: []u8) -> bool {
	if !testing.expect_value(t, len(text), 2 * len(out)) {
		return false
	}
	read, ok := hex.decode_into_buffer(transmute([]u8)text, out)
	return testing.expect(t, ok) && testing.expect_value(t, len(read), len(out))
}

@(private = "file")
measure_fixture_wire_test_hash :: proc(t: ^testing.T, bytes: []u8, pin: string) -> bool {
	digest: dd.Digest
	return measure_fixture_wire_test_decode(t, pin, digest[:]) &&
	       testing.expect_value(t, dd.digest_bytes(bytes), digest)
}

@(private = "file")
measure_fixture_wire_test_expected :: proc(t: ^testing.T, vector: Measure_Fixture_Wire_Test_Vector,
	expected: ^[7482]u8,
) -> bool {
	text := vector.text
	return testing.expect_value(t, len(text), 14965) &&
	       testing.expect_value(t, text[14964], u8('\n')) &&
	       measure_fixture_wire_test_hash(t, transmute([]u8)text, vector.text_pin) &&
	       measure_fixture_wire_test_decode(t, text[:14964], expected[:]) &&
	       measure_fixture_wire_test_hash(t, expected[:], vector.wire_pin) &&
	       measure_fixture_wire_test_hash(t, expected[4256:4814], vector.seal_pin) &&
	       measure_fixture_wire_test_hash(t, expected[5255:7482], vector.nodes_pin)
}

@(private = "file")
measure_fixture_wire_test_stat :: proc(inode: u64, mode, links: u16, size: i64, generation: u32) -> Retained_Stamp {
	return {
		dev = 0x01020304, ino = posix.ino_t(inode), mode = transmute(posix.mode_t)mode, uid = 501, gid = 20,
		links = posix.nlink_t(links), size = posix.off_t(size),
		modified = {tv_sec = -2, tv_nsec = 999999999}, changed = {tv_sec = 3, tv_nsec = 4},
		created = {tv_sec = 5, tv_nsec = 6}, generation = generation,
	}
}

@(private = "file")
measure_fixture_wire_test_path :: proc(path: ^Measure_Root_Path, text: string) {
	path^ = {length = len(text)}
	copy(path.bytes[:], text)
}

@(private = "file")
Measure_Fixture_Wire_Test_Payload :: [5][2534]u8

// Literal typed inputs use the independently reviewed table and the same
// frozen seal supplied to the encoder. The caller-checked plan's unrelated
// record/payload bodies are represented by distinct inert in-memory spans of
// the required lengths. The two input pin digests are literal reviewed pins.
@(private = "file")
measure_fixture_wire_test_inputs :: proc(t: ^testing.T, inv: ^FInventory, original: ^Originals,
	payload: ^Measure_Fixture_Wire_Test_Payload, seal: []u8, alternating: bool,
) -> bool {
	if !testing.expect_value(t, len(seal), 558) {
		return false
	}
	copy(original.seal[:], seal)
	plan := &original.plan
	records := &plan.records
	records.build_bytes, records.bundle_bytes = 2014, 751
	if !measure_fixture_wire_test_decode(t, "112233445566778899abcdef01234567", records.build.generation[:]) ||
	   !measure_fixture_wire_test_decode(t, "99aabbccddeeff001122334455667788", records.bundle.generation[:]) ||
	   !measure_fixture_wire_test_decode(t, "02a3341409498ace19ed30542f976955a09adf5bb83cc54e2680dac245fe49d5", records.build.digest[:]) ||
	   !measure_fixture_wire_test_decode(t, "7ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a", records.bundle.digest[:]) {
		return false
	}
	plan.build[0], plan.bundle[0] = 'b', 's'
	for size, slot in ([5]int{304, 304, 304, 1756, 2534}) {
		payload[slot][0] = u8(slot + 1)
		plan.payload[slot] = string(payload[slot][:size])
	}
	roots := [4]string{
		"/fixture run/run owner/workspace",
		"/fixture run/run owner",
		"/fixture run/source export",
		"/fixture run/toolchain export",
	}
	for path, index in roots {
		slot := FRoot(index)
		inode := u64(index + 1)
		root := &inv.roots[slot]
		root.present = true
		measure_fixture_wire_test_path(&root.path, path)
		root.stat = measure_fixture_wire_test_stat(inode, 0o040700, 2, 96, 1)
		root.meta.tag = 1
		plan.roots[slot] = {{0x01020304, inode}, root.path}
	}

	workspace :: "/fixture run/run owner/workspace"
	build :: workspace + "/build-112233445566778899abcdef01234567"
	stage :: workspace + "/stage-99aabbccddeeff001122334455667788"
	app :: stage + "/Noko.app"
	contents :: app + "/Contents"
	macos :: contents + "/MacOS"
	Test_Node :: struct {
		path: string,
		mode, links: u16,
		size: i64,
		body: string,
		digest: dd.Digest,
	}
	nodes := [17]Test_Node{
		{build,                        0o040700, 2,   96, "", {}},
		{stage,                        0o040700, 3,   96, "", {}},
		{build + "/build.record",       0o100600, 1, 2014, string(plan.build[:2014]), records.build.digest},
		{stage + "/bundle.record",      0o100600, 1,  751, string(plan.bundle[:751]), records.bundle.digest},
		{"/fixture run/run owner/stage-metadata-99aabbccddeeff001122334455667788",
		                                0o100400, 1,  558, string(seal), dd.digest_bytes(seal)},
		{build + "/noko-app",           0o100755, 1,  304, plan.payload[0], {}},
		{build + "/noko",               0o100755, 1,  304, plan.payload[1], {}},
		{build + "/noko-storage",       0o100755, 1,  304, plan.payload[2], {}},
		{app,                          0o040755, 3,   96, "", {}},
		{contents,                     0o040755, 4,   96, "", {}},
		{contents + "/Info.plist",      0o100644, 1, 1756, plan.payload[3], {}},
		{macos,                        0o040755, 2,   96, "", {}},
		{macos + "/noko",               0o100755, 1,  304, plan.payload[1], {}},
		{macos + "/noko-app",           0o100755, 1,  304, plan.payload[0], {}},
		{macos + "/noko-storage",       0o100755, 1,  304, plan.payload[2], {}},
		{contents + "/Resources",      0o040755, 2,   96, "", {}},
		{contents + "/Resources/NokoAppIcon.icns",
		                                0o100644, 1, 2534, plan.payload[4], {}},
	}
	present := FMeta{tag = 2, length = 3, raw = {1 = 255, 2 = 'A'}}
	if !measure_fixture_wire_test_decode(t, "f838751dbd71eee140b67adcc7d120f8cd6a785c170df45b017c41d1e33bc297", present.digest[:]) {
		return false
	}
	for literal, index in nodes {
		node := &inv.nodes[FNode(index)]
		inode := u64(0x100 + index)
		node.present = true
		measure_fixture_wire_test_path(&node.path, literal.path)
		node.stat = measure_fixture_wire_test_stat(inode, literal.mode, literal.links, literal.size, u32(7 + index))
		node.meta = present if alternating && index % 2 == 1 else {tag = 1}
		node.digest = literal.digest
		if len(literal.body) != 0 {
			node.bytes = literal.body
		}
		if len(node.bytes) > 0 && node.digest == {} {
			node.digest = dd.digest_bytes(transmute([]u8)node.bytes)
		}
		if index >= 8 {
			// The capture has only independently retained ID and provenance.
			// The final stat above is separate and has its own wire fields.
			capture := &original.creation[index - 8]
			capture.id = {0x01020304, inode}
			capture.meta = present if alternating && index % 2 == 1 else {tag = 1}
		}
	}
	original.captured = {0, 1, 2, 3, 4, 5, 6, 7, 8}
	return true
}

@(test)
work_measure_fixture_wire_known_answers :: proc(t: ^testing.T) {
	original, original_error := new(Originals, context.allocator)
	if !testing.expect(t, original_error == .None && original != nil) {
		return
	}
	defer free(original, context.allocator)
	inv, inventory_error := new(FInventory, context.allocator)
	if !testing.expect(t, inventory_error == .None && inv != nil) {
		return
	}
	defer free(inv, context.allocator)

	for vector, index in MEASURE_FIXTURE_WIRE_TEST_VECTORS {
		expected, actual: [7482]u8
		payload: Measure_Fixture_Wire_Test_Payload
		if !measure_fixture_wire_test_expected(t, vector, &expected) ||
		   !measure_fixture_wire_test_inputs(t, inv, original, &payload, expected[4256:4814], index == 0) ||
		   !testing.expect_value(t, measure_fixture_wire(inv, original, &actual), dd.Error.None) {
			return
		}
		// Every byte, grouped by independent root, pin, seal, witness and
		// node boundaries. Include each first and last byte in its own span.
		parts := [?]int{0, 1040, 2080, 3120, 4160, 4208, 4256, 4814, 5255, 7482}
		for start, part in parts[:len(parts) - 1] {
			for offset in start ..< parts[part + 1] {
				if !testing.expectf(t, actual[offset] == expected[offset], "vector %d, part %d, offset %d", index, part, offset) {
					return
				}
			}
		}
		testing.expect_value(t, string(actual[4256:4277]), "NOKO-STAGE-METADATA\x00\x01")
		testing.expect_value(t, string(actual[4814:4831]), "\x00\x00\x00\x00\x01\x02\x03\x04\x00\x00\x00\x00\x00\x00\x01\x08\x01")
		testing.expect_value(t, string(actual[5255 + 42:5255 + 58]), "\xff\xff\xff\xff\xff\xff\xff\xfe\x00\x00\x00\x00\x3b\x9a\xc9\xff")
		testing.expect_value(t, original.baseline, [7482]u8{})
	}
}

@(test)
work_measure_fixture_wire_provenance_limits :: proc(t: ^testing.T) {
	original, err := new(Originals, context.allocator)
	if !testing.expect(t, err == .None && original != nil) {
		return
	}
	defer free(original, context.allocator)
	inv := &original.inventory
	expected: [7482]u8
	payload: Measure_Fixture_Wire_Test_Payload
	if !measure_fixture_wire_test_expected(t, MEASURE_FIXTURE_WIRE_TEST_VECTORS[1], &expected) ||
	   !measure_fixture_wire_test_inputs(t, inv, original, &payload, expected[4256:4814], false) {
		return
	}

	pins := [2]string{
		"0260568eb59a5e4de9f0d7eac693a2470656d546d489801f64f3f68202c1314b9d",
		"0272c494605e7b1d6d70ac853f569083f1862fa7b723491ad7cda108ae2221a05d",
	}
	for length, index in ([2]int{1, 4096}) {
		meta := &inv.nodes[.Build].meta
		meta.tag, meta.length = 2, length
		for &byte, j in meta.raw[:length] {
			byte = u8(j % 256)
		}
		stamp: [33]u8
		if !measure_fixture_wire_test_decode(t, pins[index], stamp[:]) {
			return
		}
		copy(meta.digest[:], stamp[1:])
		out: [7482]u8
		if !testing.expect_value(t, measure_fixture_wire(inv, original, &out), dd.Error.None) {
			return
		}
		testing.expect_value(t, string(out[5353:5386]), string(stamp[:]))
		testing.expect_value(t, string(out[:5353]), string(expected[:5353]))
		testing.expect_value(t, string(out[5386:]), string(expected[5386:]))
	}

	// Signed time is a pair of independent fields. An extreme final App
	// mtime changes only that node record and leaves its newborn witness intact.
	inv.nodes[.Build].meta = {tag = 1}
	inv.nodes[.App].stat.modified.tv_sec = posix.time_t(min(i64))
	out: [7482]u8
	if testing.expect_value(t, measure_fixture_wire(inv, original, &out), dd.Error.None) {
		testing.expect_value(t, string(out[6345:6353]), "\x80\x00\x00\x00\x00\x00\x00\x00")
		testing.expect_value(t, string(out[:6345]), string(expected[:6345]))
		testing.expect_value(t, string(out[6353:]), string(expected[6353:]))
	}
}

@(test)
work_measure_fixture_wire_rejects_bad_inventory :: proc(t: ^testing.T) {
	original, err := new(Originals, context.allocator)
	if !testing.expect(t, err == .None && original != nil) {
		return
	}
	defer free(original, context.allocator)
	inv := &original.inventory
	expected, out: [7482]u8
	payload: Measure_Fixture_Wire_Test_Payload
	if !measure_fixture_wire_test_expected(t, MEASURE_FIXTURE_WIRE_TEST_VECTORS[0], &expected) {
		return
	}

	Failure :: enum {
		Absent_Root, Absent_Node, Zero_Device, Zero_Inode, Duplicate_Root, Duplicate_Node,
		Foreign_Node, Wrong_Anchor, Path_Length, Dirty_Padding, Bad_UTF8, Dot_Component,
		Wrong_Parent, Mode_Bits, UID, Flags, Zero_Links, Hardlink, Negative_Size,
		Bad_Mtime, Bad_Ctime, Bad_Birth, Name_Count, Name_Length, Directory_Data,
		Record_Length, Payload_Length, Stat_Length, Swapped_Role, Seal_Content,
		Content_Digest, Pin, Witness_Missing, Witness_ID, Witness_Bytes, Witness_Stamp,
		Tag, Absent_Length, Absent_Digest, Present_Empty, Present_Too_Long, Present_Digest, Raw_Byte,
	}
	for fault in Failure {
		if !measure_fixture_wire_test_inputs(t, inv, original, &payload, expected[4256:4814], true) {
			return
		}
		root := &inv.roots[.Workspace]
		build := &inv.nodes[.Build]
		node := &inv.nodes[.Icon] // Deliberately late failures exercise no partial publication.
		want := dd.Error.Identity
		seal_copy: [558]u8
		switch fault {
		case .Absent_Root:
			root.present = false
			want = .Invalid
		case .Absent_Node:
			node.present = false
			want = .Invalid
		case .Zero_Device: node.stat.dev = 0
		case .Zero_Inode: node.stat.ino = 0
		case .Duplicate_Root:
			original.plan.roots[.Store].id.inode = 1
			inv.roots[.Store].stat.ino = 1
		case .Duplicate_Node: node.stat.ino = build.stat.ino
		case .Foreign_Node: node.stat.dev = 0x01020305
		case .Wrong_Anchor: original.plan.roots[.Workspace].id.inode = 42
		case .Path_Length: node.path.length = 1024
		case .Dirty_Padding: node.path.bytes[1023] = 'x'
		case .Bad_UTF8: node.path.bytes[1] = 0xff
		case .Dot_Component:
			node.path.bytes[1], node.path.bytes[2] = '.', '/'
		case .Wrong_Parent: node.path.bytes[1] = 'F'
		case .Mode_Bits: node.stat.mode = transmute(posix.mode_t)u16(0o104644)
		case .UID: node.stat.uid += 1
		case .Flags: node.stat.flags = 1
		case .Zero_Links:
			node.stat.links = 0
			want = .Bounds
		case .Hardlink: node.stat.links = 2
		case .Negative_Size:
			node.stat.size = -1
			want = .Bounds
		case .Bad_Mtime:
			node.stat.modified.tv_nsec = -1
			want = .Bounds
		case .Bad_Ctime:
			node.stat.changed.tv_nsec = 1_000_000_000
			want = .Bounds
		case .Bad_Birth:
			node.stat.created.tv_nsec = max(i64)
			want = .Bounds
		case .Name_Count:
			build.names.count = 5
			want = .Bounds
		case .Name_Length:
			build.names.count = 1
			build.names.lengths[0] = 256
			want = .Bounds
		case .Directory_Data:
			root.bytes = "invalid"
			want = .Invalid
		case .Record_Length:
			original.plan.records.bundle_bytes = 1025
			want = .Bounds
		case .Payload_Length:
			original.plan.payload[4] = ""
			want = .Bounds
		case .Stat_Length:
			node.stat.size += 1
			want = .Bounds
		case .Swapped_Role:
			inv.nodes[.Main].bytes = original.plan.payload[1]
			want = .Membership
		case .Seal_Content:
			copy(seal_copy[:], expected[4256:4814])
			seal_copy[557] ~= 1
			inv.nodes[.Seal].bytes = string(seal_copy[:])
			want = .Membership
		case .Content_Digest:
			node.digest[0] ~= 1
			want = .Pin
		case .Pin:
			original.plan.records.build.generation = {}
			want = .Pin
		case .Witness_Missing:
			original.captured -= {8}
			want = .Metadata
		case .Witness_ID: original.creation[8].id.inode -= 1
		case .Witness_Bytes:
			original.creation[7].meta.raw[1] ~= 1
			want = .Metadata
		case .Witness_Stamp:
			original.creation[0].meta = original.creation[1].meta
			want = .Metadata
		case .Tag:
			node.meta.tag = 0
			want = .Metadata
		case .Absent_Length:
			node.meta.length = 1
			want = .Metadata
		case .Absent_Digest:
			node.meta.digest[0] = 1
			want = .Metadata
		case .Present_Empty:
			inv.nodes[.Resources].meta.length = 0
			want = .Metadata
		case .Present_Too_Long:
			inv.nodes[.Resources].meta.length = 4097
			want = .Metadata
		case .Present_Digest:
			inv.nodes[.Resources].meta.digest = {}
			want = .Metadata
		case .Raw_Byte:
			inv.nodes[.Resources].meta.raw[1] ~= 1
			want = .Metadata
		}
		got := measure_fixture_wire(inv, original, &out)
		testing.expectf(t, got == want, "%v: got %v, expected %v", fault, got, want)
		if !testing.expect(t, out == {}) {
			return
		}
		build.names = {}
		empty: string
		root.bytes = empty
	}
}

@(test)
work_measure_fixture_wire_rejects_live_or_aliased_output :: proc(t: ^testing.T) {
	original, err := new(Originals, context.allocator)
	if !testing.expect(t, err == .None && original != nil) {
		return
	}
	defer free(original, context.allocator)
	inv := &original.inventory
	expected, out: [7482]u8
	payload: Measure_Fixture_Wire_Test_Payload
	if !measure_fixture_wire_test_expected(t, MEASURE_FIXTURE_WIRE_TEST_VECTORS[1], &expected) ||
	   !measure_fixture_wire_test_inputs(t, inv, original, &payload, expected[4256:4814], false) {
		return
	}

	testing.expect_value(t, measure_fixture_wire(nil, original, &out), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_wire(inv, nil, &out), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_wire(inv, original, nil), dd.Error.Invalid)
	testing.expect(t, out == {})
	testing.expect_value(t, measure_fixture_wire(inv, original, &original.baseline), dd.Error.Invalid)
	testing.expect(t, original.baseline == {})
	out[7481] = 0xa5
	testing.expect_value(t, measure_fixture_wire(inv, original, &out), dd.Error.Invalid)
	testing.expect_value(t, out, [7482]u8{7481 = 0xa5})

	// Alias a valid borrow even when the output itself starts out all zero.
	backing: [7500]u8
	copy(backing[:2534], inv.nodes[.Icon].bytes)
	inv.nodes[.Icon].bytes = string(backing[:2534])
	overlap := cast(^[7482]u8)raw_data(backing[18:])
	testing.expect_value(t, measure_fixture_wire(inv, original, overlap), dd.Error.Invalid)
	testing.expect_value(t, backing, [7500]u8{0 = 5})
}
