#+build darwin
#+test
package runstore

import "core:log"
import "core:sys/posix"
import "core:testing"
import fc "../flowcore"
import rs "../runstate"

// A window append that follows a definite one reads and checks every old frame
// at selection, at the copy and in the synced candidate, and decodes only the
// record it adds.

// lifetime: the test's frame. The owner points at itself and is never copied.
@(private = "file")
Tail_Run :: struct {
	owner:   Owner,
	token:   u64,
	root:    posix.FD,
	plan:    ^fc.Plan,
	h:       rs.Header,
	binding: Binding,
	probe:   Window_Probe,
	a, b:    ^rs.Workspace,
	head:    ^rs.Workspace, // the workspace of the live cursor
	stamp:   Stamp,
}

@(private = "file")
JOURNAL :: "0000000000000007/journal"

@(private = "file")
tail_close :: proc(r: ^Tail_Run) {
	if r.root < 0 {return}
	close(&r.owner, r.token)
	posix.unlinkat(r.root, JOURNAL, {})
	posix.unlinkat(r.root, "0000000000000007/pending", {})
	posix.unlinkat(r.root, "0000000000000007", {.REMOVEDIR})
	posix.unlinkat(r.root, "owner.lock", {})
	posix.close(r.root)
	fc.plan_release(&r.plan)
	free(r.a)
	free(r.b)
}

// An image of `old` frames: the route that pins the wave, then polls.
@(private = "file")
tail_open :: proc(t: ^testing.T, r: ^Tail_Run, old: int, prefix: string) -> bool {
	ok: bool
	r.root, _, ok = coverage_root(t, &r.owner, &r.token, prefix)
	if !ok {return false}
	code: fc.Code
	r.plan, code = fc.plan_compile(transmute([]u8)string(literal_json), context.allocator)
	r.a, r.b = new(rs.Workspace), new(rs.Workspace)
	if !testing.expect(t, code == .None && r.plan != nil && r.a != nil && r.b != nil) {return false}
	r.h = rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 256, deadline_ms = 100}
	r.binding = {plan = r.plan, identity = r.h.identity, mode = .Window}
	created, stamp := create(&r.owner, r.token, r.h, r.binding, r.a)
	if !testing.expect(t, created.status.reason == .None) {return false}
	r.head, r.stamp = r.a, stamp
	if !testing.expect_value(t, tail_append(r, win_route(r.h, 2, 9, 2)), Reason.None) {return false}
	for int(r.stamp.revision) - 1 < old {
		if !testing.expect_value(t, tail_append(r, tail_poll(r)), Reason.None) {return false}
	}
	return true
}

@(private = "file")
tail_poll :: proc(r: ^Tail_Run) -> rs.Record {
	return {identity = r.h.identity, expected = r.stamp.revision, revision = r.stamp.revision + 1, event = {op = .Poll}}
}

// One append on the live cursor; a success moves it.
@(private = "file")
tail_append :: proc(r: ^Tail_Run, record: rs.Record, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> Reason {
	scratch := r.b if r.head == r.a else r.a
	result, next := window_append(&r.owner, r.token, r.stamp, r.head, r.binding, record.event, record, window_probe_validate, &r.probe, scratch, cancel, cancel_ctx)
	if result.status.reason == .None {r.head, r.stamp = scratch, next}
	return result.status.reason
}

// Counts of one more poll.
@(private = "file")
counted :: proc(t: ^testing.T, r: ^Tail_Run) -> (decodes, checks: int) {
	record := tail_poll(r)
	record_decodes, frame_checks = 0, 0
	testing.expect_value(t, tail_append(r, record), Reason.None)
	return record_decodes, frame_checks
}

@(test)
a_following_window_append_decodes_only_its_candidate :: proc(t: ^testing.T) {
	for old in ([?]int{1, FRAME_BLOCK, FRAME_BLOCK + 1}) {
		r := Tail_Run{root = -1}
		defer tail_close(&r)
		if !tail_open(t, &r, old, "vta") {return}
		testing.expect(t, r.owner.verified.live && r.owner.verified.stamp == r.stamp && r.owner.verified.pin.pinned)

		// old selection checks, old copy checks and old+1 of the candidate.
		decodes, checks := counted(t, &r)
		testing.expectf(t, decodes == 1 && checks == 3 * old + 1, "%d old: %d decodes, %d checks", old, decodes, checks)
		if !same_as_full_scan(t, &r) {return}

		// Cold: the same checks and every old record decoded at selection too.
		r.owner.verified = {}
		now := old + 1
		decodes, checks = counted(t, &r)
		testing.expectf(t, decodes == 2 * now + 1 && checks == 3 * now + 1, "%d cold: %d decodes, %d checks", now, decodes, checks)

		// Facts of another cursor are not this one's.
		r.owner.verified.stamp.cursor -= 1
		now += 1
		decodes, _ = counted(t, &r)
		testing.expectf(t, decodes == 2 * now + 1, "%d stale facts: %d decodes", now, decodes)

		// The carried pin still refuses a second route, and nothing is published.
		before := r.stamp
		second := win_route(r.h, r.stamp.revision + 1, 9, 2)
		testing.expect_value(t, tail_append(&r, second), Reason.Invalid)
		testing.expect(t, !r.owner.poisoned && r.stamp == before && r.owner.active_stamp == before)
		summary, status := inspect(&r.owner, r.token, r.h.identity, 0, {})
		testing.expect(t, status.reason == .None && summary.revision == before.revision)
	}
}

// The facts an append published are those of a full decoding scan of the image.
@(private = "file")
same_as_full_scan :: proc(t: ^testing.T, r: ^Tail_Run) -> bool {
	size, sized := image_size(r.stamp.revision)
	fd := posix.openat(r.root, JOURNAL, {})
	if !testing.expect(t, sized && fd >= 0) {return false}
	defer posix.close(fd)
	pin: Window_Pin
	header, summary, reason := validate_stream_prefixes_checked(i32(fd), size, 0, {}, 0, nil, 0, nil, native_transfer, pin_out = &pin)
	tail := r.owner.verified
	return testing.expect(t, reason == .None && tail.live && header == tail.header && summary == tail.summary && pin == tail.pin)
}

// One live commit and the inspection its receipt takes, on r prior frames. The
// selection, the copy and the synced candidate check r, r and r+1 frames, and
// the successor inspection reads the r+1 frames twice: 5r+3 checks of 1088 hash
// bytes each, the previous digest and the 1056 digested bytes of a frame. Only
// the new record is decoded, once: both inspections reuse the facts of the live
// cursor. A volume
// flush is requested twice by the selection barrier, once for the candidate,
// once by the publication and twice by the inspection barrier.
//
// Journal bytes are counted by direction as the calls move them. Selection reads
// the header, r frames and the seal, the copy the header and r frames, the
// synced candidate and both inspection passes the header, r+1 frames and the
// seal: 1088(5r+3)+1040 bytes read. The candidate is written once, 1088(r+1)+224
// bytes. The inspection a start takes adds two passes over the r+1 frames, so
// 1088(7r+5)+1488 bytes read, 7r+5 frame checks and eight volume flushes, with
// the writes, the one decode and the one encode unchanged.
//
// Each of the h = 5r+3 verification hashes is one timed interval from
// initialization through finalization. Every check takes one update: its chain
// input lies joined in a read block, also for the first frame of each block of
// RECHECK_BLOCK. The one candidate frame is encoded once, timed apart. The times
// are reported and not judged.
@(test)
a_live_commit_and_its_inspection_have_an_exact_cost :: proc(t: ^testing.T) {
	for old in ([?]int{1, FRAME_BLOCK, FRAME_BLOCK + 1, RECHECK_BLOCK - 1, RECHECK_BLOCK, RECHECK_BLOCK + 1, 2 * RECHECK_BLOCK + 1}) {
		r := Tail_Run{root = -1}
		defer tail_close(&r)
		if !tail_open(t, &r, old, "vtj") {return}
		predecessor := r.stamp
		record := tail_poll(&r)
		record_decodes, frame_checks, frame_inputs, frame_input_bytes, full_flushes = 0, 0, 0, 0, 0
		frame_hash_intervals, frame_encodes = 0, 0
		frame_hash_ns, frame_encode_ns, full_flush_ns = 0, 0, 0
		transfer_read_bytes, transfer_write_bytes = 0, 0
		if !testing.expect_value(t, tail_append(&r, record), Reason.None) {return}
		summary, status := inspect_successor(&r.owner, r.token, predecessor, r.stamp, r.head)
		testing.expect(t, status.reason == .None && summary.revision == r.stamp.revision)
		want := 5 * old + 3
		testing.expectf(t, frame_checks == want, "%d old: %d checks", old, frame_checks)
		testing.expectf(t, frame_hash_intervals == want, "%d old: %d timed hashes", old, frame_hash_intervals)
		testing.expectf(t, frame_inputs == want, "%d old: %d updates", old, frame_inputs)
		testing.expectf(t, frame_input_bytes == 1088 * want, "%d old: %d hash bytes", old, frame_input_bytes)
		testing.expectf(t, frame_encodes == 1, "%d old: %d encodes", old, frame_encodes)
		testing.expectf(t, record_decodes == 1, "%d old: %d decodes", old, record_decodes)
		testing.expectf(t, full_flushes == 6, "%d old: %d volume flushes", old, full_flushes)
		log.infof("%d old frames: verification hashing %d ns in %d hashes of %d updates, encoding %d ns in %d, volume flushes %d ns", old, frame_hash_ns, frame_hash_intervals, frame_inputs, frame_encode_ns, frame_encodes, full_flush_ns)
		testing.expectf(t, transfer_read_bytes == 1088 * want + 1040, "%d old: %d bytes read", old, transfer_read_bytes)
		written := 1088 * (old + 1) + 224
		testing.expectf(t, transfer_write_bytes == written, "%d old: %d bytes written", old, transfer_write_bytes)

		// The inspection a start takes, on the same live cursor.
		hashed, flushed := frame_hash_ns, full_flush_ns
		live, live_status := inspect_live(&r.owner, r.token, r.h.identity, r.stamp, r.head)
		testing.expect(t, live_status.reason == .None && live.revision == r.stamp.revision)
		started := 7 * old + 5
		testing.expectf(t, transfer_read_bytes == 1088 * started + 1488, "%d old: %d bytes read before a start", old, transfer_read_bytes)
		testing.expectf(t, transfer_write_bytes == written, "%d old: a start wrote %d bytes", old, transfer_write_bytes)
		testing.expectf(t, frame_checks == started, "%d old: %d checks before a start", old, frame_checks)
		testing.expectf(t, record_decodes == 1 && frame_encodes == 1, "%d old: %d decodes, %d encodes", old, record_decodes, frame_encodes)
		testing.expectf(t, full_flushes == 8, "%d old: %d volume flushes before a start", old, full_flushes)
		log.infof("%d old frames: the pre-start inspection added %d ns of hashing and %d ns of volume flushes", old, frame_hash_ns - hashed, full_flush_ns - flushed)
	}
}

// Rewrites the journal in place as another sound image of the same length: one
// time value differs and the chain and seal follow it.
@(private = "file")
reseal :: proc(t: ^testing.T, r: ^Tail_Run) -> bool {
	size, sized := image_size(r.stamp.revision)
	image, made := make([]u8, int(size))
	if !testing.expect(t, sized && made == nil) {return false}
	defer delete(image)
	fd := posix.openat(r.root, JOURNAL, {.RDWR})
	if !testing.expect(t, fd >= 0) {return false}
	defer posix.close(fd)
	if !testing.expect(t, posix.pread(fd, raw_data(image), len(image), 0) == len(image)) {return false}
	prior: Digest
	copy(prior[:], image[112:144])
	for rev in 2 ..= int(r.stamp.revision) {
		at := HEADER_BYTES + (rev - 2) * FRAME_BYTES
		body: [1042]u8
		copy(body[:], image[at + 14:at + 1056])
		if rev == int(r.stamp.revision) {body[88] ~= 1}
		frame, digest, ok := encode_frame_version(body[:], prior, IMAGE_VERSION_WINDOW)
		if !testing.expect(t, ok) {return false}
		copy(image[at:], frame[:])
		prior = digest
	}
	seal, sealed := encode_seal(r.stamp.revision, prior)
	if !testing.expect(t, sealed && prior != r.stamp.digest) {return false}
	copy(image[len(image) - SEAL_BYTES:], seal[:])
	return testing.expect(t, posix.pwrite(fd, raw_data(image), len(image), 0) == len(image))
}

// Flips one byte inside the second frame of the journal.
@(private = "file")
damage_second_frame :: proc(t: ^testing.T, r: ^Tail_Run) -> bool {
	fd := posix.openat(r.root, JOURNAL, {.RDWR})
	if !testing.expect(t, fd >= 0) {return false}
	defer posix.close(fd)
	at := posix.off_t(HEADER_BYTES + FRAME_BYTES + 200)
	one: [1]u8
	if !testing.expect(t, posix.pread(fd, raw_data(one[:]), 1, at) == 1) {return false}
	one[0] ~= 1
	return testing.expect(t, posix.pwrite(fd, raw_data(one[:]), 1, at) == 1)
}

// With and without the carried facts a damaged or replaced image, a cancellation
// and a failed selection end the same way.
@(test)
carried_facts_never_change_a_failure :: proc(t: ^testing.T) {
	Damage :: enum {Changed_Byte, Resealed}
	for damage in Damage {
		for cold in ([2]bool{false, true}) {
			r := Tail_Run{root = -1}
			defer tail_close(&r)
			if !tail_open(t, &r, 3, "vtb") {return}
			if cold {r.owner.verified = {}}
			switch damage {
			case .Changed_Byte:
				if !damage_second_frame(t, &r) {return}
			case .Resealed:
				if !reseal(t, &r) {return}
			}
			before := r.stamp
			want := Reason.Corrupt if damage == .Changed_Byte else Reason.Stale
			got := tail_append(&r, tail_poll(&r))
			testing.expectf(t, got == want, "%v cold %v: %v", damage, cold, got)
			testing.expect(t, r.stamp == before)
			testing.expect(t, posix.faccessat(r.root, "0000000000000007/pending", {}, {}) != .OK, "a candidate was staged")
		}
	}

	// A callback that would stop on a fourth sample never gets one: the damaged
	// second frame is found by one scan, with the facts and without them.
	for cold in ([2]bool{false, true}) {
		d := Tail_Run{root = -1}
		defer tail_close(&d)
		if !tail_open(t, &d, 3, "vte") {return}
		if cold {d.owner.verified = {}}
		if !damage_second_frame(t, &d) {return}
		before := d.stamp
		head := d.head
		record := tail_poll(&d)
		scratch := d.b if d.head == d.a else d.a
		late := Cancel_Fixture{stop_at = 4}
		result, successor := window_append(&d.owner, d.token, d.stamp, d.head, d.binding, record.event, record, window_probe_validate, &d.probe, scratch, cancel_fixture, &late)
		testing.expectf(t, result.status.reason == .Corrupt && late.calls == 3, "cold %v: %v after %d samples", cold, result.status.reason, late.calls)
		testing.expect(t, successor == (Stamp{}) && d.owner.active_stamp == before && d.owner.workspace == head)
		testing.expect(t, posix.faccessat(d.root, "0000000000000007/pending", {}, {}) != .OK, "a candidate was staged")
	}

	r := Tail_Run{root = -1}
	defer tail_close(&r)
	if !tail_open(t, &r, 3, "vtc") {return}
	stop := Cancel_Fixture{stop_at = 3}
	before := r.stamp
	testing.expect_value(t, tail_append(&r, tail_poll(&r), cancel_fixture, &stop), Reason.Cancelled)
	testing.expect(t, r.stamp == before && r.owner.verified.stamp == before)

	// A failed selection revokes the cursor and the facts with it.
	record := tail_poll(&r)
	scratch := r.b if r.head == r.a else r.a
	failed, next := append_internal(&r.owner, r.token, r.stamp, r.head, r.binding, {}, rs.Command{event = record.event}, record, nil, nil, scratch, false, nil, nil, window_select_none, window_probe_validate, &r.probe)
	testing.expect(t, failed.status.reason == .Unknown_Commit && next == (Stamp{}))
	testing.expect(t, r.owner.poisoned && !r.owner.verified.live)
}

@(private = "file")
refused_sync :: proc "contextless" (fd: i32) -> Reason {return .IO}

// The pin leaves prepare_pending only with a validated candidate.
@(test)
a_failed_candidate_sync_yields_no_pin :: proc(t: ^testing.T) {
	r := Tail_Run{root = -1}
	defer tail_close(&r)
	if !tail_open(t, &r, 2, "vtd") {return}
	dir := posix.openat(r.root, "0000000000000007", {.DIRECTORY})
	if !testing.expect(t, dir >= 0) {return}
	defer posix.close(dir)
	// The selected image stands in for a candidate under the pending name.
	if !testing.expect(t, posix.linkat(dir, "journal", dir, "pending", {}) == .OK) {return}
	if !testing.expect(t, posix.unlinkat(dir, "journal", {}) == .OK) {return}
	defer posix.renameat(dir, "pending", dir, "journal")
	fd := posix.openat(dir, "pending", {.RDWR})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	pin: Window_Pin
	expected := r.owner.verified.summary
	reason := prepare_pending(i32(dir), i32(fd), r.owner.root_device, r.owner.root_uid, r.h, expected, sync = refused_sync, pin_out = &pin)
	testing.expect(t, reason == .IO && pin == (Window_Pin{}))
	reason = prepare_pending(i32(dir), i32(fd), r.owner.root_device, r.owner.root_uid, r.h, expected, pin_out = &pin)
	testing.expect(t, reason == .None && pin == r.owner.verified.pin && pin.pinned)
}

// One live inspection of the current cursor and its counts.
@(private = "file")
looked :: proc(r: ^Tail_Run, barrier: Barrier = sync_selected) -> (summary: Summary, reason: Reason, decodes, checks: int) {
	record_decodes, frame_checks = 0, 0
	got, status := inspect_live_through(&r.owner, r.token, r.h.identity, r.stamp, r.head, barrier)
	return got, status.reason, record_decodes, frame_checks
}

// The live inspection checks every frame twice and decodes none, the cold one
// decodes each once. Both report the same summary.
@(test)
a_live_inspection_decodes_no_record :: proc(t: ^testing.T) {
	for old in ([?]int{1, FRAME_BLOCK, FRAME_BLOCK + 1}) {
		r := Tail_Run{root = -1}
		defer tail_close(&r)
		if !tail_open(t, &r, old, "vtf") {return}
		live, reason, decodes, checks := looked(&r)
		testing.expectf(t, reason == .None && decodes == 0 && checks == 2 * old, "%d frames live: %v, %d decodes, %d checks", old, reason, decodes, checks)
		testing.expect(t, live.revision == r.stamp.revision && live.digest == r.stamp.digest && live.terminal == (rs.Terminal{}) && live.mode == .Window)

		// Facts of another cursor are not this one's.
		saved := r.owner.verified
		r.owner.verified.stamp.cursor -= 1
		cold, cold_reason, cold_decodes, cold_checks := looked(&r)
		testing.expectf(t, cold_reason == .None && cold_decodes == old && cold_checks == 2 * old, "%d stale: %d decodes, %d checks", old, cold_decodes, cold_checks)
		testing.expect(t, cold == live)
		r.owner.verified = {}
		cold, cold_reason, cold_decodes, _ = looked(&r)
		testing.expect(t, cold_reason == .None && cold_decodes == old && cold == live)
		r.owner.verified = saved

		// A refused barrier ends both routes the same way and keeps the owner.
		_, reason, decodes, checks = looked(&r, refused_barrier)
		testing.expectf(t, reason == .IO && decodes == 0 && checks == old, "%d barrier: %v, %d checks", old, reason, checks)
		testing.expect(t, !r.owner.poisoned && r.owner.verified.live)
		_, reason, _, _ = looked(&r)
		testing.expect_value(t, reason, Reason.None)
	}
}

// A damaged or resealed image ends a live inspection as it ends a cold one, and
// a replaced owner lock revokes the cursor.
@(test)
a_live_inspection_fails_as_a_cold_one :: proc(t: ^testing.T) {
	Damage :: enum {Changed_Byte, Resealed}
	for damage in Damage {
		reasons: [2]Reason
		for cold, i in ([2]bool{false, true}) {
			r := Tail_Run{root = -1}
			defer tail_close(&r)
			if !tail_open(t, &r, 3, "vtg") {return}
			if cold {r.owner.verified = {}}
			switch damage {
			case .Changed_Byte:
				if !damage_second_frame(t, &r) {return}
			case .Resealed:
				if !reseal(t, &r) {return}
			}
			summary, reason, _, _ := looked(&r)
			reasons[i] = reason
			testing.expectf(t, reason != .None && summary == (Summary{}), "%v cold %v: accepted", damage, cold)
		}
		testing.expectf(t, reasons[0] == reasons[1], "%v: %v live, %v cold", damage, reasons[0], reasons[1])
	}

	r := Tail_Run{root = -1}
	defer tail_close(&r)
	if !tail_open(t, &r, 3, "vth") {return}
	if !testing.expect(t, posix.renameat(r.root, "owner.lock", r.root, "lock.aside") == .OK) {return}
	defer posix.renameat(r.root, "lock.aside", r.root, "owner.lock")
	_, reason, _, _ := looked(&r)
	testing.expect_value(t, reason, Reason.Ownership_Lost)
	testing.expect(t, r.owner.poisoned && !r.owner.verified.live)
}

@(private = "file")
refused_barrier :: proc "contextless" (file, directory: i32) -> Reason {return .IO}

// The successor inspection decodes its final record only when the facts of that
// very cursor are not there to take, and says the same either way.
@(test)
a_successor_inspection_reuses_only_current_facts :: proc(t: ^testing.T) {
	for old in ([?]int{1, FRAME_BLOCK, FRAME_BLOCK + 1}) {
		r := Tail_Run{root = -1}
		defer tail_close(&r)
		if !tail_open(t, &r, old, "vtk") {return}
		predecessor := r.stamp
		if !testing.expect_value(t, tail_append(&r, tail_poll(&r)), Reason.None) {return}

		record_decodes = 0
		known, status := inspect_successor(&r.owner, r.token, predecessor, r.stamp, r.head)
		testing.expectf(t, status.reason == .None && record_decodes == 0, "%d known: %v, %d decodes", old, status.reason, record_decodes)
		testing.expect(t, known.revision == r.stamp.revision && known.digest == r.stamp.digest && known.terminal == (rs.Terminal{}) && known.mode == .Window)

		saved := r.owner.verified
		Case :: enum {Stale_Cursor, Cleared, Callback}
		for which in Case {
			r.owner.verified = saved
			check: Cancel_Check
			probe := Cancel_Fixture{}
			switch which {
			case .Stale_Cursor: r.owner.verified.stamp.cursor -= 1
			case .Cleared: r.owner.verified = {}
			case .Callback: check = cancel_fixture
			}
			record_decodes = 0
			cold, cold_status := inspect_successor(&r.owner, r.token, predecessor, r.stamp, r.head, check, &probe)
			testing.expectf(t, cold_status.reason == .None && record_decodes == 1, "%d %v: %v, %d decodes", old, which, cold_status.reason, record_decodes)
			testing.expectf(t, cold == known, "%d %v: summary differs", old, which)
		}

		// The facts do not stand in for the predecessor checkpoint.
		r.owner.verified = saved
		claimed := predecessor
		claimed.digest[0] ~= 1
		refused, refusal := inspect_successor(&r.owner, r.token, claimed, r.stamp, r.head)
		testing.expectf(t, refusal.reason == .Corrupt && refused == (Summary{}), "%d false checkpoint: %v", old, refusal.reason)
	}
}
