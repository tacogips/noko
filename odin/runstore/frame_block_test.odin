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
	step:         int, // the most bytes of one transfer; 0 is all
	interrupt:    bool, // every other call is EINTR
	calls:        int,
	broken_at:    int, // reading this offset of the source fails with EIO; 0 is none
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
	if write {
		if at+n > IMAGE {return -1, false}
		copy(disk.images[fd][at:at+n], data[:n])
		return n, false
	}
	if fd == 0 && disk.broken_at != 0 {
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
