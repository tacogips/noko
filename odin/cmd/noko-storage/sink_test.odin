#+test
#+build darwin
package main

import "core:sync"
import "core:testing"
import storage "../../storage"

// Context whose grant channel is the test pipe on descriptor 4.
sink_ctx :: proc(dl: Deadline) -> Ctx {
	c: Ctx
	c.dl_grant = dl
	return c
}

@(test)
worker_authority_follows_the_grant_channel :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)

	{
		// Quiet and open: authority stands.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(live_deadline())
		testing.expect_value(t, authority(&c), storage.Status.Ok)
		testing.expect_value(t, authority(&c), storage.Status.Ok)
	}
	{
		// Any control byte closes authority. Probing consumes that byte, and the
		// stream stays quiet afterwards, so the first answer is the one that counts.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(live_deadline())
		b := [1]u8{1}
		testing.expect_value(t, write_all(wr, b[:], live_deadline()), IO.Ok)
		testing.expect_value(t, authority(&c), storage.Status.Cancelled)
	}
	{
		// End of stream is revocation.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(live_deadline())
		testing.expect_value(t, authority(&c), storage.Status.Ok)
		shut(&wr)
		testing.expect_value(t, authority(&c), storage.Status.Cancelled)
		testing.expect_value(t, authority(&c), storage.Status.Cancelled)
	}
	{
		// Expiry wins even on a quiet channel.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(spent_deadline())
		testing.expect_value(t, authority(&c), storage.Status.Timeout)
	}
}

@(test)
worker_get_sink_accepts_up_to_the_ceiling_exactly :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	wr, ok := open_grant_pipe()
	if !testing.expect(t, ok, "descriptor 4 is busy") {
		return
	}
	defer close_grant_pipe(&wr)

	c := sink_ctx(live_deadline())
	sink := Get_Sink {
		c    = &c,
		room = 5,
	}
	defer delete(sink.buf)
	a := [3]u8{1, 2, 3}
	b := [2]u8{4, 5}
	testing.expect(t, get_sink(&sink, nil))
	testing.expect(t, get_sink(&sink, a[:]))
	testing.expect(t, get_sink(&sink, b[:]))
	testing.expect_value(t, len(sink.buf), 5)
	testing.expect(t, !sink.over)
	testing.expect_value(t, string(sink.buf[:]), "\x01\x02\x03\x04\x05")
	// An empty chunk at the ceiling is still fine, one more byte is not.
	testing.expect(t, get_sink(&sink, nil))
	extra := [1]u8{6}
	testing.expect(t, !get_sink(&sink, extra[:]))
	testing.expect(t, sink.over)
	testing.expect_value(t, len(sink.buf), 5)
	testing.expect_value(t, sink.lost, storage.Status.Ok)
}

@(test)
worker_get_sink_refuses_a_straddling_chunk_without_partial_bytes :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	wr, ok := open_grant_pipe()
	if !testing.expect(t, ok, "descriptor 4 is busy") {
		return
	}
	defer close_grant_pipe(&wr)

	c := sink_ctx(live_deadline())
	sink := Get_Sink {
		c    = &c,
		room = 4,
	}
	defer delete(sink.buf)
	first := [3]u8{1, 2, 3}
	both := [2]u8{4, 5}
	testing.expect(t, get_sink(&sink, first[:]))
	// One byte would fit but the chunk as a whole passes the ceiling. Nothing is taken.
	testing.expect(t, !get_sink(&sink, both[:]))
	testing.expect(t, sink.over)
	testing.expect_value(t, len(sink.buf), 3)
}

@(test)
worker_get_sink_with_no_room_refuses_any_byte :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	wr, ok := open_grant_pipe()
	if !testing.expect(t, ok, "descriptor 4 is busy") {
		return
	}
	defer close_grant_pipe(&wr)

	// The ceiling of a grant that allows no bytes is zero.
	c := sink_ctx(live_deadline())
	sink := Get_Sink {
		c    = &c,
		room = storage.content_cap(storage.Grant{max_bytes = 0}),
	}
	defer delete(sink.buf)
	one := [1]u8{1}
	testing.expect(t, !get_sink(&sink, one[:]))
	testing.expect(t, sink.over)
	testing.expect_value(t, len(sink.buf), 0)

	// A grant ceiling above the global one is reduced to it.
	big := storage.content_cap(storage.Grant{max_bytes = max(int)})
	testing.expect_value(t, big, storage.MAX_CONTENT)
	huge := make([]u8, storage.MAX_CONTENT + 1)
	defer delete(huge)
	sink2 := Get_Sink {
		c    = &c,
		room = big,
	}
	defer delete(sink2.buf)
	testing.expect(t, !get_sink(&sink2, huge))
	testing.expect(t, sink2.over)
	testing.expect_value(t, len(sink2.buf), 0)
	testing.expect(t, get_sink(&sink2, huge[:storage.MAX_CONTENT]))
	testing.expect_value(t, len(sink2.buf), storage.MAX_CONTENT)
}

@(test)
worker_get_sink_stops_when_authority_closes :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)

	data := [2]u8{1, 2}
	{
		// Revocation by end of stream. Earlier bytes stay in the buffer, but the sink
		// reports the loss so the effect withholds them.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(live_deadline())
		sink := Get_Sink {
			c    = &c,
			room = 100,
		}
		defer delete(sink.buf)
		testing.expect(t, get_sink(&sink, data[:]))
		shut(&wr)
		testing.expect(t, !get_sink(&sink, data[:]))
		testing.expect_value(t, sink.lost, storage.Status.Cancelled)
		testing.expect(t, !sink.over)
		testing.expect_value(t, len(sink.buf), 2)
	}
	{
		// Control data on the channel.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(live_deadline())
		sink := Get_Sink {
			c    = &c,
			room = 100,
		}
		defer delete(sink.buf)
		b := [1]u8{0}
		testing.expect_value(t, write_all(wr, b[:], live_deadline()), IO.Ok)
		testing.expect(t, !get_sink(&sink, data[:]))
		testing.expect_value(t, sink.lost, storage.Status.Cancelled)
		testing.expect_value(t, len(sink.buf), 0)
	}
	{
		// Expiry. The loss wins over a chunk that would also pass the ceiling.
		wr, ok := open_grant_pipe()
		if !testing.expect(t, ok, "descriptor 4 is busy") {
			return
		}
		defer close_grant_pipe(&wr)
		c := sink_ctx(spent_deadline())
		sink := Get_Sink {
			c    = &c,
			room = 1,
		}
		defer delete(sink.buf)
		testing.expect(t, !get_sink(&sink, data[:]))
		testing.expect_value(t, sink.lost, storage.Status.Timeout)
		testing.expect(t, !sink.over)
		testing.expect_value(t, len(sink.buf), 0)
	}
}

@(test)
worker_inherited_descriptors_are_distinct :: proc(t: ^testing.T) {
	fds := [?]i32{i32(IN_FD), i32(OUT_FD), i32(ERR_FD), i32(DIR_FD), i32(GRANT_FD)}
	for a, i in fds {
		testing.expect(t, a >= 0)
		for b, j in fds {
			testing.expect(t, i == j || a != b)
		}
	}
}
