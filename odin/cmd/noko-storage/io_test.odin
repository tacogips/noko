#+test
#+build darwin
package main

import "core:sync"
import "core:testing"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

@(test)
worker_read_full_reads_exact_bytes_and_leaves_the_rest :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)

	data := [5]u8{1, 2, 3, 4, 5}
	testing.expect_value(t, write_all(wr, data[:], live_deadline()), IO.Ok)
	head: [3]u8
	testing.expect_value(t, read_full(rd, head[:], live_deadline()), IO.Ok)
	testing.expect(t, head == [3]u8{1, 2, 3})
	tail: [2]u8
	testing.expect_value(t, read_full(rd, tail[:], live_deadline()), IO.Ok)
	testing.expect(t, tail == [2]u8{4, 5})
}

@(test)
worker_read_full_reports_eof_timeout_and_failure :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)

	buf: [4]u8
	// Open and quiet: the wait ends at the deadline.
	testing.expect_value(t, read_full(rd, buf[:], short_deadline()), IO.Timeout)
	// Nothing to read is trivially complete.
	testing.expect_value(t, read_full(rd, nil, spent_deadline()), IO.Ok)
	// A closed stream with a short body is end of stream, never a partial success.
	two := [2]u8{9, 9}
	testing.expect_value(t, write_all(wr, two[:], live_deadline()), IO.Ok)
	shut(&wr)
	testing.expect_value(t, read_full(rd, buf[:], live_deadline()), IO.Eof)
	// An invalid descriptor is a failure.
	testing.expect_value(t, read_full(-1, buf[:], live_deadline()), IO.Failed)
}

@(test)
worker_expired_deadline_consumes_nothing :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)

	one := [1]u8{7}
	testing.expect_value(t, write_all(wr, one[:], live_deadline()), IO.Ok)
	got: [1]u8
	testing.expect_value(t, read_full(rd, got[:], spent_deadline()), IO.Timeout)
	testing.expect_value(t, got[0], u8(0))
	testing.expect_value(t, read_full(rd, got[:], live_deadline()), IO.Ok)
	testing.expect_value(t, got[0], u8(7))
	// A spent deadline also refuses to write.
	testing.expect_value(t, write_all(wr, one[:], spent_deadline()), IO.Timeout)
}

@(test)
worker_write_all_times_out_on_a_full_pipe :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)
	if !testing.expect(t, set_nonblocking(wr)) {
		return
	}

	chunk: [4096]u8
	filled := false
	// Large writes first, then single bytes so no slack is left in the pipe.
	for size in ([2]uint{len(chunk), 1}) {
		filled = false
		for _ in 0 ..< 1 << 20 {
			if objectfs.sys_write(wr, &chunk[0], size) < 0 {
				filled = true
				break
			}
		}
		if !filled {
			break
		}
	}
	if !testing.expect(t, filled, "pipe never filled") {
		return
	}
	// The writer must not block forever on a reader that never drains.
	testing.expect_value(t, write_all(wr, chunk[:1], short_deadline()), IO.Timeout)
	testing.expect_value(t, write_all(wr, nil, short_deadline()), IO.Ok)
	testing.expect_value(t, write_all(-1, chunk[:1], live_deadline()), IO.Failed)
}

@(test)
worker_set_nonblocking_rejects_a_bad_descriptor :: proc(t: ^testing.T) {
	testing.expect(t, !set_nonblocking(-1))
}

@(test)
worker_read_frame_returns_the_whole_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)

	frame := storage.encode_start(storage.Start_Frame{attempt = 9, go = true})
	defer delete(frame)
	testing.expect_value(t, write_all(wr, frame, live_deadline()), IO.Ok)
	got, st := read_frame(rd, live_deadline(), false)
	defer delete(got)
	testing.expect_value(t, st, storage.Status.Ok)
	testing.expect_value(t, string(got), string(frame))
	sf, err := storage.decode_start(got)
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, sf.attempt, u64(9))
	testing.expect(t, sf.go)
}

@(test)
worker_read_frame_stops_at_the_frame_boundary :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)

	first := storage.encode_start(storage.Start_Frame{attempt = 1, go = true})
	second := storage.encode_start(storage.Start_Frame{attempt = 2, go = false})
	defer delete(first)
	defer delete(second)
	testing.expect_value(t, write_all(wr, first, live_deadline()), IO.Ok)
	testing.expect_value(t, write_all(wr, second, live_deadline()), IO.Ok)

	a, sta := read_frame(rd, live_deadline(), false)
	defer delete(a)
	testing.expect_value(t, sta, storage.Status.Ok)
	testing.expect_value(t, string(a), string(first))
	// The next frame was not consumed.
	b, stb := read_frame(rd, live_deadline(), false)
	defer delete(b)
	testing.expect_value(t, stb, storage.Status.Ok)
	testing.expect_value(t, string(b), string(second))
}

@(test)
worker_read_frame_to_eof_accepts_only_a_single_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	frame := storage.encode_start(storage.Start_Frame{attempt = 5, go = true})
	defer delete(frame)

	{
		// A frame followed by end of stream is accepted.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		testing.expect_value(t, write_all(wr, frame, live_deadline()), IO.Ok)
		shut(&wr)
		got, st := read_frame(rd, live_deadline(), true)
		testing.expect_value(t, st, storage.Status.Ok)
		testing.expect_value(t, string(got), string(frame))
		delete(got)
	}
	{
		// One trailing byte is a protocol failure and returns nothing.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		testing.expect_value(t, write_all(wr, frame, live_deadline()), IO.Ok)
		extra := [1]u8{0}
		testing.expect_value(t, write_all(wr, extra[:], live_deadline()), IO.Ok)
		got, st := read_frame(rd, live_deadline(), true)
		testing.expect_value(t, st, storage.Status.Protocol)
		testing.expect(t, got == nil)
	}
	{
		// A second whole frame is also rejected.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		testing.expect_value(t, write_all(wr, frame, live_deadline()), IO.Ok)
		testing.expect_value(t, write_all(wr, frame, live_deadline()), IO.Ok)
		got, st := read_frame(rd, live_deadline(), true)
		testing.expect_value(t, st, storage.Status.Protocol)
		testing.expect(t, got == nil)
	}
	{
		// A stream that never ends cannot be accepted. The wait is bounded.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		testing.expect_value(t, write_all(wr, frame, live_deadline()), IO.Ok)
		got, st := read_frame(rd, short_deadline(), true)
		testing.expect_value(t, st, storage.Status.Timeout)
		testing.expect(t, got == nil)
	}
}

@(test)
worker_read_frame_maps_stream_failures :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)

	{
		// Closed before any header: cancellation.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		shut(&wr)
		got, st := read_frame(rd, live_deadline(), false)
		testing.expect_value(t, st, storage.Status.Cancelled)
		testing.expect(t, got == nil)
	}
	{
		// Quiet and open: timeout.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		got, st := read_frame(rd, short_deadline(), false)
		testing.expect_value(t, st, storage.Status.Timeout)
		testing.expect(t, got == nil)
	}
	{
		// A declared body that never fully arrives is a protocol failure.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		part := [7]u8{0, 0, 0, 10, 1, 1, 0}
		testing.expect_value(t, write_all(wr, part[:], live_deadline()), IO.Ok)
		shut(&wr)
		got, st := read_frame(rd, live_deadline(), false)
		testing.expect_value(t, st, storage.Status.Protocol)
		testing.expect(t, got == nil)
	}
	{
		// A declared body that stalls is a timeout.
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		part := [7]u8{0, 0, 0, 10, 1, 1, 0}
		testing.expect_value(t, write_all(wr, part[:], live_deadline()), IO.Ok)
		got, st := read_frame(rd, short_deadline(), false)
		testing.expect_value(t, st, storage.Status.Timeout)
		testing.expect(t, got == nil)
	}
	{
		// A bad descriptor is an unavailable worker channel.
		got, st := read_frame(-1, live_deadline(), false)
		testing.expect_value(t, st, storage.Status.Unavailable)
		testing.expect(t, got == nil)
	}
}

@(test)
worker_read_frame_refuses_bad_lengths_before_reading_a_body :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)

	// Zero, one, and one past the cap. Only the header is ever sent, so a reader that
	// tried to read or allocate the declared body would time out instead.
	headers := [3][4]u8{{0, 0, 0, 0}, {0, 0, 0, 1}, {0, 0x20, 0, 1}}
	for h in headers {
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		hdr := h
		testing.expect_value(t, write_all(wr, hdr[:], live_deadline()), IO.Ok)
		got, st := read_frame(rd, live_deadline(), false)
		testing.expect_value(t, st, storage.Status.Protocol)
		testing.expect(t, got == nil)
		shut(&rd)
		shut(&wr)
	}
	// A huge declared length is refused too.
	{
		rd, wr, ok := test_pipe()
		if !testing.expect(t, ok) {
			return
		}
		defer shut(&rd)
		defer shut(&wr)
		hdr := [4]u8{0xff, 0xff, 0xff, 0xff}
		testing.expect_value(t, write_all(wr, hdr[:], live_deadline()), IO.Ok)
		got, st := read_frame(rd, live_deadline(), false)
		testing.expect_value(t, st, storage.Status.Protocol)
		testing.expect(t, got == nil)
	}
}
