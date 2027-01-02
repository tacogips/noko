#+test
package runstore

import rs "../runstate"
import "core:mem"
import "core:testing"

// Frame counts around one block and past several.
@(private = "file")
MOST :: 2*FRAME_BLOCK+3
@(private = "file")
IMAGE :: HEADER_BYTES+(MOST+1)*FRAME_BYTES+SEAL_BYTES

@(private = "file")
Disk :: struct {
	images:       [2][IMAGE]u8, // source and candidate
	size:         int, // bytes of the source that can be read
	// Calls on the frames of the source prefix.
	prefix_end:   int,
	reads:        int,
	writes:       int,
	tail_writes:  int, // of the candidate at and past the prefix
	write_broken_at: int, // writing this offset or beyond fails; 0 is none
	step:         int, // the most bytes of one transfer; 0 is all
	interrupt:    bool, // every other call is EINTR
	calls:        int,
	broken_at:    int, // reading this offset of the source fails with EIO; 0 is none
	seal_spared:  bool, // the seal stays readable behind broken_at
}

@(private = "file", thread_local) disk: Disk

@(private = "file")
disk_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
	disk.calls += 1
	if disk.interrupt && disk.calls % 2 == 1 {return -1, true}
	if fd < 0 || fd > 1 || offset < 0 {return -1, false}
	at := int(offset)
	n := len(data)
	if disk.step > 0 {n = min(n, disk.step)}
	if at >= HEADER_BYTES && at < disk.prefix_end {
		if write {disk.writes += 1} else {disk.reads += 1}
	}
	if write && disk.prefix_end > 0 && at >= disk.prefix_end {disk.tail_writes += 1}
	if write {
		if disk.write_broken_at != 0 {
			if at >= disk.write_broken_at {return -1, false}
			n = min(n, disk.write_broken_at-at)
		}
		if at+n > IMAGE {return -1, false}
		copy(disk.images[fd][at:at+n], data[:n])
		return n, false
	}
	if fd == 0 && disk.broken_at != 0 && !(disk.seal_spared && at >= disk.size-SEAL_BYTES) {
		if at >= disk.broken_at {return -1, false}
		n = min(n, disk.broken_at-at)
	}
	n = max(min(n, disk.size-at), 0)
	if n > 0 {copy(data[:n], disk.images[fd][at:at+n])}
	return n, false
}

// The image of frames records after the header, built frame by frame.
@(private = "file")
build :: proc(dst: []u8, h: rs.Header, frames: int) -> (last: Digest, size: int) {
	header, _ := encode_header(h)
	copy(dst, header[:])
	copy(last[:], header[112:])
	for i in 0 ..< frames {
		record := rs.Record{identity = h.identity, expected = u64(i+1), revision = u64(i+2)}
		body := write_record_body(record)
		frame, digest, _ := encode_frame_envelope(body[:], last)
		copy(dst[HEADER_BYTES+i*FRAME_BYTES:], frame[:])
		last = digest
	}
	seal, _ := encode_seal(u64(frames+1), last)
	size = HEADER_BYTES+frames*FRAME_BYTES+SEAL_BYTES
	copy(dst[size-SEAL_BYTES:], seal[:])
	return
}

@(private = "file")
HEAD :: rs.Header{identity = {run_id = 23, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}

@(private = "file")
load :: proc(frames: int) -> (summary: Summary, size: int) {
	disk = {}
	last: Digest
	last, size = build(disk.images[0][:], HEAD, frames)
	disk.size = size
	disk.prefix_end = HEADER_BYTES+frames*FRAME_BYTES
	return {identity = HEAD.identity, revision = u64(frames+1), digest = last}, size
}

@(private = "file")
stage :: proc(summary: Summary, size: int, cancel: Cancel_Check = nil, ctx: rawptr = nil) -> (Summary, Reason) {
	record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
	return stage_append(0, 1, u64(size), summary, record, disk_transfer, cancel, ctx)
}

// The expected image of one run. false leaves nothing to release.
@(private = "file")
image_buffer :: proc(a: mem.Allocator) -> (^[IMAGE]u8, bool) {
	image, err := new([IMAGE]u8, a)
	return image, err == nil
}

@(private = "file")
no_memory :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
a_refused_image_buffer_is_reported :: proc(t: ^testing.T) {
	image, made := image_buffer(mem.Allocator{no_memory, nil})
	testing.expect(t, !made && image == nil)
}

@(test)
both_loops_move_a_block_of_frames_per_call :: proc(t: ^testing.T) {
	want, made := image_buffer(context.allocator)
	if !testing.expect(t, made) {return}
	defer free(want)
	for frames in ([?]int{0, 1, FRAME_BLOCK-1, FRAME_BLOCK, FRAME_BLOCK+1, MOST}) {
		blocks := (frames+FRAME_BLOCK-1)/FRAME_BLOCK
		summary, size := load(frames)
		_, seen, ok := validate_stream_envelope(0, u64(size), 0, {}, disk_transfer)
		testing.expectf(t, ok && seen == summary, "%d frames: %v", frames, seen)
		testing.expect_value(t, disk.reads, blocks)

		disk.reads = 0
		next, reason := stage(summary, size)
		testing.expectf(t, reason == .None, "%d frames: %v", frames, reason)
		testing.expect_value(t, disk.reads, blocks)
		testing.expect_value(t, disk.writes, blocks)
		last, want_size := build(want[:], HEAD, frames+1)
		testing.expect(t, next.revision == summary.revision+1 && next.digest == last)
		testing.expect(t, string(disk.images[1][:want_size]) == string(want[:want_size]))

		// Short and interrupted transfers give the same bytes.
		disk.step, disk.interrupt = 777, true
		disk.images[1] = {}
		again, short_reason := stage(summary, size)
		testing.expect(t, short_reason == .None && again == next)
		testing.expect(t, string(disk.images[1][:want_size]) == string(want[:want_size]))
		_, seen, ok = validate_stream_envelope(0, u64(size), 0, {}, disk_transfer)
		testing.expect(t, ok && seen == summary)
	}
}

// The first defect of the chain wins over a later failure in the same block, and
// only checked blocks reach the candidate.
@(test)
a_block_keeps_the_order_of_its_failures :: proc(t: ^testing.T) {
	frames :: MOST
	// Inside the second block.
	bad :: FRAME_BLOCK+2
	frame_at :: proc(i: int) -> int {return HEADER_BYTES+i*FRAME_BYTES}
	Row :: struct {corrupt, short, broken: int, want: Reason}
	rows := [?]Row{
		{corrupt = frame_at(bad)+20, want = .Corrupt},
		{short = frame_at(bad)+100, want = .Corrupt},
		{broken = frame_at(bad)+100, want = .IO},
		{corrupt = frame_at(bad-1)+20, broken = frame_at(bad)+100, want = .Corrupt},
		{corrupt = frame_at(bad+1)+20, broken = frame_at(bad)+100, want = .IO},
	}
	for row, i in rows {
		summary, size := load(frames)
		if row.corrupt != 0 {disk.images[0][row.corrupt] ~= 1}
		if row.short != 0 {disk.size = row.short}
		disk.broken_at = row.broken
		// The seal lies past a cut or a broken offset, so only staging reads there.
		_, reason := stage(summary, size)
		testing.expectf(t, reason == row.want, "row %d: %v", i, reason)
		// The first block was written, the one with the defect only up to where the read stopped.
		testing.expectf(t, string(disk.images[1][frame_at(0):frame_at(FRAME_BLOCK)]) ==
			string(disk.images[0][frame_at(0):frame_at(FRAME_BLOCK)]), "row %d: first block", i)
		testing.expectf(t, disk.images[1][frame_at(frames-1)] == 0, "row %d: a later block", i)
	}
	summary, size := load(frames)
	disk.images[0][frame_at(bad)+20] ~= 1
	_, _, reason := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer)
	testing.expect_value(t, reason, Reason.Corrupt)

	// Cancellation is seen before every frame, also within a held block.
	summary, size = load(frames)
	probe := Cancel_Fixture{stop_at = bad}
	_, stopped := stage(summary, size, cancel_fixture, &probe)
	testing.expect_value(t, stopped, Reason.Cancelled)
	testing.expect_value(t, probe.calls, bad)
	testing.expect_value(t, disk.writes, 1)
	disk.reads = 0
	probe = {stop_at = bad+1} // the check before the header read comes first
	_, _, reason = validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, cancel_fixture, &probe)
	testing.expect_value(t, reason, Reason.Cancelled)
	testing.expect_value(t, disk.reads, 2)
}

// Selection decodes each record once and the copy of the same append decodes
// none, while both still check every frame.
@(test)
one_append_decodes_its_prefix_once :: proc(t: ^testing.T) {
	for frames in ([?]int{0, 1, FRAME_BLOCK, FRAME_BLOCK+1}) {
		_, size := load(frames)
		record_decodes, frame_checks = 0, 0
		pin: Window_Pin
		header, summary, reason := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
		if !testing.expectf(t, reason == .None, "%d frames: %v", frames, reason) {return}
		record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
		carried, carried_reason := stage_append(0, 1, u64(size), summary, record, disk_transfer, scanned = Scanned{header, pin})
		testing.expectf(t, carried_reason == .None, "%d frames: %v", frames, carried_reason)
		testing.expect_value(t, record_decodes, frames)
		testing.expect_value(t, frame_checks, 2*frames)

		// Without the scan the copy stands alone and decodes each record.
		record_decodes, frame_checks = 0, 0
		alone, alone_reason := stage_append(0, 1, u64(size), summary, record, disk_transfer)
		testing.expect(t, alone_reason == .None && alone == carried)
		testing.expect_value(t, record_decodes, frames)
		testing.expect_value(t, frame_checks, frames)
	}
}

// A carried scan authorizes no other bytes than the ones it saw.
@(test)
a_carried_scan_does_not_cover_a_changed_source :: proc(t: ^testing.T) {
	frames :: FRAME_BLOCK+1
	scan :: proc(size: int) -> (Scanned, Summary, Reason) {
		pin: Window_Pin
		header, summary, reason := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
		return {header, pin}, summary, reason
	}
	copied :: proc(size: int, carried: Scanned, summary: Summary, cancel: Cancel_Check = nil, ctx: rawptr = nil) -> Reason {
		record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
		_, reason := stage_append(0, 1, u64(size), summary, record, disk_transfer, cancel, ctx, carried)
		return reason
	}
	_, size := load(frames)
	carried, summary, reason := scan(size)
	if !testing.expect_value(t, reason, Reason.None) {return}
	disk.images[0][HEADER_BYTES+8*FRAME_BYTES+200] ~= 1
	testing.expect_value(t, copied(size, carried, summary), Reason.Corrupt)

	// Another sealed chain of the same length under the same header.
	_, size = load(frames)
	last: Digest
	copy(last[:], disk.images[0][112:144])
	for i in 0 ..< frames {
		body := write_record_body(rs.Record{identity = HEAD.identity, expected = u64(i+1), revision = u64(i+2), now_ms = 1})
		frame, digest, made := encode_frame_envelope(body[:], last)
		if !testing.expect(t, made) {return}
		copy(disk.images[0][HEADER_BYTES+i*FRAME_BYTES:], frame[:])
		last = digest
	}
	seal, sealed := encode_seal(u64(frames+1), last)
	if !testing.expect(t, sealed) {return}
	copy(disk.images[0][size-SEAL_BYTES:], seal[:])
	_, other, resealed := scan(size)
	testing.expect(t, resealed == .None && other.digest == last, "the replacement is itself a sound image")
	testing.expect_value(t, copied(size, carried, summary), Reason.Corrupt)

	// A terminal prefix stays frozen.
	_, size = load(frames)
	ended := summary
	ended.terminal.cause = .Cancelled
	testing.expect_value(t, copied(size, carried, ended), Reason.Frozen)

	// Short and interrupted transfers copy the same; a failed one publishes nothing.
	_, size = load(frames)
	disk.step, disk.interrupt = 777, true
	testing.expect_value(t, copied(size, carried, summary), Reason.None)
	disk.step, disk.interrupt = 0, false
	disk.broken_at = HEADER_BYTES+8*FRAME_BYTES
	testing.expect_value(t, copied(size, carried, summary), Reason.IO)
	disk.broken_at = 0
	probe := Cancel_Fixture{stop_at = 3}
	testing.expect_value(t, copied(size, carried, summary, cancel_fixture, &probe), Reason.Cancelled)
}

// The pin of the scan judges the successor of a window image.
@(test)
a_carried_pin_refuses_another_wave :: proc(t: ^testing.T) {
	h := win_header()
	records := [2]rs.Record{win_route(h, 2, 9, 2), win_dispatch(h, 3, win_key(h, 2, WIN_WORKER, 1, 0, 3))}
	versions := [2]u16{IMAGE_VERSION_WINDOW, IMAGE_VERSION_WINDOW}
	image, built := win_image(h, IMAGE_VERSION_WINDOW, versions[:], records[:])
	if !testing.expect(t, built) {return}
	defer delete(image)
	disk = {}
	copy(disk.images[0][:], image)
	disk.size = len(image)
	pin: Window_Pin
	header, summary, reason := validate_stream_prefixes_checked(0, u64(len(image)), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
	if !testing.expect(t, reason == .None && pin.pinned && pin.wave == 1) {return}
	Row :: struct {wave: u32, want: Reason}
	for row in ([?]Row{{1, .None}, {2, .Invalid}}) {
		next := win_dispatch(h, 4, win_key(h, 3, WIN_WORKER, row.wave, 1, 4))
		_, got := stage_append(0, 1, u64(len(image)), summary, next, disk_transfer, scanned = Scanned{header, pin})
		testing.expectf(t, got == row.want, "wave %d: %v", row.wave, got)
	}
}

@(private = "file")
Seen :: struct {calls: u64, ordered: bool}

@(private = "file")
see_revision :: proc(ctx: rawptr, revision: u64, digest: Digest, record: ^rs.Record) {
	seen := cast(^Seen)ctx
	// Revisions 2 and up, one call each, and no record in a recheck.
	seen.ordered &&= revision == seen.calls+2 && record == nil
	seen.calls += 1
}

// A recheck that nothing samples between frames reads them 32 at a time; with a
// cancel callback or an observer it stays at 16. Every frame is checked either
// way.
@(test)
a_recheck_reads_wide_blocks_only_when_nothing_samples_it :: proc(t: ^testing.T) {
	for frames in ([?]int{0, 1, 16, 17, 31, 32, 33}) {
		_, size := load(frames)
		header, summary, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer)
		if !testing.expectf(t, scanned == .None, "%d frames: %v", frames, scanned) {return}
		final: string
		if frames > 0 {
			final = string(disk.images[0][HEADER_BYTES+(frames-1)*FRAME_BYTES:HEADER_BYTES+frames*FRAME_BYTES])
		}
		last: [FRAME_BYTES]u8
		disk.reads, frame_checks = 0, 0
		reason := recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer, last = &last)
		testing.expectf(t, reason == .None, "%d frames: %v", frames, reason)
		testing.expect_value(t, disk.reads, (frames+31)/32)
		testing.expect_value(t, frame_checks, frames)
		testing.expectf(t, frames == 0 || string(last[:]) == final, "%d frames: the last frame", frames)

		probe := Cancel_Fixture{}
		last = {}
		disk.reads, frame_checks = 0, 0
		reason = recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer, cancel_fixture, &probe, last = &last)
		testing.expectf(t, reason == .None, "%d frames cancellable: %v", frames, reason)
		testing.expect_value(t, disk.reads, (frames+15)/16)
		testing.expect_value(t, frame_checks, frames)
		// Before the header, before every frame and after the last one.
		testing.expect_value(t, probe.calls, frames+2)
		testing.expectf(t, frames == 0 || string(last[:]) == final, "%d frames: the last frame", frames)

		seen := Seen{ordered = true}
		disk.reads = 0
		reason = recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer, observe = see_revision, observe_ctx = &seen)
		testing.expectf(t, reason == .None && seen.ordered && seen.calls == u64(frames), "%d frames observed: %v %v", frames, reason, seen)
		testing.expect_value(t, disk.reads, (frames+15)/16)

		// Short and interrupted transfers give the same frames.
		disk.step, disk.interrupt = 777, true
		last = {}
		frame_checks = 0
		reason = recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer, last = &last)
		testing.expectf(t, reason == .None && frame_checks == frames, "%d frames short: %v", frames, reason)
		testing.expectf(t, frames == 0 || string(last[:]) == final, "%d frames: the last frame", frames)
	}
}

// An unsampled recheck gives the hash one span for every frame, the first of a
// block included; a sampled one keeps two parts per frame.
@(test)
a_wide_recheck_hashes_each_chained_frame_in_one_update :: proc(t: ^testing.T) {
	for frames in ([?]int{0, 1, 2, RECHECK_BLOCK-1, RECHECK_BLOCK, RECHECK_BLOCK+1, MOST}) {
		_, size := load(frames)
		header, summary, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer)
		if !testing.expectf(t, scanned == .None, "%d frames: %v", frames, scanned) {return}
		frame_inputs = 0
		testing.expect_value(t, recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer), Reason.None)
		testing.expectf(t, frame_inputs == frames, "%d frames: %d updates", frames, frame_inputs)
		probe := Cancel_Fixture{}
		frame_inputs = 0
		testing.expect_value(t, recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer, cancel_fixture, &probe), Reason.None)
		testing.expectf(t, frame_inputs == 2*frames, "%d frames cancellable: %d updates", frames, frame_inputs)
	}
}

// Both sides of a block boundary are refused: the digest and the body of the
// last frame of one block and of the first of the next.
@(test)
a_wide_recheck_refuses_damage_on_both_sides_of_a_block :: proc(t: ^testing.T) {
	frames :: MOST
	for frame in ([?]int{0, 1, RECHECK_BLOCK-1, RECHECK_BLOCK}) {
		for offset in ([?]int{14, 1055, 1056, FRAME_BYTES-1}) {
			_, size := load(frames)
			header, summary, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer)
			if !testing.expect_value(t, scanned, Reason.None) {return}
			disk.images[0][HEADER_BYTES+frame*FRAME_BYTES+offset] ~= 1
			frame_checks = 0
			reason := recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer)
			testing.expectf(t, reason == .Corrupt && frame_checks == frame+1, "frame %d offset %d: %v after %d", frame, offset, reason, frame_checks)
		}
	}
}

// A defect before a failed transfer wins within a wide block too; one behind it
// is never reached.
@(test)
a_wide_recheck_keeps_the_order_of_its_failures :: proc(t: ^testing.T) {
	frames :: 33
	frame_at :: proc(i: int) -> int {return HEADER_BYTES+i*FRAME_BYTES}
	Row :: struct {corrupt, broken: int, want: Reason, checks: int}
	rows := [?]Row{
		{corrupt = frame_at(2)+20, broken = frame_at(20)+100, want = .Corrupt, checks = 3},
		{corrupt = frame_at(25)+20, broken = frame_at(20)+100, want = .IO, checks = 20},
		{broken = frame_at(32)+100, want = .IO, checks = 32},
		{corrupt = frame_at(32)+20, want = .Corrupt, checks = 33},
	}
	for row, i in rows {
		_, size := load(frames)
		header, summary, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer)
		if !testing.expect_value(t, scanned, Reason.None) {return}
		if row.corrupt != 0 {disk.images[0][row.corrupt] ~= 1}
		disk.broken_at, disk.seal_spared = row.broken, true
		frame_checks = 0
		reason := recheck_stream(0, u64(size), 0, {}, header, summary, disk_transfer)
		testing.expectf(t, reason == row.want, "row %d: %v", i, reason)
		testing.expectf(t, frame_checks == row.checks, "row %d: %d frames checked", i, frame_checks)
	}
}

// A carried copy that nothing samples between frames moves them 32 at a time, with
// a cancel callback 16, in one read and one write a block, and gives the hash one
// span for every frame. Either way the candidate holds the bytes an independent
// build makes.
@(test)
a_carried_copy_hashes_each_chained_frame_in_one_update :: proc(t: ^testing.T) {
	want, made := image_buffer(context.allocator)
	if !testing.expect(t, made) {return}
	defer free(want)
	for frames in ([?]int{0, 1, 2, 15, 16, 17, 31, 32, 33, 35}) {
		summary, size := load(frames)
		pin: Window_Pin
		header, seen, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
		if !testing.expectf(t, scanned == .None && seen == summary, "%d frames: %v", frames, scanned) {return}
		record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
		last, want_size := build(want[:], HEAD, frames+1)
		for cancellable in ([?]bool{false, true}) {
			per_read := 16 if cancellable else 32
			// Whole transfers first, then short and interrupted ones.
			for step in ([?]int{0, 777}) {
				disk.step, disk.interrupt = step, step != 0
				disk.images[1] = {}
				probe := Cancel_Fixture{}
				check: Cancel_Check
				if cancellable {check = cancel_fixture}
				record_decodes, frame_checks, frame_inputs, disk.reads, disk.writes = 0, 0, 0, 0, 0
				next, reason := stage_append(0, 1, u64(size), summary, record, disk_transfer, check, &probe, Scanned{header, pin})
				testing.expectf(t, reason == .None && next.digest == last, "%d frames: %v", frames, reason)
				testing.expectf(t, string(disk.images[1][:want_size]) == string(want[:want_size]), "%d frames: candidate bytes", frames)
				testing.expectf(t, frame_inputs == frames, "%d frames: %d updates", frames, frame_inputs)
				testing.expect_value(t, frame_checks, frames)
				testing.expect_value(t, record_decodes, 0)
				testing.expect_value(t, probe.calls, frames if cancellable else 0)
				if step == 0 {
					testing.expectf(t, disk.reads == (frames+per_read-1)/per_read, "%d frames: %d reads", frames, disk.reads)
					testing.expectf(t, disk.writes == (frames+per_read-1)/per_read, "%d frames: %d writes", frames, disk.writes)
				}
			}
			disk.step, disk.interrupt = 0, false
		}
	}
}

// A damaged byte on either side of a run or block boundary, and in the second
// half of a wide block, is refused at that frame: in its body or in its stored
// digest. The candidate holds every run of FRAME_BLOCK before it and none after,
// and a failed write of those runs is reported instead of the damage.
@(test)
a_carried_copy_refuses_damage_on_both_sides_of_a_block :: proc(t: ^testing.T) {
	frames :: 35
	frame_at :: proc(i: int) -> int {return HEADER_BYTES+i*FRAME_BYTES}
	for frame in ([?]int{0, 1, FRAME_BLOCK-1, FRAME_BLOCK, FRAME_BLOCK+4, RECHECK_BLOCK-1, RECHECK_BLOCK}) {
		for offset in ([?]int{14, 1055, 1056, FRAME_BYTES-1}) {
			summary, size := load(frames)
			pin: Window_Pin
			header, _, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
			if !testing.expect_value(t, scanned, Reason.None) {return}
			disk.images[0][frame_at(frame)+offset] ~= 1
			record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
			frame_checks, disk.writes = 0, 0
			_, reason := stage_append(0, 1, u64(size), summary, record, disk_transfer, scanned = Scanned{header, pin})
			testing.expectf(t, reason == .Corrupt && frame_checks == frame+1, "frame %d offset %d: %v after %d", frame, offset, reason, frame_checks)
			// Frames 16 to 31 leave the run before them in one write; frame 32 leaves
			// its whole block.
			testing.expectf(t, disk.writes == (1 if frame >= FRAME_BLOCK else 0), "frame %d: %d writes", frame, disk.writes)
			kept := frame - frame % FRAME_BLOCK
			testing.expectf(t, string(disk.images[1][frame_at(0):frame_at(kept)]) == string(disk.images[0][frame_at(0):frame_at(kept)]), "frame %d: checked runs", frame)
			testing.expectf(t, disk.images[1][frame_at(kept)] == 0, "frame %d: a later run", frame)
			if kept == 0 {continue}
			disk.images[1] = {}
			disk.write_broken_at = frame_at(5)
			_, reason = stage_append(0, 1, u64(size), summary, record, disk_transfer, scanned = Scanned{header, pin})
			testing.expectf(t, reason == .IO, "frame %d, failed write: %v", frame, reason)
			disk.write_broken_at = 0
		}
	}
}

// A write that stops on either side of the seam between the two runs of a wide
// block, or in the next block, is IO and leaves exactly the bytes before the stop.
@(test)
a_carried_copy_reports_a_write_cut_at_its_seams :: proc(t: ^testing.T) {
	frames :: 35
	frame_at :: proc(i: int) -> int {return HEADER_BYTES+i*FRAME_BYTES}
	for cut in ([?]int{frame_at(16)-7, frame_at(16), frame_at(16)+7, frame_at(32)+7}) {
		for step in ([?]int{0, 777}) {
			summary, size := load(frames)
			pin: Window_Pin
			header, _, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
			if !testing.expect_value(t, scanned, Reason.None) {return}
			disk.step, disk.interrupt, disk.write_broken_at = step, step != 0, cut
			record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
			next, reason := stage_append(0, 1, u64(size), summary, record, disk_transfer, scanned = Scanned{header, pin})
			testing.expectf(t, reason == .IO && next == (Summary{}), "cut %d step %d: %v", cut, step, reason)
			testing.expectf(t, string(disk.images[1][:cut]) == string(disk.images[0][:cut]), "cut %d step %d: bytes", cut, step)
			testing.expectf(t, disk.images[1][cut] == 0, "cut %d step %d: past the cut", cut, step)
			disk.step, disk.interrupt, disk.write_broken_at = 0, false, 0
		}
	}
}

// A transfer that fails inside a wide block leaves the candidate bytes the
// narrow copy leaves: every complete frame before the failure, and no later one.
@(test)
a_carried_copy_writes_what_was_checked_before_a_failed_read :: proc(t: ^testing.T) {
	frames :: 35
	frame_at :: proc(i: int) -> int {return HEADER_BYTES+i*FRAME_BYTES}
	for good in ([?]int{5, 15, 16, 17, 20, 31, 32, 33}) {
		for cancellable in ([?]bool{false, true}) {
			summary, size := load(frames)
			pin: Window_Pin
			header, _, scanned := validate_stream_prefixes_checked(0, u64(size), 0, {}, 0, nil, 0, nil, disk_transfer, pin_out = &pin)
			if !testing.expect_value(t, scanned, Reason.None) {return}
			disk.broken_at = frame_at(good)+100
			record := rs.Record{identity = HEAD.identity, expected = summary.revision, revision = summary.revision+1}
			probe := Cancel_Fixture{}
			check: Cancel_Check
			if cancellable {check = cancel_fixture}
			_, reason := stage_append(0, 1, u64(size), summary, record, disk_transfer, check, &probe, Scanned{header, pin})
			testing.expectf(t, reason == .IO, "%d good: %v", good, reason)
			testing.expectf(t, string(disk.images[1][frame_at(0):frame_at(good)]) == string(disk.images[0][frame_at(0):frame_at(good)]), "%d good: checked frames", good)
			testing.expectf(t, disk.images[1][frame_at(good)] == 0, "%d good: a later frame", good)
		}
	}
}

// The new frame and seal leave in one transfer. Short and interrupted ones
// cross their seam with the same bytes, and a failure inside the seal is IO
// with no successor.
@(test)
an_append_writes_its_new_frame_and_seal_as_one_tail :: proc(t: ^testing.T) {
	want, made := image_buffer(context.allocator)
	if !testing.expect(t, made) {return}
	defer free(want)
	for frames in ([?]int{0, 1, 15, 16, 17, 33}) {
		summary, size := load(frames)
		last, want_size := build(want[:], HEAD, frames+1)
		prefix := HEADER_BYTES+frames*FRAME_BYTES
		testing.expect_value(t, want_size, prefix+FRAME_BYTES+SEAL_BYTES)

		disk.tail_writes, disk.writes = 0, 0
		next, reason := stage(summary, size)
		testing.expectf(t, reason == .None && next.digest == last, "%d frames: %v", frames, reason)
		testing.expectf(t, disk.tail_writes == 1, "%d frames: %d tail writes", frames, disk.tail_writes)
		testing.expectf(t, disk.writes == (frames+15)/16, "%d frames: %d prefix writes", frames, disk.writes)
		testing.expectf(t, string(disk.images[1][:want_size]) == string(want[:want_size]), "%d frames: bytes", frames)

		// 777 bytes a call: the second tail transfer spans the frame and the seal.
		disk.step, disk.interrupt = 777, true
		disk.images[1] = {}
		next, reason = stage(summary, size)
		testing.expectf(t, reason == .None && next.digest == last, "%d frames short: %v", frames, reason)
		testing.expectf(t, string(disk.images[1][:want_size]) == string(want[:want_size]), "%d frames: short bytes", frames)

		disk.step, disk.interrupt = 0, false
		disk.images[1] = {}
		disk.write_broken_at = prefix+FRAME_BYTES+40
		next, reason = stage(summary, size)
		testing.expectf(t, reason == .IO && next == (Summary{}), "%d frames cut: %v", frames, reason)
		testing.expectf(t, string(disk.images[1][:disk.write_broken_at]) == string(want[:disk.write_broken_at]), "%d frames: cut bytes", frames)
		testing.expectf(t, disk.images[1][want_size-1] == 0 && disk.images[1][disk.write_broken_at] == 0, "%d frames: past the cut", frames)
		disk.write_broken_at = 0
	}
}
