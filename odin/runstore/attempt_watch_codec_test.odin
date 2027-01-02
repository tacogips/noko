#+test
package runstore

import "core:testing"
import "core:sys/posix"
import rs "../runstate"

@(test)
attempt_watch_header_and_evidence_formats :: proc(t: ^testing.T) {
	modes := [?]rs.Watch_Mode{.Normal, .Window}
	for mode in modes {
		h := rs.Header{
			identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
			limit = 12, start_ms = 1000, deadline_ms = 10000, stall_ms = 2000,
			monitored = true, watch = mode,
		}
		bytes, made := encode_watch_header(h)
		testing.expect(t, made)
		read, ok := decode_watch_header(bytes[:])
		testing.expect(t, ok && read == h)
		_, _, ok = decode_image_header(bytes[:])
		testing.expect(t, !ok)
		_, ok = encode_header(h)
		testing.expect(t, !ok)
		_, ok = encode_window_header(h)
		testing.expect(t, !ok)
		_, ok = decode_watch_header(bytes[:len(bytes)-1])
		testing.expect(t, !ok)
		h.stall_ms = h.deadline_ms
		_, ok = encode_watch_header(h)
		testing.expect(t, !ok)

		prior := Digest{0 = 1}
		evidence := Digest{0 = 2}
		key := rs.Key{identity = read.identity, ticket = {run_id = read.identity.run_id, serial = 1}, attempt = 1}
		r := rs.Record{identity = read.identity, expected = 3, revision = 4, event = {op = .Watch_Meta, key = key}}
		frame, digest, built := encode_watch_frame(r, evidence, prior, mode)
		testing.expect(t, built)
		d, e, verified := verify_watch_frame(frame[:], prior, mode)
		testing.expect(t, verified && d == digest && e == evidence)
		pin := Window_Pin{window = mode == .Window}
		_, _, record, accepted := scan_watch_frame(frame[:], prior, read, r.revision, &pin)
		testing.expect(t, accepted && record == r)
		_, legacy_body := read_record_body(frame[14:WATCH_EVIDENCE_AT])
		testing.expect(t, !legacy_body)
		other := .Window if mode == .Normal else rs.Watch_Mode.Normal
		_, _, verified = verify_watch_frame(frame[:], prior, other)
		testing.expect(t, !verified)
		_, _, verified = verify_watch_frame(frame[:], {}, mode)
		testing.expect(t, !verified)
		_, _, verified = verify_watch_frame(frame[:len(frame)-1], prior, mode)
		testing.expect(t, !verified)
		_, ok = verify_frame_envelope(frame[:], prior)
		testing.expect(t, !ok)
		frame[WATCH_EVIDENCE_AT] ~= 1
		_, _, verified = verify_watch_frame(frame[:], prior, mode)
		testing.expect(t, !verified)
	}
	last, ok := watch_image_size(rs.MAX_REVISION)
	testing.expect(t, ok && last > MAX_IMAGE_BYTES)
	seal, sealed := encode_seal(rs.MAX_REVISION, {0 = 5})
	revision, digest, verified := decode_watch_seal(seal[:], last)
	testing.expect(t, sealed && verified && revision == rs.MAX_REVISION && digest == (Digest{0 = 5}))
	_, _, verified = decode_watch_seal(seal[:], last + 1)
	testing.expect(t, !verified)
	_, _, verified = decode_seal(seal[:], last)
	testing.expect(t, !verified)
	_, ok = watch_image_size(rs.MAX_REVISION + 1)
	testing.expect(t, !ok)
}

@(test)
attempt_watch_delta_rejects_wrong_prefix_and_record :: proc(t: ^testing.T) {
	id := rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
	key := rs.Key{identity = id, ticket = {run_id = id.run_id, serial = 1}, attempt = 1}
	r := rs.Record{identity = id, expected = 3, revision = 4, now_ms = 1200, event = {op = .Watch_Meta, key = key}}
	delta := Watch_Delta{revision = r.revision, sample_ms = r.now_ms,
	                     previous = {0 = 3}, expected_head = {0 = 4}, count = 1}
	delta.changes[0] = {key = key, epoch = 1, sequence = 2, engine_before = 3, engine_after = 4,
	                   before = {1, {0 = 5}}, after = {1, {0 = 6}}, input = {1, {0 = 7}}}
	bytes, commitment, made := encode_watch_delta(delta, r)
	if !testing.expect(t, made) {return}
	read, ok := decode_watch_delta(bytes[:], commitment, delta.previous, delta.expected_head, r)
	testing.expect(t, ok && read.changes == delta.changes)
	_, ok = decode_watch_delta(bytes[:], commitment, delta.expected_head, delta.previous, r)
	testing.expect(t, !ok)
	swapped := r
	swapped.event.key.ticket.item = 1
	_, ok = decode_watch_delta(bytes[:], commitment, delta.previous, delta.expected_head, swapped)
	testing.expect(t, !ok)
	delta.changes[0].after.hash[0] = 8
	swapped_image, _, swapped_ok := encode_watch_delta(delta, r)
	if !testing.expect(t, swapped_ok) {return}
	_, ok = decode_watch_delta(swapped_image[:], commitment, delta.previous, delta.expected_head, r)
	testing.expect(t, !ok)
	delta.count = 2
	delta.changes[1] = delta.changes[0]
	_, _, ok = encode_watch_delta(delta, r)
	testing.expect(t, !ok)
}

@(private = "file")
Watch_Fold_Probe :: struct {
	evidence: Digest,
	count: int,
}

@(private = "file")
watch_fold_probe :: proc(ctx: rawptr, previous, next, evidence: Digest, record: rs.Record) -> bool {
	p := (^Watch_Fold_Probe)(ctx)
	p.count += 1
	return previous != next && evidence == p.evidence && record.event.op == .Reserve
}

@(test)
attempt_watch_image_requires_the_selected_attachment :: proc(t: ^testing.T) {
	h := rs.Header{
		identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
		limit = 12, start_ms = 1000, deadline_ms = 10000, stall_ms = 2000,
		monitored = true, watch = .Normal,
	}
	header, made := encode_watch_header(h)
	if !testing.expect(t, made) {return}
	prev: Digest
	copy(prev[:], header[112:])
	record := rs.Record{identity = h.identity, expected = 1, revision = 2, now_ms = 1100, event = {op = .Reserve}, issued_count = 1}
	record.issued[0] = {identity = h.identity, ticket = {run_id = h.identity.run_id, serial = 1}, attempt = 1}
	probe := Watch_Fold_Probe{evidence = {0 = 3}}
	frame, digest, framed := encode_watch_frame(record, probe.evidence, prev, h.watch)
	seal, sealed := encode_seal(record.revision, digest)
	if !testing.expect(t, framed && sealed) {return}
	image: [HEADER_BYTES+WATCH_FRAME_BYTES+SEAL_BYTES]u8
	copy(image[:HEADER_BYTES], header[:])
	copy(image[HEADER_BYTES:][:WATCH_FRAME_BYTES], frame[:])
	copy(image[len(image)-SEAL_BYTES:], seal[:])
	selection, verified := fold_watch_image(image[:], h, watch_fold_probe, &probe)
	testing.expect(t, verified && selection.revision == 2 && selection.digest == digest && probe.count == 1)
	when ODIN_OS == .Darwin {
		test_watch_descriptor(t, image[:], h, digest, &probe)
	}
	probe.evidence[0] ~= 1
	selection, verified = fold_watch_image(image[:], h, watch_fold_probe, &probe)
	testing.expect(t, !verified && selection == {})
	selection, verified = fold_watch_image(image[:len(image)-1], h, watch_fold_probe, &probe)
	testing.expect(t, !verified && selection == {})
}

when ODIN_OS == .Darwin {
	@(private = "file")
	test_watch_descriptor :: proc(t: ^testing.T, image: []u8, h: rs.Header, digest: Digest, probe: ^Watch_Fold_Probe) {
		path := [18]u8{'.','r','a','v','e','n','/','a','w','i','-','X','X','X','X','X','X',0}
		if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
		defer posix.rmdir(cstring(&path[0]))
		root := posix.open(cstring(&path[0]), {.DIRECTORY})
		if !testing.expect(t, root >= 0) {return}
		defer posix.close(root)
		defer posix.unlinkat(root, "owner.lock", {})
		meta, found := fd_metadata(i32(root))
		if !testing.expect(t, found) {return}
		owner: Owner
		token, acquired := acquire(&owner, i32(root), meta.device, meta.inode)
		if !testing.expect(t, acquired.reason == .None) {return}
		defer close(&owner, token)
		dir, reserved := reserve_directory(&owner, token, h.identity.run_id)
		if !testing.expect(t, reserved.reason == .None) {return}
		defer posix.unlinkat(root, "0000000000000007", {.REMOVEDIR})
		defer posix.close(posix.FD(dir))
		fd := posix.openat(posix.FD(dir), "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
		if !testing.expect(t, fd >= 0) {return}
		defer posix.unlinkat(posix.FD(dir), "journal", {})
		_, written := transfer_all(i32(fd), image, 0, true, native_transfer)
		closed := posix.close(fd) == .OK
		if !testing.expect(t, written && closed) {return}

		previous_count := probe.count
		selected, status := inspect_watch(&owner, token, h, watch_fold_probe, probe)
		testing.expect(t, status.reason == .None && selected.digest == digest && probe.count == previous_count + 1)
		probe.evidence[0] ~= 1
		selected, status = inspect_watch(&owner, token, h, watch_fold_probe, probe)
		testing.expect(t, status.reason == .Corrupt && selected == {})
		probe.evidence[0] ~= 1
	}
}
