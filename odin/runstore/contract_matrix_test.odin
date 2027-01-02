#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"

// Adversarial matrix of the four supported (contract, mode, monitored) rows,
// see docs/migration/noko-reconcile-window-contracts.md. Every refusal is paired
// with a passing control built by the same production codecs.

@(private="file")
Row :: struct {
	name: string,
	contract: Contract,
	mode: Image_Mode,
	monitored: bool,
	magic, frame_tag, seal_tag: string,
	header_version, frame_version: u64,
}

@(private="file", rodata)
ROWS := [4]Row{
	{"normal", .V1, .Normal, false, "NOKORUN1", "NOKOREC1", "NOKOEND1", 1, 1},
	{"monitored", .V1, .Normal, true, "NOKORUN1", "NOKOREC1", "NOKOEND1", 2, 1},
	{"window", .V1, .Window, false, "NOKORUN1", "NOKOREC1", "NOKOEND1", 3, 3},
	{"reconcile", .V2, .Normal, false, "NOKORUN2", "NOKOREC2", "NOKOEND2", 2, 2},
}

@(private="file")
matrix_header :: proc(row: Row) -> rs.Header {
	h := v2_header()
	h.monitored = row.monitored
	if row.monitored {h.stall_ms = 1000}
	return h
}

@(private="file")
matrix_header_bytes :: proc(h: rs.Header, row: Row) -> (out: [HEADER_BYTES]u8, ok: bool) {
	if row.mode == .Window {return encode_window_header(h)}
	return encode_header(h, row.contract)
}

@(private="file")
Frame_Format :: struct {contract: Contract, version: u64}

// A complete image with a consistent chain and seal. Each frame format and the
// seal contract are chosen by the caller, so only the chosen field is wrong.
@(private="file")
matrix_image :: proc(t: ^testing.T, h: rs.Header, row: Row, records: []rs.Record, formats: []Frame_Format, seal_contract: Contract) -> []u8 {
	header, ok := matrix_header_bytes(h, row)
	testing.expectf(t, ok, "%s header", row.name)
	data := make([]u8, HEADER_BYTES+len(records)*FRAME_BYTES+SEAL_BYTES)
	copy(data, header[:])
	digest: Digest
	copy(digest[:], header[112:144])
	for rec, i in records {
		body := write_record_body(rec)
		frame, next, framed := encode_frame_wire(body[:], digest, frame_magic(formats[i].contract), formats[i].version)
		testing.expect(t, framed)
		copy(data[HEADER_BYTES+i*FRAME_BYTES:], frame[:])
		digest = next
	}
	seal, sealed := encode_seal(u64(len(records))+1, digest, seal_contract)
	testing.expect(t, sealed)
	copy(data[len(data)-SEAL_BYTES:], seal[:])
	return data
}

@(private="file")
matrix_accepts :: proc(data: []u8) -> (Summary, bool) {
	_, summary, ok := validate_image_envelope(data, 0, {})
	return summary, ok
}

@(test)
matrix_only_four_rows_are_supported :: proc(t: ^testing.T) {
	supported := 0
	for raw_contract in u8(0)..<4 {
		for raw_mode in u8(0)..<4 {
			for monitored in ([2]bool{false, true}) {
				contract, mode := Contract(raw_contract), Image_Mode(raw_mode)
				listed := false
				for row in ROWS {
					if row.contract == contract && row.mode == mode && row.monitored == monitored {listed = true}
				}
				got := format_valid(contract, mode, monitored)
				testing.expectf(t, got == listed, "contract=%d mode=%d monitored=%v", raw_contract, raw_mode, monitored)
				if got {supported += 1}
			}
		}
	}
	testing.expect_value(t, supported, 4)

	raw: u8 = 7
	unknown := Contract(raw)
	h := v2_header()
	_, ok := encode_header(h, unknown)
	testing.expect(t, !ok)
	_, ok = encode_seal(1, {}, unknown)
	testing.expect(t, !ok)
	seal, _ := encode_seal(1, {})
	size, _ := image_size(1)
	_, _, ok = decode_seal(seal[:], size, unknown)
	testing.expect(t, !ok)
	_, _, ok = decode_seal(seal[:], size)
	testing.expect(t, ok)
	body: [1042]u8
	_, _, ok = encode_frame_envelope(body[:], {}, unknown)
	testing.expect(t, !ok)
	frame, _, framed := encode_frame_envelope(body[:], {})
	testing.expect(t, framed)
	_, ok = verify_frame_envelope(frame[:], {}, unknown)
	testing.expect(t, !ok)
	_, ok = verify_frame_envelope(frame[:], {})
	testing.expect(t, ok)
	_, ok = read_record_body(body[:], unknown)
	testing.expect(t, !ok)
	_, ok = read_record_body(body[:])
	testing.expect(t, ok)
}

@(test)
matrix_tags_ten_to_twelve_follow_the_row_contract :: proc(t: ^testing.T) {
	for row in ROWS {
		body: [1042]u8
		_, control := read_record_body(body[:], row.contract)
		testing.expectf(t, control, "%s control", row.name)
		for tag in u8(10)..=12 {
			body[96] = tag
			// Reconcile and Loss are version two. Replace_Reserve is version one.
			want := tag == 12 if row.contract == .V1 else tag != 12
			got, ok := read_record_body(body[:], row.contract)
			testing.expectf(t, ok == want, "%s tag %d", row.name, tag)
			if ok {testing.expect_value(t, u8(got.event.op), tag)}
		}
	}
}

@(test)
matrix_header_magic_and_version_pairs_are_exact :: proc(t: ^testing.T) {
	h := v2_header()
	h.stall_ms = 1000
	for magic in ([2]string{"NOKORUN1", "NOKORUN2"}) {
		for version in u64(0)..<5 {
			bytes, encoded := encode_header_wire(h, magic, version)
			if !testing.expect(t, encoded) {continue}
			index := -1
			for row, i in ROWS {
				if row.magic == magic && row.header_version == version {index = i}
			}
			got, contract, mode, ok := decode_header_row(bytes[:])
			testing.expectf(t, ok == (index >= 0), "%s/%d row", magic, version)
			if ok && index >= 0 {
				row := ROWS[index]
				testing.expect(t, contract == row.contract && mode == row.mode && got.monitored == row.monitored)
			}
			// The strict decoders never widen.
			_, strict := decode_header(bytes[:])
			testing.expectf(t, strict == (magic == "NOKORUN1" && (version == 1 || version == 2)), "%s/%d strict", magic, version)
			_, _, any_ok := decode_header_any(bytes[:])
			testing.expectf(t, any_ok == (index >= 0 && ROWS[index].mode == .Normal), "%s/%d any", magic, version)
			_, _, image_ok := decode_image_header(bytes[:])
			testing.expectf(t, image_ok == (index >= 0 && ROWS[index].contract == .V1), "%s/%d image", magic, version)
		}
	}
}

@(test)
matrix_images_reject_foreign_frames_seals_and_damage :: proc(t: ^testing.T) {
	plan, code := fc.plan_compile(transmute([]u8)string(V2_SINGLE), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	normal, ok := v2_records(t, plan, v2_header())
	if !ok {return}

	universe := [5]Frame_Format{{.V1, 1}, {.V1, 2}, {.V1, 3}, {.V2, 1}, {.V2, 2}}
	for row in ROWS {
		h := matrix_header(row)
		records := [2]rs.Record{normal[0], normal[1]}
		if row.mode == .Window {
			records[0] = win_route(h, 2, 2, 2)
			records[1] = win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 0, 3))
		}
		own := Frame_Format{row.contract, row.frame_version}
		formats := [2]Frame_Format{own, own}

		good := matrix_image(t, h, row, records[:], formats[:], row.contract)
		defer delete(good)
		summary, accepted := matrix_accepts(good)
		testing.expectf(t, accepted && summary.contract == row.contract && summary.mode == row.mode && summary.revision == 3, "%s control", row.name)
		testing.expect(t, string(good[:8]) == row.magic && u64(get_le(good[8:10])) == row.header_version)
		testing.expect(t, string(good[HEADER_BYTES:HEADER_BYTES+8]) == row.frame_tag && u64(get_le(good[HEADER_BYTES+8:HEADER_BYTES+10])) == row.frame_version)
		testing.expect(t, string(good[len(good)-SEAL_BYTES:len(good)-SEAL_BYTES+8]) == row.seal_tag)

		for alien in universe {
			if alien == own {continue}
			for at in 0..<2 {
				mixed := formats
				mixed[at] = alien
				data := matrix_image(t, h, row, records[:], mixed[:], row.contract)
				_, seen := matrix_accepts(data)
				testing.expectf(t, !seen, "%s frame %d as %v", row.name, at, alien)
				delete(data)
			}
		}

		other := Contract.V1 if row.contract == .V2 else Contract.V2
		data := matrix_image(t, h, row, records[:], formats[:], other)
		_, seen := matrix_accepts(data)
		testing.expectf(t, !seen, "%s wrong seal", row.name)
		delete(data)

		// Header digest, a later frame digest and the seal digest.
		for offset in ([3]int{112, HEADER_BYTES+FRAME_BYTES+1056, len(good)-1}) {
			good[offset] ~= 1
			_, seen = matrix_accepts(good)
			testing.expectf(t, !seen, "%s damaged byte %d", row.name, offset)
			good[offset] ~= 1
		}
		_, seen = matrix_accepts(good)
		testing.expectf(t, seen, "%s restored", row.name)
	}
}

@(private="file")
matrix_start :: proc(t: ^testing.T, r: ^V2_Rig, row: Row) -> bool {
	if !v2_hold_root(t, r, "mtx", context.allocator) {return false}
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return false}
	r.plan = plan
	r.h = matrix_header(row)
	if row.mode == .Window {r.h.limit = 32}
	r.binding = Binding{plan = plan, identity = r.h.identity, mode = row.mode, contract = row.contract}
	work, ready := fixture_workspaces(rs.Workspace, 2)
	if !testing.expect(t, ready) {return false}
	r.a, r.b = work[0], work[1]
	created, stamp := create(&r.owner, r.token, r.h, r.binding, r.a)
	if !testing.expectf(t, created.status.reason == .None, "%s create", row.name) {return false}
	r.head, r.scratch, r.stamp = r.a, r.b, stamp
	return true
}

@(private="file")
matrix_journal :: proc(t: ^testing.T, root: posix.FD, buf: []u8) -> int {
	fd := posix.openat(root, "0000000000000007/journal", {})
	if !testing.expect(t, fd >= 0) {return 0}
	defer posix.close(fd)
	n := int(posix.read(fd, raw_data(buf), uint(len(buf))))
	testing.expect(t, n > 0 && n < len(buf))
	return max(n, 0)
}

@(private="file")
matrix_unchanged :: proc(t: ^testing.T, root: posix.FD, before: []u8, what: string) {
	buf: [8192]u8
	n := matrix_journal(t, root, buf[:])
	testing.expectf(t, string(buf[:n]) == string(before), "%s changed the journal", what)
}

@(test)
matrix_unsupported_bindings_reserve_nothing :: proc(t: ^testing.T) {
	Case :: struct {name: string, contract: Contract, mode: Image_Mode, monitored: bool}
	cases := [?]Case{
		{"window under version two", .V2, .Window, false},
		{"monitored window", .V1, .Window, true},
		{"monitored version two", .V2, .Normal, true},
	}
	plan, code := fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	for c in cases {
		r: V2_Rig
		defer v2_finish(&r)
		if !v2_hold_root(t, &r, "mtu", context.allocator) {continue}
		work, ready := fixture_workspaces(rs.Workspace, 1)
		if !testing.expect(t, ready) {continue}
		r.a = work[0]
		h := v2_header()
		h.monitored = c.monitored
		if c.monitored {h.stall_ms = 1000}
		binding := Binding{plan = plan, identity = h.identity, mode = c.mode, contract = c.contract}
		created, stamp := create(&r.owner, r.token, h, binding, r.a)
		testing.expectf(t, created.status.reason == .Invalid && created.status.phase == .Validate && stamp == (Stamp{}), "%s", c.name)
		dir := posix.openat(r.root, "0000000000000007", {})
		testing.expectf(t, dir < 0, "%s reserved the run", c.name)
		if dir >= 0 {posix.close(dir)}
		// Control: the same store accepts a supported binding afterwards.
		control, _ := create(&r.owner, r.token, h, Binding{plan = plan, identity = h.identity}, r.a)
		testing.expectf(t, control.status.reason == .None, "%s control", c.name)
	}
}

@(test)
matrix_rows_round_trip_and_refuse_wrong_bindings :: proc(t: ^testing.T) {
	for row in ROWS {
		r: V2_Rig
		defer v2_finish(&r)
		if !matrix_start(t, &r, row) {continue}
		probe := Window_Probe{}
		reserve := rs.Command{event = {op = .Reserve}}
		record: rs.Record
		if row.mode == .Window {
			record = win_route(r.h, 2, 2, 2)
		} else {
			d := rs.prepare(r.head, r.plan, r.h.identity, 1, {now_ms = 1}, reserve, r.scratch)
			if !testing.expectf(t, d.status == .Prepared, "%s prepare", row.name) {continue}
			record = d.record
		}
		initial: [8192]u8
		n := matrix_journal(t, r.root, initial[:])

		// Each wrong binding is refused before anything is published.
		wrong_contract := r.binding
		wrong_contract.contract = .V1 if row.contract == .V2 else .V2
		wrong_mode := r.binding
		wrong_mode.mode = .Normal if row.mode == .Window else .Window
		for binding, i in ([2]Binding{wrong_contract, wrong_mode}) {
			supported := format_valid(binding.contract, binding.mode, r.h.monitored)
			want := Reason.Identity_Mismatch if supported else Reason.Invalid
			// The plain entry has no window validator, so a window binding is
			// invalid there and a window journal refuses a normal binding.
			if i == 1 && row.mode == .Normal {want = .Invalid}
			if i == 1 && row.mode == .Window {want = .Identity_Mismatch}
			result, next := append(&r.owner, r.token, r.stamp, r.head, binding, {now_ms = 1}, reserve, record, nil, nil, r.scratch)
			testing.expectf(t, result.status.reason == want && result.status.phase == .Validate && next == (Stamp{}), "%s binding %d got %v", row.name, i, result.status.reason)
			matrix_unchanged(t, r.root, initial[:n], row.name)
		}

		next: Stamp
		if row.mode == .Window {
			result, successor := window_append(&r.owner, r.token, r.stamp, r.head, r.binding, {op = .Complete, outcome = .Success}, record, window_probe_validate, &probe, r.scratch)
			if !testing.expectf(t, result.status.reason == .None, "%s append", row.name) {continue}
			next = successor
		} else {
			result, successor := append(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 1}, reserve, record, nil, nil, r.scratch)
			if !testing.expectf(t, result.status.reason == .None, "%s append", row.name) {continue}
			next = successor
		}
		r.stamp = next
		r.head, r.scratch = r.scratch, r.head

		bytes: [8192]u8
		n = matrix_journal(t, r.root, bytes[:])
		testing.expect(t, n == HEADER_BYTES+FRAME_BYTES+SEAL_BYTES)
		testing.expect(t, string(bytes[:8]) == row.magic && u64(get_le(bytes[8:10])) == row.header_version)
		testing.expect(t, string(bytes[HEADER_BYTES:HEADER_BYTES+8]) == row.frame_tag && u64(get_le(bytes[HEADER_BYTES+8:HEADER_BYTES+10])) == row.frame_version)

		if row.mode == .Window {
			// A second route would change the pin of the selected prefix.
			changed, refused := window_append(&r.owner, r.token, r.stamp, r.head, r.binding, {op = .Complete, outcome = .Success}, win_route(r.h, 3, 9, 2), window_probe_validate, &probe, r.scratch)
			testing.expect(t, changed.status.reason == .Invalid && refused == (Stamp{}))
			matrix_unchanged(t, r.root, bytes[:n], "changed pin")
		}

		// Reopen with a new epoch. The old token has no authority.
		old_token := r.token
		testing.expect(t, close(&r.owner, r.token).reason == .None)
		r.owner = {}
		token, acquired := acquire(&r.owner, i32(r.root), r.meta.device, r.meta.inode)
		if !testing.expect(t, acquired.reason == .None && token != 0 && token != old_token) {continue}
		r.token = token
		_, _, status := rebuild(&r.owner, old_token, r.h, r.binding, 0, {}, nil, nil, r.a, r.b)
		testing.expect_value(t, status.reason, Reason.Ownership_Lost)

		if row.mode == .Window {
			_, _, status = window_rebuild(&r.owner, r.token, r.h, wrong_contract, 0, {}, nil, nil, r.a, r.b, window_probe_fold, &probe)
			testing.expect(t, status.reason == .Invalid && status.phase == .Read)
			_, _, status = rebuild(&r.owner, r.token, r.h, wrong_mode, 0, {}, nil, nil, r.a, r.b)
			testing.expect(t, status.reason == .Identity_Mismatch && status.phase == .Validate)
		} else {
			_, _, status = rebuild(&r.owner, r.token, r.h, wrong_contract, 0, {}, nil, nil, r.a, r.b)
			want := Reason.Identity_Mismatch if format_valid(wrong_contract.contract, wrong_contract.mode, r.h.monitored) else Reason.Invalid
			testing.expectf(t, status.reason == want, "%s contract rebuild got %v", row.name, status.reason)
			_, _, status = window_rebuild(&r.owner, r.token, r.h, wrong_mode, 0, {}, nil, nil, r.a, r.b, window_probe_fold, &probe)
			testing.expectf(t, status.reason != .None, "%s window fold over a normal image", row.name)
		}
		matrix_unchanged(t, r.root, bytes[:n], "reopen")

		// Control: the exact binding reopens the exact head.
		head: ^rs.Workspace
		stamp: Stamp
		if row.mode == .Window {
			head, stamp, status = window_rebuild(&r.owner, r.token, r.h, r.binding, 0, {}, nil, nil, r.a, r.b, window_probe_fold, &probe)
		} else {
			head, stamp, status = rebuild(&r.owner, r.token, r.h, r.binding, 0, {}, nil, nil, r.a, r.b)
		}
		testing.expectf(t, status.reason == .None && head != nil && stamp.revision == 2 && stamp.digest == next.digest, "%s control reopen got %v", row.name, status.reason)
		summary, inspected := inspect(&r.owner, r.token, r.h.identity, 0, {})
		testing.expect(t, inspected.reason == .None && summary.contract == row.contract && summary.mode == row.mode && summary.revision == 2)
	}
}
