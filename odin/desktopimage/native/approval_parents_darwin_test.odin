#+test

#+build darwin
package imagenative

import "core:testing"
import dd "../../desktopdelivery"
import di ".."

@(private = "file")
Parents_Test_Root :: dd.Root_ID{0xf1234567, 0x9000000000000042}
@(private = "file")
Parents_Test_Root_Bytes :: "\x00\x00\x00\x00\xf1\x23\x45\x67\x90\x00\x00\x00\x00\x00\x00\x42"

@(private = "file")
parents_test_fixture :: proc(op: Engine_Operation) -> (
	grant: Engine_Grant, chain: Approval_Parent_Chain, wire: [2674]u8, width: int,
) {
	grant = {
		operation = op, namespace = .Release, caller = {0 = 9}, run = {0 = 0x11},
		nonce = {0x01, 0xab, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x20},
		attempt = {0x0a, 0xbc, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xef},
		request = {0 = 0x31}, policy = {0 = 0x41}, parent = Parents_Test_Root, deadline = 1,
	}
	subjects: [4]u8
	effects, actions, revisions: [4]u8
	switch op {
	case .Produce:
		grant.workspace, grant.metadata_owner = {51, 61}, {51, 62}
		grant.network = {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG}
		chain.count, width = 3, 2054
		subjects, effects, actions, revisions = {0, 1, 1, 0}, {8, 9, 35, 0}, {1, 2, 3, 0}, {1, 2, 3, 0}
	case .Verify:
		grant.manifest = {0 = 0x51}
		chain.count, width = 2, 1435
		subjects, effects, actions, revisions = {1, 1, 0, 0}, {42, 45, 0, 0}, {2, 3, 0, 0}, {1, 4, 0, 0}
	case .Handoff:
		grant.manifest, grant.review = {0 = 0x51}, {0 = 0x61}
		grant.destination = {grant.parent, "Reviewed Noko release"}
		chain.count, width = 4, 2673
		subjects, effects, actions, revisions = {2, 1, 1, 2}, {49, 50, 53, 57}, {4, 2, 3, 5}, {1, 2, 3, 5}
	case .Invalid:
		return
	}

	// Independent wire oracle. These literal offsets come from the grammar,
	// without calling a production cursor, name formatter or pin codec.
	names := [3]string{
		"candidate-0abc00000000000000000000000000ef",
		"work-01ab0000000000000000000000000020",
		"copy-0abc00000000000000000000000000ef",
	}
	stats: [6]Held_File_Stamp
	stat_wire: [6][98]u8
	for links, i in ([6]u8{2, 3, 4, 3, 2, 3}) {
		stats[i] = {
			id = grant.parent, mode = transmute(type_of((Held_File_Stamp{}).mode))u16(0o040700),
			uid = 0xf1020304, gid = 0x05060708,
			length = type_of((Held_File_Stamp{}).length)(0x101 + i), links = type_of((Held_File_Stamp{}).links)(links),
			modified = {-1, 7}, changed = {-2, 128 - i64(i)}, created = {-3, 999_999_999},
			generation = 0xa1b2c3d4,
		}
		copy(stat_wire[i][0:], Parents_Test_Root_Bytes)
		copy(stat_wire[i][16:], "\x41\xc0\xf1\x02\x03\x04\x05\x06\x07\x08")
		stat_wire[i][32], stat_wire[i][33], stat_wire[i][41] = 1, 1 + u8(i), links
		copy(stat_wire[i][42:], "\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x07")
		copy(stat_wire[i][58:], "\xff\xff\xff\xff\xff\xff\xff\xfe")
		stat_wire[i][73] = 128 - u8(i)
		copy(stat_wire[i][74:], "\xff\xff\xff\xff\xff\xff\xff\xfd\x00\x00\x00\x00\x3b\x9a\xc9\xff")
		copy(stat_wire[i][94:], "\xa1\xb2\xc3\xd4")
	}

	chain.initial = stats[0]
	copy(wire[:], stat_wire[0][:])
	wire[98] = chain.count
	before := u8(0)
	for revision, i in revisions[:chain.count] {
		subject := subjects[i]
		pin := Held_Metadata_Pin{
			binding = {run = grant.run, attempt = grant.attempt, request = grant.request,
				root = grant.parent, parent = grant.parent, kind = .Directory},
			identity = {{0xf1234567, 0x8000000000000050 + u64(subject)}, 0, {-4, 1}},
			stamp = HELD_METADATA_ABSENT,
		}
		if subject == 1 {
			pin.identity.generation = 0xfefdfcfb
			pin.stamp = {tag = 2, digest = {0 = 0x73, 31 = 0x74}}
		}
		copy(pin.binding.slot[:], names[subject])
		chain.deltas[i] = {di.Effect(effects[i]), Approval_Parent_Action(actions[i]), pin, stats[before], stats[revision]}

		at := 99 + 619 * i
		wire[at], wire[at+1] = effects[i], actions[i]
		p := wire[at+2:at+423]
		p[0], p[16], p[17], p[31], p[32] = 0x11, 0x0a, 0xbc, 0xef, 0x31
		copy(p[64:], Parents_Test_Root_Bytes)
		copy(p[80:], Parents_Test_Root_Bytes)
		copy(p[96:], names[subject])
		p[351] = 2
		copy(p[352:], "\x00\x00\x00\x00\xf1\x23\x45\x67\x80\x00\x00\x00\x00\x00\x00")
		p[367] = 0x50 + subject
		copy(p[372:], "\xff\xff\xff\xff\xff\xff\xff\xfc\x00\x00\x00\x00\x00\x00\x00\x01")
		p[388] = 1
		if subject == 1 {
			copy(p[368:], "\xfe\xfd\xfc\xfb")
			p[388], p[389], p[420] = 2, 0x73, 0x74
		}
		copy(wire[at+423:], stat_wire[before][:])
		copy(wire[at+521:], stat_wire[revision][:])
		before = revision
	}
	chain.final = stats[before]
	copy(wire[width-98:], stat_wire[before][:])
	return
}

@(private = "file")
parents_test_decode_error :: proc(t: ^testing.T, bytes: []u8, grant: Engine_Grant, want: dd.Error) {
	got, err := approval_parents_decode(bytes, grant)
	testing.expect_value(t, err, want)
	testing.expect_value(t, got, Approval_Parent_Chain{})
}

@(private = "file")
parents_test_encode_error :: proc(t: ^testing.T, chain: Approval_Parent_Chain, grant: Engine_Grant, want: dd.Error, size := 2674) {
	buffer, original: [2674]u8
	for &b in original do b = 0xa5
	buffer = original
	n, err := approval_parents_encode(buffer[:size], chain, grant)
	testing.expect_value(t, err, want)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, string(buffer[:]), string(original[:]))
	if want == .Record {
		n, err = approval_parents_encode(nil, chain, grant)
		testing.expect_value(t, err, want)
		testing.expect_value(t, n, 0)
	}
}

@(test)
approval_parents_exact_wire :: proc(t: ^testing.T) {
	for op in ([3]Engine_Operation{.Produce, .Verify, .Handoff}) {
		g, chain, wire, width := parents_test_fixture(op)
		testing.expect_value(t, approval_parents_width(op), width)
		n, err := approval_parents_encode(nil, chain, g)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, n, width)

		buffer: [2674]u8
		buffer[width] = 0xa5
		n, err = approval_parents_encode(buffer[:], chain, g)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, n, width)
		testing.expect_value(t, string(buffer[:width]), string(wire[:width]))
		testing.expect_value(t, buffer[width], u8(0xa5))
		value, decode_err := approval_parents_decode(wire[:width], g)
		testing.expect_value(t, decode_err, .None)
		wire = {} // The decoded value owns its fixed fields.
		testing.expect_value(t, value, chain)
		n, err = approval_parents_encode(wire[:width], value, g)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, n, width)
		testing.expect_value(t, string(wire[:width]), string(buffer[:width]))
	}
}

@(test)
approval_parents_exact_lengths :: proc(t: ^testing.T) {
	for op in ([3]Engine_Operation{.Produce, .Verify, .Handoff}) {
		g, chain, wire, width := parents_test_fixture(op)
		for size in 0..<width {
			parents_test_decode_error(t, wire[:size], g, .Record)
			parents_test_encode_error(t, chain, g, .Bounds, size)
			reader := Approval_Cursor{input = wire[:size], reading = true, limit = size}
			value := approval_parents_fields(&reader, {}, g)
			testing.expect_value(t, reader.bad, true)
			testing.expect_value(t, value, Approval_Parent_Chain{})
		}
		parents_test_decode_error(t, wire[:width+1], g, .Bounds)
		for i in 0..<256 {
			count := u8(i)
			if count == chain.count do continue
			wire[98] = count
			parents_test_decode_error(t, wire[:width], g, .Record)
			bad := chain
			bad.count = count
			parents_test_encode_error(t, bad, g, .Record)
		}
		for i in chain.count..<4 {
			bad := chain
			bad.deltas[i].after.created.tv_nsec = 1
			parents_test_encode_error(t, bad, g, .Record)
		}
	}
}

@(test)
approval_parents_reject_malformed_rows :: proc(t: ^testing.T) {
	for op in ([3]Engine_Operation{.Produce, .Verify, .Handoff}) {
		g, chain, wire, width := parents_test_fixture(op)
		for i in 0..<int(chain.count) {
			at := 99 + 619 * i
			// Effect, action, scope (run, attempt, request, root and parent),
			// name (including its tail), kind, device, birth range and stamp.
			for offset in ([13]int{0, 1, 2, 18, 34, 81, 97, 98, 160, 353, 357, 382, 390}) {
				bad := wire
				bad[at+offset] ~= 0x80
				parents_test_decode_error(t, bad[:width], g, .Record)
			}
			// Full stat comparisons include fields outside mutation allowances.
			for offset in ([9]int{16, 18, 22, 41, 50, 66, 89, 90, 97}) {
				bad := wire
				bad[at+521+offset] ~= 1
				parents_test_decode_error(t, bad[:width], g, .Record)
			}
			bad := chain
			bad.deltas[i].action = .Invalid
			parents_test_encode_error(t, bad, g, .Record)
			bad = chain
			bad.deltas[i].before.changed.tv_nsec += 1
			parents_test_encode_error(t, bad, g, .Record)
		}
		bad := wire
		bad[width-98+73] ~= 1
		parents_test_decode_error(t, bad[:width], g, .Record)
		bad = wire
		copy(bad[99:718], wire[718:1337])
		copy(bad[718:1337], wire[99:718])
		parents_test_decode_error(t, bad[:width], g, .Record)
		changed := chain
		changed.deltas[0], changed.deltas[1] = chain.deltas[1], chain.deltas[0]
		parents_test_encode_error(t, changed, g, .Record)
	}
}

@(test)
approval_parents_reject_context_and_subject_substitution :: proc(t: ^testing.T) {
	g, chain, wire, width := parents_test_fixture(.Handoff)
	grants := [9]Engine_Grant{g, g, g, g, g, g, g, g, g}
	grants[0].run[0] += 1
	grants[1].attempt[0] += 1
	grants[2].nonce[0] += 1
	grants[3].request[0] += 1
	grants[4].parent.inode += 1
	grants[4].destination.parent = grants[4].parent
	grants[5].destination.parent.inode += 1
	grants[6].destination.leaf = "cOPY-other"
	grants[7].destination.leaf = "../escape"
	grants[8].operation = .Invalid
	for wrong in grants {
		parents_test_encode_error(t, chain, wrong, .Record)
		parents_test_decode_error(t, wire[:width], wrong, .Record)
	}
	leaf: [256]u8
	for &b in leaf do b = 'x'
	g.destination.leaf = string(leaf[:255])
	value, err := approval_parents_decode(wire[:width], g)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, value, chain)
	g.destination.leaf = string(leaf[:])
	parents_test_decode_error(t, wire[:width], g, .Record)
	g.destination.leaf = "Reviewed Noko release"

	// Keep each pin individually canonical. Change one member of a pair.
	for row in ([2]int{2, 3}) {
		for offset in ([4]int{367, 371, 387, 388}) {
			bad := wire
			at := 99 + 619 * row + 2 + offset
			if offset == 388 {
				tag := bad[at]
				bad[at], bad[at+1], bad[at+32] = 3-tag, 0, 0
				if tag == 1 do bad[at+1] = 7
			} else {
				bad[at] ~= 1
			}
			parents_test_decode_error(t, bad[:width], g, .Record)
		}
		bad := chain
		bad.deltas[row].subject.identity.birth.tv_nsec += 1
		parents_test_encode_error(t, bad, g, .Record)
	}
	// Preserve work-pair equality while making it alias the still-live copy.
	bad := chain
	bad.deltas[1].subject.identity.id = bad.deltas[0].subject.identity.id
	bad.deltas[2].subject = bad.deltas[1].subject
	parents_test_encode_error(t, bad, g, .Record)
	duplicate := wire
	for row in ([2]int{1, 2}) do duplicate[99 + 619 * row + 2 + 367] = 0x52
	parents_test_decode_error(t, duplicate[:width], g, .Record)
}

@(test)
approval_parents_reject_impossible_stat_deltas :: proc(t: ^testing.T) {
	g, chain, wire, width := parents_test_fixture(.Verify)
	// Keep all adjoining stats equal across boundaries. Only the link
	// arithmetic is impossible for the supplied create/remove pair.
	bad := chain
	bad.initial.links, bad.deltas[0].before.links = 65535, 65535
	bad.deltas[0].after.links, bad.deltas[1].before.links = 1, 1
	bad.deltas[1].after.links, bad.final.links = 65535, 65535
	parents_test_encode_error(t, bad, g, .Record)
	for at in ([4]int{0, 522, 1239, 1337}) do copy(wire[at+40:], "\xff\xff")
	for at in ([2]int{620, 1141}) do wire[at+41] = 1
	parents_test_decode_error(t, wire[:width], g, .Record)

	g, chain, wire, width = parents_test_fixture(.Handoff)
	bad = chain
	bad.final.links += 1
	bad.deltas[3].after = bad.final
	parents_test_encode_error(t, bad, g, .Record)
	wire[99+3*619+521+41], wire[width-98+41] = 4, 4
	parents_test_decode_error(t, wire[:width], g, .Record)

	// A metadata change cannot be hidden by adjusting every later stat.
	bad = chain
	bad.deltas[0].after.uid += 1
	for &d in bad.deltas[1:] {
		d.before.uid += 1
		d.after.uid += 1
	}
	bad.final.uid += 1
	parents_test_encode_error(t, bad, g, .Record)
}

@(test)
approval_parents_composite_cursor :: proc(t: ^testing.T) {
	g, chain, wire, width := parents_test_fixture(.Verify)
	buffer: [1437]u8
	writer := Approval_Cursor{output = buffer[:], limit = len(buffer)}
	approval_literal(&writer, "P")
	approval_parents_fields(&writer, chain, g)
	testing.expect_value(t, writer.at, 1436)
	approval_literal(&writer, "S")
	testing.expect_value(t, writer.bad, false)
	testing.expect_value(t, string(buffer[1:1436]), string(wire[:width]))

	reader := Approval_Cursor{input = buffer[:], reading = true, limit = len(buffer)}
	approval_literal(&reader, "P")
	value := approval_parents_fields(&reader, {}, g)
	testing.expect_value(t, value, chain)
	testing.expect_value(t, reader.at, 1436)
	approval_literal(&reader, "S")
	testing.expect_value(t, reader.at, len(buffer))
	testing.expect_value(t, reader.bad, false)

	comparer := Approval_Cursor{input = buffer[:], comparing = true, at = 1, limit = len(buffer)}
	approval_parents_fields(&comparer, value, g)
	testing.expect_value(t, comparer.at, 1436)
	testing.expect_value(t, comparer.bad, false)
	buffer[1435] ~= 1
	comparer.at = 1
	approval_parents_fields(&comparer, value, g)
	testing.expect_value(t, comparer.bad, true)
}
