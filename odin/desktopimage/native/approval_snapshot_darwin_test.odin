#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:testing"

@(private = "file")
Snapshot_Test_Version :: "1.2.3"
@(private = "file")
Snapshot_Test_Asset :: "noko-app-1.2.3-darwin-arm64.dmg"
@(private = "file")
Snapshot_Test_Destination :: "approved destination"
@(private = "file")
Snapshot_Test_UID :: 0xf1020304

@(private = "file")
snapshot_test_id :: proc(inode: u8) -> dd.Root_ID {
	return {0xf1234567, u64(inode)}
}

@(private = "file")
snapshot_test_stat :: proc(inode: u8, directory: bool, length: u8) -> Held_File_Stamp {
	mode: u16 = 0o040700 if directory else 0o100600
	return {
		id = snapshot_test_id(inode), mode = transmute(type_of((Held_File_Stamp{}).mode))mode,
		uid = Snapshot_Test_UID, gid = 5, length = type_of((Held_File_Stamp{}).length)(length),
		links = 2 if directory else 1, modified = {-1, 1}, changed = {2, 3},
		created = {-3, 999_999_999}, generation = u32(inode) if directory else 0,
	}
}

@(private = "file")
snapshot_test_creation :: proc(stat: Held_File_Stamp, root, parent: u8, slot: string,
                               directory, tagged: bool) -> Held_Metadata_Pin {
	p: Held_Metadata_Pin
	p.binding = {{0 = 10}, {0 = 1}, {0 = 11}, snapshot_test_id(root), snapshot_test_id(parent), {},
	             .Directory if directory else .File}
	copy(p.binding.slot[:], slot)
	p.identity = {stat.id, stat.generation, stat.created}
	p.stamp = {2, {0 = 90}} if tagged else {1, {}}
	return p
}

@(private = "file")
snapshot_test_file :: proc(inode, parent, length, digest: u8, leaf, slot: string,
                           candidate := false) -> Held_Set_File {
	stat := snapshot_test_stat(inode, false, length)
	p := snapshot_test_creation(stat, 2, parent, slot, false, inode == 4)
	f := Held_Set_File{
		local_pin = {
			parent = snapshot_test_id(parent), id = stat.id, content = {u64(length), {0 = digest}},
			stamp = stat, provenance = p.stamp, binding = p.binding, ticket_mode = .No_Ticket,
		},
		creation = {} if candidate else p,
	}
	copy(f.local_pin.leaf[:], leaf)
	return f
}

@(private = "file")
snapshot_test_value :: proc(at: Engine_Files_At, destination := Snapshot_Test_Destination) -> Approval_Snapshot {
	candidate := at == .Candidate
	root_slot := "candidate-01000000000000000000000000000000" if candidate else "copy-01000000000000000000000000000000"
	m := Held_Set_Material{
		at = at, run = {0 = 10}, attempt = {0 = 1}, request = {0 = 11}, uid = Snapshot_Test_UID,
		version_len = len(Snapshot_Test_Version), parent = snapshot_test_id(1),
		expected = {
			parent = snapshot_test_id(1), root = snapshot_test_id(2),
			image = {snapshot_test_id(3), 13, {0 = 33}}, checksum = {snapshot_test_id(4), 14, {0 = 34}},
			manifest = {snapshot_test_id(5), 15, {0 = 35}},
		},
	}
	copy(m.version[:], Snapshot_Test_Version)
	if at == .Durable {
		m.destination_len = len(destination)
		copy(m.destination[:], destination)
	}
	root := snapshot_test_stat(2, true, 8)
	e := Held_Set_Evidence{
		material = m, parent_stat = snapshot_test_stat(1, true, 9),
		root = {root, snapshot_test_creation(root, 1, 1, root_slot, true, true)},
		image = snapshot_test_file(3, 2, 13, 33, Snapshot_Test_Asset, Snapshot_Test_Asset, candidate),
		checksum = snapshot_test_file(4, 2, 14, 34, Snapshot_Test_Asset + ".sha256", Snapshot_Test_Asset + ".sha256"),
		manifest = snapshot_test_file(5, 2, 15, 35, "image.record", "image.record"),
	}
	if at >= .Copy_With_Cask {
		e.material.expected.casks_dir = snapshot_test_id(6)
		e.material.expected.cask = {snapshot_test_id(7), 17, {0 = 37}}
		casks := snapshot_test_stat(6, true, 8)
		e.casks = {casks, snapshot_test_creation(casks, 2, 2, "Casks", true, false)}
		e.cask = snapshot_test_file(7, 6, 17, 37, "noko-app.rb", "Casks/noko-app.rb")
	}
	g := Engine_Grant{
		operation = .Produce, namespace = .Release,
		caller = {0 = 12}, run = {0 = 10}, nonce = {0 = 13}, attempt = {0 = 1}, request = {0 = 11}, policy = {0 = 14},
		parent = snapshot_test_id(1), deadline = 0x0102,
		workspace = snapshot_test_id(8), metadata_owner = snapshot_test_id(9),
		network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG},
	}
	effect := di.Effect.Candidate_Close
	if !candidate {
		g.operation, g.review, g.manifest = .Handoff, {0 = 15}, {0 = 35}
		g.workspace, g.metadata_owner, g.network = {}, {}, {.Validate, .Assess}
		g.destination = {snapshot_test_id(1), destination}
		effect = .Durable_Reopen if at == .Durable else .Seal_Set
	}
	return {{g, effect}, e}
}

// Byte fixtures specify positions independently of the typed fixtures and codecs.
@(private = "file")
snapshot_test_wire_id :: proc(w: []u8, inode: u8) {
	copy(w[4:], "\xf1\x23\x45\x67")
	w[15] = inode
}

@(private = "file")
snapshot_test_wire_stat :: proc(w: []u8, inode: u8, directory: bool, length: u8) {
	snapshot_test_wire_id(w, inode)
	copy(w[16:], "\x41\xc0" if directory else "\x81\x80")
	copy(w[18:], "\xf1\x02\x03\x04\x00\x00\x00\x05")
	w[33] = length
	w[41] = 2 if directory else 1
	copy(w[42:], "\xff\xff\xff\xff\xff\xff\xff\xff")
	w[57], w[65], w[73] = 1, 2, 3
	copy(w[74:], "\xff\xff\xff\xff\xff\xff\xff\xfd\x00\x00\x00\x00\x3b\x9a\xc9\xff")
	if directory do w[97] = inode
}

@(private = "file")
snapshot_test_wire_binding :: proc(w: []u8, root, parent: u8, slot: string, directory: bool) {
	w[0], w[16], w[32] = 10, 1, 11
	snapshot_test_wire_id(w[64:], root)
	snapshot_test_wire_id(w[80:], parent)
	copy(w[96:], slot)
	w[351] = 2 if directory else 1
}

@(private = "file")
snapshot_test_wire_stamp :: proc(w: []u8, tagged: bool) {
	w[0] = 2 if tagged else 1
	if tagged do w[1] = 90
}

@(private = "file")
snapshot_test_wire_creation :: proc(w: []u8, inode, root, parent: u8, slot: string, directory, tagged: bool) {
	snapshot_test_wire_binding(w, root, parent, slot, directory)
	snapshot_test_wire_id(w[352:], inode)
	if directory do w[371] = inode
	copy(w[372:], "\xff\xff\xff\xff\xff\xff\xff\xfd\x00\x00\x00\x00\x3b\x9a\xc9\xff")
	snapshot_test_wire_stamp(w[388:], tagged)
}

@(private = "file")
snapshot_test_wire_pin :: proc(w: []u8, inode, parent, length, digest: u8, leaf, slot: string) {
	snapshot_test_wire_id(w, parent)
	snapshot_test_wire_id(w[16:], inode)
	w[39], w[40] = length, digest
	copy(w[112:], leaf)
	snapshot_test_wire_stat(w[494:], inode, false, length)
	snapshot_test_wire_stamp(w[592:], inode == 4)
	snapshot_test_wire_binding(w[625:], 2, parent, slot, false)
	w[977] = 1
}

@(private = "file")
snapshot_test_wire_material :: proc(w: []u8, tag: u8, destination: string) {
	w[0], w[1], w[17], w[33] = tag, 10, 1, 11
	copy(w[65:], "\xf1\x02\x03\x04\x00\x00\x00\x05" + Snapshot_Test_Version)
	if tag == 5 {
		w[204] = u8(len(destination))
		copy(w[205:], destination)
	}
	snapshot_test_wire_id(w[460:], 1)
	snapshot_test_wire_id(w[476:], 1)
	snapshot_test_wire_id(w[492:], 2)
	snapshot_test_wire_id(w[524:], 3)
	w[547], w[548] = 13, 33
	snapshot_test_wire_id(w[580:], 4)
	w[603], w[604] = 14, 34
	snapshot_test_wire_id(w[636:], 5)
	w[659], w[660] = 15, 35
	if tag >= 3 {
		snapshot_test_wire_id(w[508:], 6)
		snapshot_test_wire_id(w[692:], 7)
		w[715], w[716] = 17, 37
	}
}

@(private = "file")
snapshot_test_wire :: proc(tag: u8, destination: string) -> (w: [7992]u8, size: int) {
	candidate := tag == 1
	w[0], w[1] = (1 if candidate else 3), 1
	w[2], w[18], w[34], w[50], w[82], w[114] = 12, 10, 13, 1, 11, 14
	d := 0
	if !candidate {
		w[66], w[146] = 15, 35
		d = len(destination)
	}
	// G starts with 2 bytes, 5 IDs and 3 hashes, so the four D start at 178.
	if candidate {
		snapshot_test_wire_id(w[178:], 8)
		snapshot_test_wire_id(w[194:], 9)
	} else {
		snapshot_test_wire_id(w[226:], 1)
	}
	snapshot_test_wire_id(w[210:], 1)
	// T uses a four-byte length. These fixtures exercise d=0 through d=255.
	w[242], w[243], w[244], w[245] = 0, 0, 0, u8(d)
	if !candidate do copy(w[246:], destination)
	w[246+d] = 31 if candidate else 96
	w[253+d], w[254+d] = 1, 2
	w[255+d] = 39 if candidate else (56 if tag == 4 else 59)

	snapshot_test_wire_material(w[256+d:], tag, destination)
	snapshot_test_wire_stat(w[1004+d:], 1, true, 9)
	snapshot_test_wire_stat(w[1102+d:], 2, true, 8)
	slot := "candidate-01000000000000000000000000000000" if candidate else "copy-01000000000000000000000000000000"
	snapshot_test_wire_creation(w[1200+d:], 2, 1, 1, slot, true, true)
	snapshot_test_wire_pin(w[1621+d:], 3, 2, 13, 33, Snapshot_Test_Asset, Snapshot_Test_Asset)
	if !candidate do snapshot_test_wire_creation(w[2599+d:], 3, 2, 2, Snapshot_Test_Asset, false, false)
	snapshot_test_wire_pin(w[3020+d:], 4, 2, 14, 34, Snapshot_Test_Asset + ".sha256", Snapshot_Test_Asset + ".sha256")
	snapshot_test_wire_creation(w[3998+d:], 4, 2, 2, Snapshot_Test_Asset + ".sha256", false, true)
	snapshot_test_wire_pin(w[4419+d:], 5, 2, 15, 35, "image.record", "image.record")
	snapshot_test_wire_creation(w[5397+d:], 5, 2, 2, "image.record", false, false)
	if !candidate {
		snapshot_test_wire_stat(w[5818+d:], 6, true, 8)
		snapshot_test_wire_creation(w[5916+d:], 6, 2, 2, "Casks", true, false)
		snapshot_test_wire_pin(w[6337+d:], 7, 6, 17, 37, "noko-app.rb", "Casks/noko-app.rb")
		snapshot_test_wire_creation(w[7315+d:], 7, 2, 6, "Casks/noko-app.rb", false, false)
	}
	return w, 7736 + d
}

@(private = "file")
snapshot_test_expect_vector :: proc(t: ^testing.T, value: $T, expected: []u8, suffix_error: dd.Error) {
	size := len(expected)
	buffer: [7992]u8
	for &b in buffer do b = 0xa5
	n, err := approval_snapshot_encode(nil, value)
	testing.expect(t, err == .None && n == size, "measure exact width")
	n, err = approval_snapshot_encode(buffer[:], value)
	testing.expect(t, err == .None && n == size, "encode exact width")
	testing.expect(t, string(buffer[:size]) == string(expected) && buffer[size] == 0xa5, "canonical bytes")
	// Give decode independent bytes and encode borrowed output to separate storage.
	got, decoded := approval_snapshot_decode(T, expected)
	testing.expect(t, decoded == .None && got == value, "decode independent vector")
	n, err = approval_snapshot_encode(buffer[:], got)
	testing.expect(t, err == .None && n == size && string(buffer[:size]) == string(expected), "canonical re-encoding")
	for end in 0..<size {
		got, decoded = approval_snapshot_decode(T, expected[:end])
		if decoded != .Record || got != (T{}) {
			testing.expect(t, false, "truncation must refuse and return an empty value")
			break
		}
	}
	got, decoded = approval_snapshot_decode(T, buffer[:size+1])
	testing.expect(t, decoded == suffix_error && got == (T{}), "suffix must refuse")
	n, err = approval_snapshot_encode(buffer[:size-1], value)
	testing.expect(t, err == .Bounds && n == 0 && string(buffer[:size]) == string(expected), "undersized output unchanged")
}

@(test)
approval_snapshot_material_vectors :: proc(t: ^testing.T) {
	for at, i in ([5]Engine_Files_At{.Candidate, .Copy, .Copy_With_Cask, .Sealed, .Durable}) {
		expected: [748]u8
		snapshot_test_wire_material(expected[:], u8(i+1), Snapshot_Test_Destination)
		v := snapshot_test_value(at)
		snapshot_test_expect_vector(t, v.evidence.material, expected[:], .Bounds)
	}
}

@(test)
approval_snapshot_canonical_vectors :: proc(t: ^testing.T) {
	for at, i in ([3]Engine_Files_At{.Candidate, .Sealed, .Durable}) {
		tags := [3]u8{1, 4, 5}
		expected, n := snapshot_test_wire(tags[i], Snapshot_Test_Destination)
		snapshot_test_expect_vector(t, snapshot_test_value(at), expected[:n], .Record)
	}
	destination_bytes: [255]u8
	for &b in destination_bytes do b = 'd'
	destination := string(destination_bytes[:])
	expected, n := snapshot_test_wire(5, destination)
	snapshot_test_expect_vector(t, snapshot_test_value(.Durable, destination), expected[:n], .Bounds)
}

@(test)
approval_revision_canonical_vectors :: proc(t: ^testing.T) {
	snapshot := snapshot_test_value(.Candidate)
	for effect, i in ([3]di.Effect{.Create_Dmg, .Sign_Dmg, .Dmg_Staple}) {
		tags := [3]u8{24, 25, 28}
		value := Approval_Revision{effect, {0 = 0x81, 1 = 0x82}, snapshot.evidence.image.local_pin}
		expected: [995]u8
		expected[0], expected[1], expected[2] = tags[i], 0x81, 0x82
		snapshot_test_wire_pin(expected[17:], 3, 2, 13, 33, Snapshot_Test_Asset, Snapshot_Test_Asset)
		snapshot_test_expect_vector(t, value, expected[:], .Bounds)
		buffer: [995]u8
		n, err := approval_revision_encode(buffer[:], value)
		got, decoded := approval_revision_decode(expected[:])
		testing.expect(t, err == .None && n == 995 && buffer == expected && decoded == .None && got == value)
	}
}

@(private = "file")
snapshot_test_reject_value :: proc(t: ^testing.T, value: $T) {
	buffer, before: [7992]u8
	for &b in before do b = 0x5a
	buffer = before
	n, err := approval_snapshot_encode(buffer[:], value)
	testing.expect(t, n == 0 && err == .Record && buffer == before, "invalid value must leave buffer unchanged")
	n, err = approval_snapshot_encode(nil, value)
	testing.expect(t, n == 0 && err == .Record, "size query validates the same value")
}

@(private = "file")
snapshot_test_reject_byte :: proc(t: ^testing.T, $T: typeid, bytes: []u8, offset: int, replacement: u8) {
	original := bytes[offset]
	bytes[offset] = replacement
	value, error := approval_snapshot_decode(T, bytes)
	bytes[offset] = original
	testing.expect(t, error == .Record && value == (T{}), "invalid wire value must decode to empty")
}

@(test)
approval_snapshot_rejects_material_bounds_and_tails :: proc(t: ^testing.T) {
	base := snapshot_test_value(.Durable).evidence.material
	for limit in ([4]int{-1, 0, 129, max(int)}) {
		bad := base
		bad.version_len = limit
		snapshot_test_reject_value(t, bad)
	}
	for limit in ([4]int{-1, 0, 256, max(int)}) {
		bad := base
		bad.destination_len = limit
		snapshot_test_reject_value(t, bad)
	}
	wire: [748]u8
	snapshot_test_wire_material(wire[:], 5, Snapshot_Test_Destination)
	for offset in ([10]int{0, 69, 72, 75, 200, 201, 205, 459, 460, 492}) {
		snapshot_test_reject_byte(t, Held_Set_Material, wire[:], offset, 0xff)
	}
	for offset in ([4]int{1, 17, 33, 548}) {
		snapshot_test_reject_byte(t, Held_Set_Material, wire[:], offset, 0)
	}
	for leaf in ([6]string{"COPY-reserved", "candidate-reserved", "Work-reserved", "..", "a/b", "\xff"}) {
		bad := snapshot_test_value(.Durable, leaf)
		snapshot_test_reject_value(t, bad.evidence.material)
		snapshot_test_reject_value(t, bad)
	}
	bad := base
	bad.expected.checksum.size = size_of(di.Image_Checksum) + 1
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.expected.manifest.size = di.IMAGE_MANIFEST_MAX_BYTES + 1
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.expected.cask.size = dd.MAX_RECORD_BYTES + 1
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.expected.image.size = (1 << 61) - 1
	n, err := approval_snapshot_encode(nil, bad)
	testing.expect(t, n == 748 && err == .None)
	bad.expected.image.size += 1
	snapshot_test_reject_value(t, bad)

	full_version := base
	for &b in full_version.version do b = 'a'
	copy(full_version.version[:], "1.2.3-")
	full_version.version_len = 128
	n, err = approval_snapshot_encode(wire[:], full_version)
	got, decoded := approval_snapshot_decode(Held_Set_Material, wire[:])
	testing.expect(t, err == .None && n == 748 && got == full_version && decoded == .None)
}

@(test)
approval_snapshot_rejects_inconsistent_rows :: proc(t: ^testing.T) {
	candidate := snapshot_test_value(.Candidate)
	bad := candidate
	bad.origin.step = .Candidate_Reopen
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.material.run[1] = 1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.material.uid += 1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.parent_stat.id.inode += 1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.root.creation.identity.birth.tv_nsec -= 1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.root.creation.binding.slot[0] = 'C'
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.image.local_pin.binding.slot[0] = 'N'
	bad.evidence.image.local_pin.leaf[0] = 'N'
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.image.local_pin.content.digest[1] = 1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.material.expected.checksum.id = bad.evidence.material.expected.image.id
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.checksum.creation.identity.generation = 1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.manifest.creation.stamp = {}
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.casks.stat.created.tv_sec = -1
	snapshot_test_reject_value(t, bad)
	bad = candidate
	bad.evidence.cask.local_pin.ticket_name[126] = 1
	snapshot_test_reject_value(t, bad)

	sealed := snapshot_test_value(.Sealed)
	for at in ([2]Engine_Files_At{.Copy, .Copy_With_Cask}) {
		snapshot_test_reject_value(t, snapshot_test_value(at))
	}
	bad = sealed
	bad.origin.grant.manifest[1] = 1
	snapshot_test_reject_value(t, bad)
	bad = sealed
	bad.evidence.image.creation = {}
	snapshot_test_reject_value(t, bad)
	bad = sealed
	bad.evidence.cask.local_pin.parent = bad.evidence.root.stat.id
	bad.evidence.cask.local_pin.binding.parent = bad.evidence.root.stat.id
	bad.evidence.cask.creation.binding.parent = bad.evidence.root.stat.id
	snapshot_test_reject_value(t, bad)
	bad = sealed
	bad.evidence.material.destination_len = 1
	bad.evidence.material.destination[0] = 'x'
	snapshot_test_reject_value(t, bad)

	durable := snapshot_test_value(.Durable)
	bad = durable
	bad.origin.grant.destination.leaf = "other destination"
	snapshot_test_reject_value(t, bad)
	bad = durable
	bad.evidence.root.creation.binding.slot = durable.evidence.material.destination
	snapshot_test_reject_value(t, bad)

	wire, n := snapshot_test_wire(1, "")
	for offset in ([12]int{0, 1, 246, 255, 256, 257, 1022, 1102, 1621, 1661, 2214, 2598}) {
		snapshot_test_reject_byte(t, Approval_Snapshot, wire[:n], offset, 0xff)
	}
	for offset in 2599..<3020 {
		snapshot_test_reject_byte(t, Approval_Snapshot, wire[:n], offset, 1)
	}
	for offset in 5818..<7736 {
		snapshot_test_reject_byte(t, Approval_Snapshot, wire[:n], offset, 1)
	}

	// Both full birth readings can be structurally valid for the unwitnessed
	// image. Retaining and comparing the original full pin is a separate check.
	wire[1621+494+81] ~= 1
	changed, err := approval_snapshot_decode(Approval_Snapshot, wire[:n])
	testing.expect(t, err == .None && changed.evidence.material == candidate.evidence.material &&
	                changed.evidence.image.local_pin != candidate.evidence.image.local_pin)
}

@(test)
approval_revision_rejects_invalid_operand_and_tags :: proc(t: ^testing.T) {
	base := Approval_Revision{.Sign_Dmg, {0 = 1}, snapshot_test_value(.Candidate).evidence.image.local_pin}
	bad := base
	bad.effect = .Dmg_Accept
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.invocation = {}
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.pin.provenance = {2, {0 = 7}}
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.pin.binding.root.inode = 99
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.pin.binding.slot = {}
	copy(bad.pin.binding.slot[:], "dir/" + Snapshot_Test_Asset)
	snapshot_test_reject_value(t, bad)
	bad = base
	bad.pin.leaf[9], bad.pin.binding.slot[9] = 'x', 'x'
	snapshot_test_reject_value(t, bad)

	expected: [995]u8
	expected[0], expected[1] = 25, 1
	snapshot_test_wire_pin(expected[17:], 3, 2, 13, 33, Snapshot_Test_Asset, Snapshot_Test_Asset)
	for offset in ([10]int{0, 17, 56, 129+len(Snapshot_Test_Asset), 17+367, 17+494+82, 17+592, 17+593, 17+976, 994}) {
		snapshot_test_reject_byte(t, Approval_Revision, expected[:], offset, 0xff)
	}
	expected[1] = 0
	got, err := approval_revision_decode(expected[:])
	testing.expect(t, err == .Record && got == (Approval_Revision{}))
}

@(test)
approval_snapshot_composite_cursors :: proc(t: ^testing.T) {
	snapshot := snapshot_test_value(.Durable)
	revision := Approval_Revision{.Dmg_Staple, {0 = 8}, snapshot_test_value(.Candidate).evidence.image.local_pin}
	start :: 7
	snapshot_end :: start + 7736 + len(Snapshot_Test_Destination)
	revision_end :: snapshot_end + 995
	material_end :: revision_end + 748
	wire: [material_end+1]u8
	wire[0], wire[material_end] = 0x21, 0x22
	writer := Approval_Cursor{output = wire[:], at = start, limit = material_end}
	approval_snapshot_fields(&writer, snapshot)
	testing.expect(t, !writer.bad && writer.at == snapshot_end)
	approval_revision_fields(&writer, revision)
	testing.expect(t, !writer.bad && writer.at == revision_end)
	approval_snapshot_material_fields(&writer, snapshot.evidence.material)
	testing.expect(t, !writer.bad && writer.at == material_end && wire[0] == 0x21 && wire[material_end] == 0x22)
	reader := Approval_Cursor{input = wire[:], reading = true, at = start, limit = material_end}
	testing.expect(t, approval_snapshot_fields(&reader, {}) == snapshot && !reader.bad && reader.at == snapshot_end)
	testing.expect(t, approval_revision_fields(&reader, {}) == revision && !reader.bad && reader.at == revision_end)
	testing.expect(t, approval_snapshot_material_fields(&reader, {}) == snapshot.evidence.material &&
	                !reader.bad && reader.at == material_end)
	reader = {input = wire[:], reading = true, at = start, limit = snapshot_end - 1}
	testing.expect(t, approval_snapshot_fields(&reader, {}) == (Approval_Snapshot{}) && reader.bad &&
	                reader.at <= reader.limit)
}
