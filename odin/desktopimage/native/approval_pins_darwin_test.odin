#+test

#+build darwin
package imagenative

import "core:testing"
import dd "../../desktopdelivery"

@(private = "file")
Pin_Digest :: dd.Digest{0 = 0x71, 1 = 0x72}
@(private = "file")
Pin_Root :: dd.Root_ID{0xf1234567, 0x9000000000000042}
@(private = "file")
Pin_Node :: dd.Root_ID{0xf1234567, 0x8000000000000043}
@(private = "file")
Pin_Root_Bytes :: "\x00\x00\x00\x00\xf1\x23\x45\x67\x90\x00\x00\x00\x00\x00\x00\x42"
@(private = "file")
Pin_Node_Bytes :: "\x00\x00\x00\x00\xf1\x23\x45\x67\x80\x00\x00\x00\x00\x00\x00\x43"
@(private = "file")
Pin_Birth_Bytes :: "\xff\xff\xff\xff\xff\xff\xff\xfd\x00\x00\x00\x00\x3b\x9a\xc9\xff"

@(private = "file")
pin_vectors :: proc(directory := false) -> (
	file: Held_Set_File, dir: Held_Set_Directory, stat: [98]u8, stamp: [33]u8,
	binding: [352]u8, creation: [421]u8, pin: [978]u8, dir_bytes: [519]u8, file_bytes: [1399]u8,
) {
	s := Held_File_Stamp{
		id = Pin_Node, mode = transmute(type_of((Held_File_Stamp{}).mode))u16(0o100600),
		uid = 0xf1020304, gid = 0x05060708, length = 0x101, links = 1,
		modified = {-1, 1}, changed = {2, 128}, created = {-3, 999_999_999},
	}
	p := Held_Metadata_Pin{
		binding = {
			run = {0 = 0x11, 1 = 0x12}, attempt = {0 = 0x21, 1 = 0x22}, request = {0 = 0x31, 1 = 0x32},
			root = Pin_Root, parent = Pin_Root, slot = {0 = 'f', 1 = 'i', 2 = 'l', 3 = 'e'}, kind = .File,
		},
		identity = {Pin_Node, 0, {-3, 999_999_999}},
		stamp = {tag = 2, digest = {0 = 0x61, 1 = 0x62}},
	}
	if directory {
		s.mode = transmute(type_of(s.mode))u16(0o040700)
		s.length, s.links, s.generation = 0, 65_535, 0xa1b2c3d4
		p.identity.generation = 0xa1b2c3d4
		p.binding.kind, p.binding.slot = .Directory, {0 = 'D', 1 = 'i', 2 = 'r'}
		p.stamp = HELD_METADATA_ABSENT
	}
	dir = {s, p}
	file = {{
		parent = Pin_Root, id = Pin_Node, content = {0x101, Pin_Digest},
		leaf = {0 = 'f', 1 = 'i', 2 = 'l', 3 = 'e'}, stamp = s, provenance = p.stamp, binding = p.binding,
		ticket_mode = .No_Ticket,
	}, p}

	// Independent wire fixtures use literal byte positions and values.
	copy(stat[0:], Pin_Node_Bytes)
	copy(stat[16:], "\x81\x80\xf1\x02\x03\x04\x05\x06\x07\x08")
	copy(stat[32:], "\x01\x01")
	stat[41] = 1
	copy(stat[42:], "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x01")
	stat[65], stat[73] = 2, 128
	copy(stat[74:], Pin_Birth_Bytes)

	copy(stamp[:], "\x02\x61\x62")
	copy(binding[0:], "\x11\x12")
	copy(binding[16:], "\x21\x22")
	copy(binding[32:], "\x31\x32")
	copy(binding[64:], Pin_Root_Bytes)
	copy(binding[80:], Pin_Root_Bytes)
	copy(binding[96:], "file")
	binding[351] = 1
	if directory {
		copy(stat[16:], "\x41\xc0")
		copy(stat[32:], "\x00\x00")
		copy(stat[40:], "\xff\xff")
		copy(stat[94:], "\xa1\xb2\xc3\xd4")
		copy(binding[96:], "Dir\x00")
		binding[351] = 2
		copy(stamp[:], "\x01\x00\x00")
	}

	copy(creation[0:], binding[:])
	copy(creation[352:], Pin_Node_Bytes)
	if directory do copy(creation[368:], "\xa1\xb2\xc3\xd4")
	copy(creation[372:], Pin_Birth_Bytes)
	copy(creation[388:], stamp[:])
	copy(pin[0:], Pin_Root_Bytes)
	copy(pin[16:], Pin_Node_Bytes)
	copy(pin[38:], "\x01\x01\x71\x72")
	copy(pin[112:], "file")
	copy(pin[494:], stat[:])
	copy(pin[592:], stamp[:])
	copy(pin[625:], binding[:])
	pin[977] = 1

	copy(dir_bytes[0:], stat[:])
	copy(dir_bytes[98:], creation[:])
	copy(file_bytes[0:], pin[:])
	copy(file_bytes[978:], creation[:])
	return
}

@(private = "file")
pin_expect_vector :: proc(t: ^testing.T, value: $T, expected: []u8, row := Approval_Pin_Row.Active) {
	size := len(expected)
	n, err := approval_pin_encode(nil, value, row)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, n, size)
	buffer: [1400]u8
	for &b in buffer do b = 0xa5
	n, err = approval_pin_encode(buffer[:], value, row)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, n, size)
	testing.expect_value(t, string(buffer[:size]), string(expected))
	testing.expect_value(t, buffer[size], u8(0xa5))
	got, decoded := approval_pin_decode(T, expected, row)
	testing.expect_value(t, decoded, .None)
	testing.expect_value(t, got, value)
	n, err = approval_pin_encode(buffer[:size], got, row)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, n, size)
	testing.expect_value(t, string(buffer[:size]), string(expected))

	for end in 0..<size {
		got, decoded = approval_pin_decode(T, expected[:end], row)
		testing.expect_value(t, decoded, .Record)
		testing.expect_value(t, got, T{})
	}
	got, decoded = approval_pin_decode(T, buffer[:size+1], row)
	testing.expect_value(t, decoded, .Bounds)
	testing.expect_value(t, got, T{})
	n, err = approval_pin_encode(buffer[:size-1], value, row)
	testing.expect_value(t, err, .Bounds)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, string(buffer[:size]), string(expected))
}

@(private = "file")
pin_expect_bad_bytes :: proc(t: ^testing.T, $T: typeid, bytes: []u8, offsets: []int, row := Approval_Pin_Row.Active) {
	for at in offsets {
		original := bytes[at]
		bytes[at] = 0xff
		value, err := approval_pin_decode(T, bytes, row)
		bytes[at] = original
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, value, T{})
	}
}

@(private = "file")
pin_expect_bad_value :: proc(t: ^testing.T, value: $T, row := Approval_Pin_Row.Active) {
	buffer: [1399]u8
	for &b in buffer do b = 0xa5
	n, err := approval_pin_encode(buffer[:], value, row)
	testing.expect_value(t, err, .Record)
	testing.expect_value(t, n, 0)
	for b in buffer do testing.expect_value(t, b, u8(0xa5))
	n, err = approval_pin_encode(buffer[:0], value, row)
	testing.expect_value(t, err, .Record)
	testing.expect_value(t, n, 0)
	n, err = approval_pin_encode(nil, value, row)
	testing.expect_value(t, err, .Record)
	testing.expect_value(t, n, 0)
}

@(test)
approval_pins_independent_vectors_and_truncations :: proc(t: ^testing.T) {
	f, _, stat, stamp, binding, creation, pin, _, file := pin_vectors()
	_, d, d_stat, d_stamp, d_binding, d_creation, _, dir, _ := pin_vectors(true)
	pin_expect_vector(t, f.local_pin.stamp, stat[:])
	pin_expect_vector(t, f.local_pin.provenance, stamp[:])
	pin_expect_vector(t, f.local_pin.binding, binding[:])
	pin_expect_vector(t, f.creation, creation[:])
	pin_expect_vector(t, f.local_pin, pin[:])
	pin_expect_vector(t, f, file[:])
	pin_expect_vector(t, d.stat, d_stat[:])
	pin_expect_vector(t, d.creation.stamp, d_stamp[:])
	pin_expect_vector(t, d.creation.binding, d_binding[:])
	pin_expect_vector(t, d.creation, d_creation[:])
	pin_expect_vector(t, d, dir[:])

	// Binding alone can name the root. An exclusive creation needs a slot.
	root := d.creation.binding
	root.slot = {}
	for &b in d_binding[96:351] do b = 0
	pin_expect_vector(t, root, d_binding[:])
	d.creation.binding = root
	pin_expect_bad_value(t, d.creation)
}

@(private = "file")
pin_expect_inactive :: proc(t: ^testing.T, value: $T, populated: []u8) {
	zero: [1399]u8
	width := len(populated)
	pin_expect_vector(t, T{}, zero[:width], .Inactive)
	pin_expect_bad_value(t, T{})
	pin_expect_bad_value(t, value, .Inactive)
	for at in 0..<width {
		zero[at] = 1
		got, err := approval_pin_decode(T, zero[:width], .Inactive)
		zero[at] = 0
		testing.expect_value(t, err, .Record)
		testing.expect_value(t, got, T{})
	}
}

@(test)
approval_pins_inactive_and_candidate_creation_are_explicit :: proc(t: ^testing.T) {
	f, _, stat, stamp, binding, creation, pin, _, file := pin_vectors()
	_, d, _, _, _, _, _, dir, _ := pin_vectors(true)
	pin_expect_inactive(t, f.local_pin.stamp, stat[:])
	pin_expect_inactive(t, f.local_pin.provenance, stamp[:])
	pin_expect_inactive(t, f.local_pin.binding, binding[:])
	pin_expect_inactive(t, f.creation, creation[:])
	pin_expect_inactive(t, f.local_pin, pin[:])
	pin_expect_inactive(t, d, dir[:])
	pin_expect_inactive(t, f, file[:])
	pin_expect_bad_value(t, f, .Candidate_Image)
	f.creation = {}
	pin_expect_bad_value(t, f, .Candidate_Image)
	f.local_pin.provenance = HELD_METADATA_ABSENT
	pin_expect_bad_value(t, f)
	for &b in file[978:] do b = 0
	copy(file[592:], "\x01\x00\x00")
	pin_expect_vector(t, f, file[:], .Candidate_Image)
	pin_expect_bad_bytes(t, Held_Set_File, file[:], {592, 593, 978, 1398}, .Candidate_Image)
	pin_expect_bad_value(t, d, .Candidate_Image)
	pin_expect_bad_value(t, f, Approval_Pin_Row(255))

	// Witnessed absence is also legal with an original Creation_Pin.
	original, _, _, _, _, _, _, _, _ := pin_vectors()
	f.creation = original.creation
	f.creation.stamp = HELD_METADATA_ABSENT
	copy(file[978:], creation[:])
	copy(file[1366:], "\x01\x00\x00")
	pin_expect_vector(t, f, file[:])
	pin_expect_bad_value(t, f, .Candidate_Image)
}

@(test)
approval_pins_reject_invalid_native_fields_and_inconsistent_duplicates :: proc(t: ^testing.T) {
	f, _, stat, stamp, binding, creation, pin, _, file := pin_vectors()
	_, d, _, _, _, _, _, dir, _ := pin_vectors(true)
	pin_expect_bad_bytes(t, Held_File_Stamp, stat[:], {0, 16, 26, 34, 41, 50, 66, 82, 90})
	pin_expect_bad_bytes(t, Held_Metadata_Stamp, stamp[:], {0})
	pin_expect_bad_bytes(t, Held_Metadata_Binding, binding[:], {64, 80, 101, 350, 351})
	pin_expect_bad_bytes(t, Held_Metadata_Pin, creation[:], {352, 359, 380, 388})
	pin_expect_bad_bytes(t, Held_File_Pin, pin[:], {
		0, 16, 23, 32, 72, 80, 112, 116, 367, 493, 501, 592, 721, 977,
	})
	pin_expect_bad_bytes(t, Held_Set_Directory, dir[:], {16, 94, 466, 477, 486})
	pin_expect_bad_bytes(t, Held_Set_File, file[:], {588, 593, 625, 978, 1346, 1357, 1364, 1367})

	bad_stat := f.local_pin.stamp
	bad_stat.id.device = 1 << 32
	pin_expect_bad_value(t, bad_stat)
	bad_stat = f.local_pin.stamp
	bad_stat.modified.tv_nsec = -1
	pin_expect_bad_value(t, bad_stat)
	bad_stat = f.local_pin.stamp
	bad_stat.changed.tv_nsec = 1_000_000_000
	pin_expect_bad_value(t, bad_stat)
	bad_stat = f.local_pin.stamp
	bad_stat.mode = transmute(type_of(bad_stat.mode))u16(0o104600)
	pin_expect_bad_value(t, bad_stat)
	bad_stat = f.local_pin.stamp
	bad_stat.length = -1
	pin_expect_bad_value(t, bad_stat)
	bad_stat = f.local_pin.stamp
	bad_stat.links = 2
	pin_expect_bad_value(t, bad_stat)
	pin_expect_bad_value(t, Held_Metadata_Stamp{tag = 1, digest = Pin_Digest})
	pin_expect_bad_value(t, Held_Metadata_Stamp{tag = 2})

	for invalid in ([?]string{"", ".", "..", "/a", "a/", "a//b", "a\x00b"}) {
		b := f.local_pin.binding
		b.slot = {}
		copy(b.slot[:], invalid)
		pin_expect_bad_value(t, b)
	}
	b := f.local_pin.binding
	b.parent.device += 1
	pin_expect_bad_value(t, b)
	b = f.local_pin.binding
	b.run = {}
	pin_expect_bad_value(t, b)
	b = f.local_pin.binding
	b.attempt = {}
	pin_expect_bad_value(t, b)
	b = f.local_pin.binding
	b.request = {}
	pin_expect_bad_value(t, b)
	created := f.creation
	created.identity.id = created.binding.parent
	pin_expect_bad_value(t, created)
	created = f.creation
	created.identity.birth.tv_nsec = 1_000_000_000
	pin_expect_bad_value(t, created)

	bad := f.local_pin
	bad.stamp.id.inode += 1
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.parent.inode += 1
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.ticket = {1, Pin_Digest}
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.ticket_name[126] = 'x'
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.ticket_mode = .Required
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.content.length += 1
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.content.digest = {}
	pin_expect_bad_value(t, bad)
	bad = f.local_pin
	bad.content.length, bad.stamp.length = 1 << 61, 1 << 61
	pin_expect_bad_value(t, bad)

	bad_file := f
	bad_file.creation.identity.generation += 1
	pin_expect_bad_value(t, bad_file)
	bad_file = f
	bad_file.creation.identity.birth.tv_sec += 1
	pin_expect_bad_value(t, bad_file)
	bad_file = f
	bad_file.creation.binding.run[0] += 1
	pin_expect_bad_value(t, bad_file)
	bad_file = f
	bad_file.creation.stamp.digest[31] = 1
	pin_expect_bad_value(t, bad_file)
	d.creation.identity.birth.tv_nsec -= 1
	pin_expect_bad_value(t, d)
}

@(test)
approval_pins_preserve_full_capacity_text_and_independent_comparison :: proc(t: ^testing.T) {
	f, _, _, _, _, _, pin, _, _ := pin_vectors()
	full := f.local_pin
	for &b in full.leaf do b = 'x'
	full.binding.slot = full.leaf
	for &b in pin[112:367] do b = 'x'
	for &b in pin[721:976] do b = 'x'
	pin_expect_vector(t, full, pin[:])
	full.content.length, full.stamp.length = (1 << 61) - 1, (1 << 61) - 1
	copy(pin[32:], "\x1f\xff\xff\xff\xff\xff\xff\xff")
	copy(pin[520:], "\x1f\xff\xff\xff\xff\xff\xff\xff")
	pin_expect_vector(t, full, pin[:])

	// These edits are legal in isolation. The original owner supplies the
	// expectation and scope to the production comparison independently.
	scope := Held_Metadata_Scope{
		f.creation.binding.run, f.creation.binding.attempt, f.creation.binding.request,
		Pin_Root, Pin_Root, "file", .File,
	}
	expected := f.creation
	observation := Held_Metadata_Observation{
		binding = expected.binding, identity = expected.identity, stamp = expected.stamp,
		ticket = {mode = .No_Ticket},
	}
	ticket := Held_Metadata_Ticket{mode = .No_Ticket}
	testing.expect_value(t, held_metadata_compare(&observation, scope, Pin_Node, .Creation_Pin, &expected, ticket, {}), .None)
	_, _, _, _, _, bytes, _, _, _ := pin_vectors()
	for at in ([?]int{371, 379, 386, 390}) {
		bytes[at] ~= 1
		offered, err := approval_pin_decode(Held_Metadata_Pin, bytes[:])
		testing.expect_value(t, err, .None)
		testing.expect(t, offered != expected)
		pin_expect_vector(t, offered, bytes[:])
		actual := observation
		actual.identity, actual.stamp = offered.identity, offered.stamp
		want := dd.Error.Pin if at < 388 else .Metadata
		testing.expect_value(t, held_metadata_compare(&actual, scope, Pin_Node, .Creation_Pin, &expected, ticket, {}), want)
		testing.expect_value(t, held_metadata_compare(&observation, scope, Pin_Node, .Creation_Pin, &offered, ticket, {}), want)
		bytes[at] ~= 1
	}
}

@(test)
approval_pins_compose_at_nonzero_cursor_offsets :: proc(t: ^testing.T) {
	f, _, _, stamp, _, _, _, _, file := pin_vectors()
	buffer: [1434]u8
	buffer[0], buffer[1433] = 0xa5, 0x5a
	writer := Approval_Cursor{output = buffer[:], at = 1, limit = 1433}
	approval_pin_fields(&writer, f)
	approval_pin_fields(&writer, f.creation.stamp)
	testing.expect_value(t, writer.bad, false)
	testing.expect_value(t, writer.at, 1433)
	testing.expect_value(t, buffer[0], u8(0xa5))
	testing.expect_value(t, string(buffer[1:1400]), string(file[:]))
	testing.expect_value(t, string(buffer[1400:1433]), string(stamp[:]))
	testing.expect_value(t, buffer[1433], u8(0x5a))

	reader := Approval_Cursor{input = buffer[:], reading = true, at = 1, limit = 1433}
	testing.expect_value(t, approval_pin_fields(&reader, Held_Set_File{}), f)
	testing.expect_value(t, approval_pin_fields(&reader, Held_Metadata_Stamp{}), f.creation.stamp)
	testing.expect_value(t, reader.bad, false)
	testing.expect_value(t, reader.at, 1433)
	for limit in 1..<1400 {
		reader = {input = buffer[:], reading = true, at = 1, limit = limit}
		approval_pin_fields(&reader, Held_Set_File{})
		testing.expect_value(t, reader.bad, true)
		testing.expect(t, reader.at <= limit)
	}
}
