#+test
#+build darwin
package recordsclient

import records ".."
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Every test uses synthetic data and local socket pairs. No file, database,
// network or provider is touched. Peers are driven from the same thread
// unless a test needs a second thread, and then it joins before it checks.

@(private = "file")
raw_field :: proc(dst: ^[dynamic]u8, tag: u8, data: []u8) {
	append(dst, tag)
	n := len(data)
	append(dst, u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n))
	append(dst, ..data)
}

@(private = "file")
op_field :: proc(dst: ^[dynamic]u8, op: Op) {
	raw_field(dst, F_OP, []u8{u8(op)})
}

@(private = "file")
encoded :: proc(r: Request) -> []u8 {
	buf := make([]u8, request_size(r), context.temp_allocator)
	n := encode_request(r, buf)
	return buf[:n]
}

@(test)
request_round_trips_every_field :: proc(t: ^testing.T) {
	req := Request {
		op       = .Set,
		kind     = .Internal,
		scope    = "p1",
		key      = "noko/page-state/a\x00z",
		prefix   = "pre",
		pattern  = "日本",
		value    = `{"a":1}`,
		expected = 7,
		limit    = 100,
		offset   = 100000,
	}
	body := encoded(req)
	testing.expect_value(t, len(body), request_size(req))
	got, st := decode_request(body)
	testing.expect_value(t, st, Status.None)
	testing.expect_value(t, got, req)
	// A call with only an operation still has exactly one encoding.
	min_body := encoded(Request{op = .Get})
	testing.expect_value(t, len(min_body), 6)
}

@(test)
request_decoder_is_strict :: proc(t: ^testing.T) {
	good := encoded(Request{op = .Get, key = "k"})
	_, st := decode_request(good)
	testing.expect_value(t, st, Status.None)

	trailing := make([dynamic]u8, context.temp_allocator)
	append(&trailing, ..good)
	append(&trailing, 0)
	_, st = decode_request(trailing[:])
	testing.expect_value(t, st, Status.Protocol)

	_, st = decode_request(good[:len(good) - 1])
	testing.expect_value(t, st, Status.Protocol)

	dup := make([dynamic]u8, context.temp_allocator)
	op_field(&dup, .Get)
	raw_field(&dup, F_KEY, []u8{'k'})
	raw_field(&dup, F_KEY, []u8{'k'})
	_, st = decode_request(dup[:])
	testing.expect_value(t, st, Status.Protocol)

	order := make([dynamic]u8, context.temp_allocator)
	op_field(&order, .Get)
	raw_field(&order, F_KEY, []u8{'k'})
	raw_field(&order, F_SCOPE, []u8{'s'})
	_, st = decode_request(order[:])
	testing.expect_value(t, st, Status.Protocol)

	unknown := make([dynamic]u8, context.temp_allocator)
	op_field(&unknown, .Get)
	raw_field(&unknown, 11, []u8{1})
	_, st = decode_request(unknown[:])
	testing.expect_value(t, st, Status.Protocol)

	bad_utf8 := make([dynamic]u8, context.temp_allocator)
	op_field(&bad_utf8, .Get)
	raw_field(&bad_utf8, F_KEY, []u8{0xff})
	_, st = decode_request(bad_utf8[:])
	testing.expect_value(t, st, Status.Protocol)

	// A lone surrogate encoded as UTF-8 is not valid text.
	surrogate := make([dynamic]u8, context.temp_allocator)
	op_field(&surrogate, .Get)
	raw_field(&surrogate, F_KEY, []u8{0xed, 0xa0, 0x80})
	_, st = decode_request(surrogate[:])
	testing.expect_value(t, st, Status.Protocol)

	empty := make([dynamic]u8, context.temp_allocator)
	op_field(&empty, .Get)
	raw_field(&empty, F_KEY, []u8{})
	_, st = decode_request(empty[:])
	testing.expect_value(t, st, Status.Protocol)

	no_op := make([dynamic]u8, context.temp_allocator)
	raw_field(&no_op, F_KEY, []u8{'k'})
	_, st = decode_request(no_op[:])
	testing.expect_value(t, st, Status.Protocol)

	bad_op := make([dynamic]u8, context.temp_allocator)
	raw_field(&bad_op, F_OP, []u8{6})
	_, st = decode_request(bad_op[:])
	testing.expect_value(t, st, Status.Protocol)

	ordinary_kind := make([dynamic]u8, context.temp_allocator)
	op_field(&ordinary_kind, .Get)
	raw_field(&ordinary_kind, F_KIND, []u8{0})
	_, st = decode_request(ordinary_kind[:])
	testing.expect_value(t, st, Status.Protocol)

	zero_expected := make([dynamic]u8, context.temp_allocator)
	op_field(&zero_expected, .Set)
	raw_field(&zero_expected, F_EXPECTED, []u8{0, 0, 0, 0, 0, 0, 0, 0})
	_, st = decode_request(zero_expected[:])
	testing.expect_value(t, st, Status.Protocol)

	short_expected := make([dynamic]u8, context.temp_allocator)
	op_field(&short_expected, .Set)
	raw_field(&short_expected, F_EXPECTED, []u8{1, 2, 3})
	_, st = decode_request(short_expected[:])
	testing.expect_value(t, st, Status.Protocol)

	huge_limit := make([dynamic]u8, context.temp_allocator)
	op_field(&huge_limit, .List)
	raw_field(&huge_limit, F_LIMIT, []u8{0x80, 0, 0, 0})
	_, st = decode_request(huge_limit[:])
	testing.expect_value(t, st, Status.Protocol)

	max_limit := make([dynamic]u8, context.temp_allocator)
	op_field(&max_limit, .List)
	raw_field(&max_limit, F_LIMIT, []u8{0x7f, 0xff, 0xff, 0xff})
	got, ok_st := decode_request(max_limit[:])
	testing.expect_value(t, ok_st, Status.None)
	testing.expect_value(t, got.limit, 0x7fffffff)

	zero_limit := make([dynamic]u8, context.temp_allocator)
	op_field(&zero_limit, .List)
	raw_field(&zero_limit, F_LIMIT, []u8{0, 0, 0, 0})
	_, st = decode_request(zero_limit[:])
	testing.expect_value(t, st, Status.Protocol)

	// The length field cannot reach past the body.
	lying := []u8{F_OP, 0xff, 0xff, 0xff, 0xff, 0}
	_, st = decode_request(lying)
	testing.expect_value(t, st, Status.Protocol)
}

@(test)
header_rules_are_exact :: proc(t: ^testing.T) {
	buf: [HEADER_SIZE]u8
	encode_header(buf[:], .Request, 5, MAX_REQUEST_BODY)
	h, st := parse_header(buf[:])
	testing.expect_value(t, st, Status.None)
	testing.expect_value(t, h, Header{tag = .Request, id = 5, length = MAX_REQUEST_BODY})

	encode_header(buf[:], .Request, 5, MAX_REQUEST_BODY + 1)
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)

	encode_header(buf[:], .Reply, 5, MAX_REPLY_BODY)
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.None)
	encode_header(buf[:], .Reply, 5, MAX_REPLY_BODY + 1)
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)

	encode_header(buf[:], .Cancel, 5, 0)
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.None)
	encode_header(buf[:], .Cancel, 5, 1)
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)

	encode_header(buf[:], .Request, 0, 0)
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)

	encode_header(buf[:], .Request, 1, 0)
	buf[2] = 2
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)
	buf[2] = VERSION
	buf[0] = 'X'
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)
	buf[0] = 'R'
	buf[3] = 0
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)
	buf[3] = 4
	_, st = parse_header(buf[:])
	testing.expect_value(t, st, Status.Protocol)

	_, st = parse_header(buf[:HEADER_SIZE - 1])
	testing.expect_value(t, st, Status.Protocol)
}

@(private = "file")
sample_entries :: proc() -> [2]Entry {
	return {
		{key = "a%1", value = `{"n":1}`, created = "2026-01-01T00:00:01Z", updated = "2026-01-01T00:00:02Z", revision = 2},
		{key = "a\x00z", value = `"日本語"`, created = "c", updated = "u", revision = 9},
	}
}

@(test)
reply_round_trips_and_releases :: proc(t: ^testing.T) {
	entries := sample_entries()
	res := Result {
		exists   = true,
		live     = true,
		revision = 12,
		applied  = true,
		created  = true,
		entry    = entries[0],
		entries  = entries[:],
		more     = true,
		complete = true,
		reason   = .Bytes,
		visited  = 3,
		scanned  = 4,
		steps    = 5,
		cost     = 6,
	}
	frame, fail := reply_frame(77, .Conflict, res)
	testing.expect_value(t, fail, Status.None)
	defer delete(frame)
	h, hst := parse_header(frame[:HEADER_SIZE])
	testing.expect_value(t, hst, Status.None)
	testing.expect_value(t, h.length, len(frame) - HEADER_SIZE)
	testing.expect_value(t, h.length, reply_size(.Conflict, res))
	status, got, dfail := decode_reply(frame[HEADER_SIZE:])
	testing.expect_value(t, dfail, Status.None)
	testing.expect_value(t, status, Status.Conflict)
	testing.expect_value(t, got.revision, u64(12))
	testing.expect_value(t, got.entry, entries[0])
	testing.expect_value(t, len(got.entries), 2)
	testing.expect_value(t, got.entries[1], entries[1])
	testing.expect_value(t, got.reason, records.Reason.Bytes)
	testing.expect_value(t, got.cost, 6)
	testing.expect(t, got.exists && got.live && got.applied && got.created && got.more && got.complete)
	// The decoded strings are copies, not views of the frame.
	testing.expect(t, raw_data(got.entry.key) != raw_data(frame))
	destroy_result(&got)

	empty := status_frame(3, .Denied)
	status, got, dfail = decode_reply(empty[HEADER_SIZE:])
	testing.expect_value(t, dfail, Status.None)
	testing.expect_value(t, status, Status.Denied)
	testing.expect_value(t, got.exists, false)
}

@(test)
reply_decoder_is_strict :: proc(t: ^testing.T) {
	entries := sample_entries()
	res := Result {
		revision = 1,
		entries  = entries[:],
	}
	body := make([]u8, reply_size(.None, res))
	defer delete(body)
	encode_reply(.None, res, body)
	_, decoded, fail := decode_reply(body)
	testing.expect_value(t, fail, Status.None)
	destroy_result(&decoded)

	cases := make([dynamic][]u8, context.temp_allocator)
	short := body[:len(body) - 1]
	append(&cases, short)
	longer := make([]u8, len(body) + 1, context.temp_allocator)
	copy(longer, body)
	append(&cases, longer)
	append(&cases, []u8{})
	append(&cases, []u8{u8(Status.Protocol)}) // transport statuses never travel
	append(&cases, []u8{0, 9, 0, 0, 0, 0})
	for c in cases {
		status, got, f := decode_reply(c)
		testing.expect_value(t, f, Status.Protocol)
		testing.expect_value(t, status, Status.None)
		testing.expect_value(t, len(got.entries), 0)
	}
	bad_count := make([dynamic]u8, context.temp_allocator)
	append(&bad_count, 0)
	// One entry is announced and none follow.
	raw_field(&bad_count, RF_ENTRIES, []u8{0, 0, 0, 1})
	_, _, fail = decode_reply(bad_count[:])
	testing.expect_value(t, fail, Status.Protocol)
	zero_count := make([dynamic]u8, context.temp_allocator)
	append(&zero_count, 0)
	raw_field(&zero_count, RF_ENTRIES, []u8{0, 0, 0, 0})
	_, _, fail = decode_reply(zero_count[:])
	testing.expect_value(t, fail, Status.Protocol)
	bad_reason := make([dynamic]u8, context.temp_allocator)
	append(&bad_reason, 0)
	raw_field(&bad_reason, RF_REASON, []u8{5})
	_, _, fail = decode_reply(bad_reason[:])
	testing.expect_value(t, fail, Status.Protocol)
	bad_flags := make([dynamic]u8, context.temp_allocator)
	append(&bad_flags, 0)
	raw_field(&bad_flags, RF_FLAGS, []u8{64})
	_, _, fail = decode_reply(bad_flags[:])
	testing.expect_value(t, fail, Status.Protocol)
	huge_count := make([dynamic]u8, context.temp_allocator)
	append(&huge_count, 0)
	raw_field(&huge_count, RF_VISITED, []u8{0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff})
	_, _, fail = decode_reply(huge_count[:])
	testing.expect_value(t, fail, Status.Protocol)
}

@(test)
reply_above_the_cap_is_too_large :: proc(t: ^testing.T) {
	big := make([]u8, MAX_REPLY_BODY, context.temp_allocator)
	for &b in big {
		b = 'a'
	}
	res := Result {
		entry = {key = "k", value = string(big)},
	}
	frame, fail := reply_frame(1, .None, res)
	testing.expect_value(t, fail, Status.Too_Large)
	testing.expect(t, frame == nil)
}

@(private = "file")
Fail_Alloc :: struct {
	backing: mem.Allocator,
	limit:   int,
	count:   int,
	live:    int,
}

@(private = "file")
fail_alloc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	s := (^Fail_Alloc)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if s.count >= s.limit {
			return nil, .Out_Of_Memory
		}
		s.count += 1
		s.live += 1
		return mem.alloc_bytes(size, alignment, s.backing, loc)
	case .Free:
		if old_memory != nil {
			s.live -= 1
		}
		return nil, mem.free(old_memory, s.backing, loc)
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Query_Features}
		}
		return nil, nil
	case .Free_All, .Resize, .Resize_Non_Zeroed, .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

@(test)
reply_decode_survives_every_failed_allocation :: proc(t: ^testing.T) {
	entries := sample_entries()
	res := Result {
		revision = 4,
		entry    = entries[0],
		entries  = entries[:],
	}
	frame, fail := reply_frame(1, .None, res)
	testing.expect_value(t, fail, Status.None)
	defer delete(frame)
	finished := false
	for limit in 0 ..< 40 {
		fa := Fail_Alloc {
			backing = context.allocator,
			limit   = limit,
		}
		alloc := mem.Allocator {
			procedure = fail_alloc,
			data      = &fa,
		}
		_, got, f := decode_reply(frame[HEADER_SIZE:], alloc)
		if f == .None {
			destroy_result(&got, alloc)
			testing.expect_value(t, fa.live, 0)
			finished = true
			break
		}
		testing.expect_value(t, f, Status.Resource)
		testing.expect_value(t, fa.live, 0)
	}
	testing.expect(t, finished)
}

@(private = "file")
link_pair :: proc(t: ^testing.T) -> (a, b: Link) {
	fa, fb, st := pair()
	testing.expect_value(t, st, Status.None)
	la, sa := link_open(fa)
	lb, sb := link_open(fb)
	testing.expect_value(t, sa, Status.None)
	testing.expect_value(t, sb, Status.None)
	return la, lb
}

@(test)
link_open_refuses_standard_descriptors_and_non_sockets :: proc(t: ^testing.T) {
	_, st := link_open(2)
	testing.expect_value(t, st, Status.Invalid)
	fd := posix.open("/dev/null", {.RDWR})
	testing.expect(t, fd >= 3)
	_, st = link_open(fd)
	testing.expect_value(t, st, Status.Invalid)
	// The refused descriptor was consumed and is closed.
	testing.expect(t, posix.fcntl(fd, .GETFD) < 0)
}

@(test)
close_all_except_keeps_only_the_listed :: proc(t: ^testing.T) {
	a, b, st := pair()
	testing.expect_value(t, st, Status.None)
	c, d, st2 := pair()
	testing.expect_value(t, st2, Status.None)
	// Only a range made of these four descriptors is closed, so no
	// descriptor of the test runner can be touched.
	all := [4]int{int(a), int(b), int(c), int(d)}
	lo, hi := all[0], all[0]
	for fd in all {
		lo, hi = min(lo, fd), max(hi, fd)
	}
	if hi - lo != 3 {
		for fd in all {
			posix.close(posix.FD(fd))
		}
		return
	}
	closed := close_range_except(lo, hi + 1, []posix.FD{a, b})
	testing.expect_value(t, closed, 2)
	testing.expect(t, posix.fcntl(a, .GETFD) >= 0)
	testing.expect(t, posix.fcntl(b, .GETFD) >= 0)
	testing.expect(t, posix.fcntl(c, .GETFD) < 0)
	testing.expect(t, posix.fcntl(d, .GETFD) < 0)
	posix.close(a)
	posix.close(b)
}

@(test)
partial_header_reads_resume :: proc(t: ^testing.T) {
	a, b := link_pair(t)
	defer link_close(&a)
	defer link_close(&b)
	head: [HEADER_SIZE]u8
	encode_header(head[:], .Cancel, 42, 0)
	testing.expect_value(t, link_write(&b, head[:5], 100), Status.None)
	_, st := link_header(&a, 0)
	testing.expect_value(t, st, Status.Timeout)
	testing.expect_value(t, a.have, 5)
	testing.expect(t, link_pending(&a))
	// A second probe with no new bytes keeps the same five bytes.
	_, st = link_header(&a, 5)
	testing.expect_value(t, st, Status.Timeout)
	testing.expect_value(t, a.have, 5)
	testing.expect_value(t, link_write(&b, head[5:], 100), Status.None)
	h, st2 := link_header(&a, 100)
	testing.expect_value(t, st2, Status.None)
	testing.expect_value(t, h, Header{tag = .Cancel, id = 42, length = 0})
	link_consume(&a)
	testing.expect(t, !link_pending(&a))
}

@(test)
frame_with_a_body_reads_whole :: proc(t: ^testing.T) {
	a, b := link_pair(t)
	defer link_close(&a)
	defer link_close(&b)
	body := []u8{1, 2, 3, 4, 5, 6, 7, 8}
	testing.expect_value(t, write_frame(&b, .Request, 9, body, 100), Status.None)
	f, st := read_frame(&a, {.Request}, 100)
	testing.expect_value(t, st, Status.None)
	testing.expect_value(t, f.id, u32(9))
	testing.expect_value(t, len(f.body), 8)
	testing.expect_value(t, f.body[7], u8(8))
	destroy_frame(&f)
	// A tag the reader does not accept ends the framing.
	testing.expect_value(t, write_frame(&b, .Cancel, 9, nil, 100), Status.None)
	_, st = read_frame(&a, {.Request}, 100)
	testing.expect_value(t, st, Status.Protocol)
}

@(test)
read_reports_clean_close_and_truncation :: proc(t: ^testing.T) {
	a, b := link_pair(t)
	link_close(&b)
	_, st := read_frame(&a, {.Request}, 100)
	testing.expect_value(t, st, Status.Closed)
	link_close(&a)

	c, d := link_pair(t)
	head: [HEADER_SIZE]u8
	encode_header(head[:], .Request, 1, 10)
	testing.expect_value(t, link_write(&d, head[:], 100), Status.None)
	testing.expect_value(t, link_write(&d, []u8{1, 2, 3}, 100), Status.None)
	link_close(&d)
	_, st = read_frame(&c, {.Request}, 100)
	testing.expect_value(t, st, Status.Broken)
	link_close(&c)

	e, f := link_pair(t)
	testing.expect_value(t, link_write(&f, head[:4], 100), Status.None)
	link_close(&f)
	_, st = link_header(&e, 100)
	testing.expect_value(t, st, Status.Broken)
	link_close(&e)
}

@(test)
oversize_header_is_refused_before_allocation :: proc(t: ^testing.T) {
	a, b := link_pair(t)
	defer link_close(&a)
	defer link_close(&b)
	head: [HEADER_SIZE]u8
	encode_header(head[:], .Request, 1, 0)
	put_u32(head[8:], u32(MAX_REQUEST_BODY + 1))
	testing.expect_value(t, link_write(&b, head[:], 100), Status.None)
	fa := Fail_Alloc {
		backing = context.allocator,
		limit   = 0,
	}
	alloc := mem.Allocator {
		procedure = fail_alloc,
		data      = &fa,
	}
	_, st := read_frame(&a, {.Request}, 100, Idle{}, alloc)
	testing.expect_value(t, st, Status.Protocol)
	testing.expect_value(t, fa.count, 0)
}

@(test)
write_to_a_full_socket_times_out :: proc(t: ^testing.T) {
	a, b := link_pair(t)
	defer link_close(&a)
	defer link_close(&b)
	big := make([]u8, 4 * 1024 * 1024, context.temp_allocator)
	started := time.tick_now()
	st := link_write(&a, big, 30)
	testing.expect_value(t, st, Status.Timeout)
	testing.expect(t, time.duration_milliseconds(time.tick_since(started)) < 2000)
}

@(test)
poll_links_reports_data_hangup_and_partial_frames :: proc(t: ^testing.T) {
	a0, b0 := link_pair(t)
	a1, b1 := link_pair(t)
	a2, b2 := link_pair(t)
	defer link_close(&a0)
	defer link_close(&b0)
	defer link_close(&a1)
	defer link_close(&b1)
	defer link_close(&a2)
	defer link_close(&b2)
	links := [3]Link{a0, a1, a2}
	ready: [3]bool
	testing.expect(t, poll_links(links[:], ready[:], 0))
	testing.expect_value(t, ready, [3]bool{false, false, false})
	testing.expect_value(t, write_frame(&b1, .Cancel, 1, nil, 100), Status.None)
	testing.expect(t, poll_links(links[:], ready[:], 100))
	testing.expect_value(t, ready, [3]bool{false, true, false})
	posix.close(b2.fd)
	b2.open = false
	testing.expect(t, poll_links(links[:], ready[:], 100))
	testing.expect_value(t, ready[2], true)
	testing.expect(t, !poll_links(links[:], ready[:2], 0))
}

// Bindings used by the client tests. The workflow scope is wf-a and p1 is
// shared. Calls outside the grant never reach the socket.
@(private = "file")
shared_p1 := [1]string{"p1"}

@(private = "file")
ALL_PERMS :: Permissions{.Get, .List, .Query, .Set, .Delete, .Page}

@(private = "file")
make_client :: proc(t: ^testing.T, allowed: Permissions, timeout_ms := 200) -> (c: ^Client, peer: Link) {
	fa, fb, st := pair()
	testing.expect_value(t, st, Status.None)
	cl, cst := open(fa, Binding{workflow = "wf-a", shared = shared_p1[:], allowed = allowed}, timeout_ms)
	testing.expect_value(t, cst, Status.None)
	if cl == nil {
		testing.fail_now(t, "client did not open")
	}
	pl, pst := link_open(fb)
	testing.expect_value(t, pst, Status.None)
	return cl, pl
}

@(test)
open_checks_the_binding_and_the_socket :: proc(t: ^testing.T) {
	fa, fb, st := pair()
	testing.expect_value(t, st, Status.None)
	_, cst := open(fa, Binding{workflow = "", allowed = ALL_PERMS})
	testing.expect_value(t, cst, Status.Invalid)
	testing.expect(t, posix.fcntl(fa, .GETFD) < 0)
	_, cst = open(fb, Binding{workflow = "wf", shared = []string{"\xff"}, allowed = ALL_PERMS})
	testing.expect_value(t, cst, Status.Invalid)
	testing.expect(t, posix.fcntl(fb, .GETFD) < 0)
	fc, fd, _ := pair()
	_, cst = open(fc, Binding{workflow = "wf", allowed = ALL_PERMS}, MAX_TIMEOUT_MS + 1)
	testing.expect_value(t, cst, Status.Invalid)
	posix.close(fd)
	_, cst = open(1, Binding{workflow = "wf", allowed = ALL_PERMS})
	testing.expect_value(t, cst, Status.Invalid)
}

@(test)
client_refuses_calls_outside_the_grant_without_sending :: proc(t: ^testing.T) {
	c, peer := make_client(t, {.Get, .List, .Set})
	defer close(c)
	defer link_close(&peer)
	long_scope := strings.repeat("s", 513, context.temp_allocator)
	big_value := strings.repeat("1", records.MAX_JSON + 1, context.temp_allocator)
	cases := []struct {
		req:  Request,
		want: Status,
	} {
		{Request{op = .Delete, key = "k", expected = 1}, .Denied},
		{Request{op = .Query, pattern = "a"}, .Denied},
		{Request{op = .Get, scope = "other", key = "k"}, .Denied},
		{Request{op = .Get, kind = .Internal, key = "noko/page-state/a"}, .Denied},
		{Request{op = .Get, scope = long_scope, key = "k"}, .Bad_Scope},
		{Request{op = .Get, key = "noko/page-state/a"}, .Reserved_Key},
		{Request{op = .Get, key = "noko/gateway/a"}, .Reserved_Key},
		{Request{op = .Get, key = "  \t"}, .Bad_Key},
		{Request{op = .Get, key = "\xff"}, .Bad_Key},
		{Request{op = .List, limit = 101}, .Bad_Page},
		{Request{op = .List, offset = 100001}, .Bad_Page},
		{Request{op = .List, limit = -1}, .Bad_Page},
		{Request{op = .List, prefix = "\xff"}, .Bad_Key},
		{Request{op = .Set, key = "k", value = "\xff"}, .Bad_Value},
		{Request{op = .Set, key = "k", value = big_value}, .Too_Large},
	}
	for tc, i in cases {
		res, st := call(c, tc.req)
		testing.expectf(t, st == tc.want, "case %d got %v want %v", i, st, tc.want)
		testing.expect_value(t, res.exists, false)
	}
	testing.expect(t, !link_peer_ready(&peer))
	testing.expect(t, !broken(c))
	// A denied or malformed call never uses a request id.
	testing.expect_value(t, c.last_id, u32(0))
}

@(test)
client_refuses_oversize_requests_and_page_deletes :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	big_pattern := strings.repeat("a", MAX_REQUEST_BODY, context.temp_allocator)
	_, st := call(c, Request{op = .Query, pattern = big_pattern})
	testing.expect_value(t, st, Status.Too_Large)
	_, st = call(c, Request{op = .Delete, kind = .Internal, key = "noko/page-state/a", expected = 1})
	testing.expect_value(t, st, Status.Bad_Page)
	_, st = call(c, Request{op = .Get, kind = .Internal, key = "noko/page-state/"})
	testing.expect_value(t, st, Status.Bad_Key)
	testing.expect(t, !link_peer_ready(&peer))
}

@(test)
client_round_trip_decodes_the_reply :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	entries := sample_entries()
	frame, fail := reply_frame(1, .None, Result{exists = true, live = true, revision = 2, entry = entries[0]})
	testing.expect_value(t, fail, Status.None)
	defer delete(frame)
	testing.expect_value(t, link_write(&peer, frame, 100), Status.None)
	res, st := call(c, Request{op = .Get, key = "a%1"})
	testing.expect_value(t, st, Status.None)
	testing.expect_value(t, res.revision, u64(2))
	testing.expect_value(t, res.entry.key, "a%1")
	destroy_result(&res)
	// The peer saw one request frame with the exact typed fields.
	f, rst := read_frame(&peer, {.Request}, 100)
	testing.expect_value(t, rst, Status.None)
	testing.expect_value(t, f.id, u32(1))
	req, dst := decode_request(f.body)
	testing.expect_value(t, dst, Status.None)
	testing.expect_value(t, req, Request{op = .Get, key = "a%1"})
	destroy_frame(&f)
}

@(test)
conflict_reply_keeps_the_fence :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	frame, _ := reply_frame(1, .Conflict, Result{exists = true, live = false, revision = 5})
	defer delete(frame)
	testing.expect_value(t, link_write(&peer, frame, 100), Status.None)
	res, st := call(c, Request{op = .Set, key = "k", value = "1", expected = 4})
	testing.expect_value(t, st, Status.Conflict)
	testing.expect_value(t, res.revision, u64(5))
	testing.expect_value(t, res.exists, true)
	testing.expect_value(t, res.live, false)
	testing.expect(t, !broken(c))
}

@(test)
silent_peer_times_out_and_closes_the_channel :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS, 30)
	defer close(c)
	defer link_close(&peer)
	_, st := call(c, Request{op = .Get, key = "k"})
	testing.expect_value(t, st, Status.Timeout)
	testing.expect(t, broken(c))
	_, st = call(c, Request{op = .Get, key = "k"})
	testing.expect_value(t, st, Status.Closed)

	c2, peer2 := make_client(t, ALL_PERMS, 30)
	defer close(c2)
	defer link_close(&peer2)
	// A lost reply to a mutation is an unknown outcome, never a failure.
	_, st = call(c2, Request{op = .Set, key = "k", value = "1"})
	testing.expect_value(t, st, Status.Unknown_Outcome)
	testing.expect(t, broken(c2))
}

@(test)
peer_close_after_a_mutation_is_unknown_outcome :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	link_close(&peer)
	_, st := call(c, Request{op = .Delete, key = "k", expected = 1})
	testing.expect(t, st == .Unknown_Outcome || st == .Broken)
	testing.expect(t, broken(c))
}

@(test)
wrong_reply_id_or_body_breaks_the_channel :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	frame := status_frame(9, .None)
	testing.expect_value(t, link_write(&peer, frame[:], 100), Status.None)
	_, st := call(c, Request{op = .Get, key = "k"})
	testing.expect_value(t, st, Status.Protocol)
	testing.expect(t, broken(c))

	c2, peer2 := make_client(t, ALL_PERMS)
	defer close(c2)
	defer link_close(&peer2)
	bad := make([dynamic]u8, context.temp_allocator)
	append(&bad, 0)
	raw_field(&bad, RF_REASON, []u8{9})
	hdr: [HEADER_SIZE]u8
	encode_header(hdr[:], .Reply, 1, len(bad))
	testing.expect_value(t, link_write(&peer2, hdr[:], 100), Status.None)
	testing.expect_value(t, link_write(&peer2, bad[:], 100), Status.None)
	_, st = call(c2, Request{op = .Set, key = "k", value = "1"})
	testing.expect_value(t, st, Status.Unknown_Outcome)
	testing.expect(t, broken(c2))
}

@(test)
request_ids_are_never_reused_and_run_out :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	for i in 1 ..= 2 {
		frame := status_frame(u32(i), .None)
		testing.expect_value(t, link_write(&peer, frame[:], 100), Status.None)
		_, st := call(c, Request{op = .Head, key = "k"})
		testing.expect_value(t, st, Status.None)
	}
	testing.expect_value(t, c.last_id, u32(2))
	c.last_id = max(u32)
	_, st := call(c, Request{op = .Head, key = "k"})
	testing.expect_value(t, st, Status.Closed)
	testing.expect(t, broken(c))
}

@(test)
cancel_before_the_call_sends_nothing :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	cn := Cancel{}
	request_cancel(&cn)
	_, st := call(c, Request{op = .Set, key = "k", value = "1"}, &cn)
	testing.expect_value(t, st, Status.Cancelled)
	testing.expect(t, !link_peer_ready(&peer))
	testing.expect(t, !broken(c))
}

@(private = "file")
Peer_Run :: struct {
	link:       Link,
	cancel:     ^Cancel,
	request_id: u32,
	saw_cancel: bool,
	failed:     bool,
}

// Reads the request, asks the client to cancel, expects the Cancel frame
// for the same id, then answers with the typed Cancelled status.
@(private = "file")
peer_main :: proc(th: ^thread.Thread) {
	p := (^Peer_Run)(th.data)
	f, st := read_frame(&p.link, {.Request}, 3000)
	if st != .None {
		p.failed = true
		return
	}
	p.request_id = f.id
	destroy_frame(&f)
	request_cancel(p.cancel)
	g, st2 := read_frame(&p.link, {.Cancel}, 3000)
	if st2 != .None {
		p.failed = true
		return
	}
	p.saw_cancel = g.id == p.request_id
	destroy_frame(&g)
	frame := status_frame(p.request_id, .Cancelled)
	if link_write(&p.link, frame[:], 3000) != .None {
		p.failed = true
	}
}

@(test)
cancel_during_the_wait_sends_one_cancel_frame :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS, 3000)
	defer close(c)
	cn := Cancel{}
	run := Peer_Run {
		link   = peer,
		cancel = &cn,
	}
	th := thread.create(peer_main)
	th.data = &run
	thread.start(th)
	_, st := call(c, Request{op = .Query, pattern = "a"}, &cn)
	thread.join(th)
	thread.destroy(th)
	link_close(&run.link)
	testing.expect_value(t, st, Status.Cancelled)
	testing.expect(t, !run.failed)
	testing.expect(t, run.saw_cancel)
	testing.expect_value(t, run.request_id, u32(1))
	testing.expect(t, !broken(c))
}

@(test)
dispatch_denies_forged_authority_and_ungranted_scopes :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	base := Workflow_Call {
		op  = .Get,
		key = "k",
	}
	for name in ([]string{"kvRoot", "storeId", "owner"}) {
		in_input := base
		in_input.input = Authored {
			fields = []string{"a", name},
		}
		_, st := dispatch(c, in_input)
		testing.expectf(t, st == .Denied, "input %s got %v", name, st)
		in_config := base
		in_config.config = Authored {
			fields = []string{name},
		}
		_, st = dispatch(c, in_config)
		testing.expectf(t, st == .Denied, "config %s got %v", name, st)
	}
	// A forged field in the input is refused even when the config would win.
	shadow := base
	shadow.config = Authored {
		scope     = "p1",
		has_scope = true,
	}
	shadow.input = Authored {
		fields = []string{"kvRoot"},
	}
	_, st := dispatch(c, shadow)
	testing.expect_value(t, st, Status.Denied)
	// An ungranted scope in the shadowed input is refused as well.
	shadow.input = Authored {
		scope     = "other",
		has_scope = true,
	}
	_, st = dispatch(c, shadow)
	testing.expect_value(t, st, Status.Denied)
	// And one in the config.
	shadow.input = {}
	shadow.config.scope = "other"
	_, st = dispatch(c, shadow)
	testing.expect_value(t, st, Status.Denied)
	// An empty scope is not the workflow scope.
	shadow.config.scope = ""
	_, st = dispatch(c, shadow)
	testing.expect_value(t, st, Status.Bad_Scope)
	testing.expect(t, !link_peer_ready(&peer))
	testing.expect(t, !broken(c))
}

@(test)
dispatch_prefers_config_scope_and_stamps_no_authority :: proc(t: ^testing.T) {
	c, peer := make_client(t, ALL_PERMS)
	defer close(c)
	defer link_close(&peer)
	frame := status_frame(1, .None)
	testing.expect_value(t, link_write(&peer, frame[:], 100), Status.None)
	w := Workflow_Call {
		op     = .Get,
		key    = "k",
		input  = Authored{scope = "wf-a", has_scope = true},
		config = Authored{scope = "p1", has_scope = true},
	}
	_, st := dispatch(c, w)
	testing.expect_value(t, st, Status.None)
	f, rst := read_frame(&peer, {.Request}, 100)
	testing.expect_value(t, rst, Status.None)
	req, dst := decode_request(f.body)
	testing.expect_value(t, dst, Status.None)
	testing.expect_value(t, req.scope, "p1")
	testing.expect_value(t, req.key, "k")
	destroy_frame(&f)
	// The workflow scope by itself is sent when no scope is authored.
	frame2 := status_frame(2, .None)
	testing.expect_value(t, link_write(&peer, frame2[:], 100), Status.None)
	_, st = dispatch(c, Workflow_Call{op = .Get, key = "k"})
	testing.expect_value(t, st, Status.None)
	g, gst := read_frame(&peer, {.Request}, 100)
	testing.expect_value(t, gst, Status.None)
	req2, _ := decode_request(g.body)
	testing.expect_value(t, req2.scope, "")
	destroy_frame(&g)
}

@(test)
two_clients_have_separate_ids_and_state :: proc(t: ^testing.T) {
	c1, p1 := make_client(t, ALL_PERMS)
	c2, p2 := make_client(t, {.Get})
	defer close(c1)
	defer close(c2)
	defer link_close(&p1)
	defer link_close(&p2)
	f1 := status_frame(1, .None)
	testing.expect_value(t, link_write(&p1, f1[:], 100), Status.None)
	_, st := call(c1, Request{op = .Head, key = "k"})
	testing.expect_value(t, st, Status.None)
	_, st = call(c2, Request{op = .Set, key = "k", value = "1"})
	testing.expect_value(t, st, Status.Denied)
	testing.expect_value(t, c1.last_id, u32(1))
	testing.expect_value(t, c2.last_id, u32(0))
	testing.expect(t, !link_peer_ready(&p2))
}
