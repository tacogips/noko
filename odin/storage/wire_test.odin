#+test
package storage

// Wire, cursor and page tests. See docs/migration/noko-storage-soko.md.
// Exact byte layouts are written out by hand so a codec change cannot hide behind itself.

import "core:testing"

wt_set_len :: proc(f: []u8) {
	n := len(f) - FRAME_HEADER
	f[0] = u8(n >> 24)
	f[1] = u8(n >> 16)
	f[2] = u8(n >> 8)
	f[3] = u8(n)
}

// A copy of `f[:n]` with `extra` appended and a consistent length header.
wt_resized :: proc(f: []u8, n: int, extra: int) -> []u8 {
	out := make([]u8, n + extra)
	copy(out, f[:n])
	wt_set_len(out)
	return out
}

wt_same :: proc(a, b: []u8) -> bool {
	return string(a) == string(b)
}

wt_text :: proc(n: int) -> []u8 {
	out := make([]u8, n)
	for i in 0 ..< n {
		out[i] = 'a'
	}
	return out
}

wt_grant :: proc() -> Grant_Frame {
	return Grant_Frame {
		grant = Grant{bucket = "b", prefix = "a/", verbs = {.Put, .Get}, max_bytes = 10, owner = 7, generation = 3, live = true},
		dir_dev = 1,
		dir_ino = 2,
		deadline_ns = 5,
	}
}

wt_binding :: proc() -> Binding {
	return Binding{dir_dev = 1, dir_ino = 2, owner = 7, generation = 3, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 10}
}

@(test)
wire_grant_exact_bytes_and_roundtrip :: proc(t: ^testing.T) {
	frame := encode_grant(wt_grant())
	defer delete(frame)
	expected := [?]u8 {
		0, 0, 0, 58, 1, 1,
		0, 1, 'b',
		0, 2, 'a', '/',
		3,
		0, 0, 0, 0, 0, 0, 0, 10,
		0, 0, 0, 0, 0, 0, 0, 7,
		0, 0, 0, 0, 0, 0, 0, 3,
		0, 0, 0, 0, 0, 0, 0, 1,
		0, 0, 0, 0, 0, 0, 0, 2,
		0, 0, 0, 0, 0, 0, 0, 5,
	}
	testing.expect(t, wt_same(frame, expected[:]), "grant bytes")
	f, err := decode_grant(frame)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, f.grant.bucket, "b")
	testing.expect_value(t, f.grant.prefix, "a/")
	testing.expect_value(t, f.grant.verbs, Verbs{.Put, .Get})
	testing.expect_value(t, f.grant.max_bytes, 10)
	testing.expect_value(t, f.grant.owner, u64(7))
	testing.expect_value(t, f.grant.generation, u64(3))
	testing.expect_value(t, f.dir_dev, u64(1))
	testing.expect_value(t, f.dir_ino, u64(2))
	testing.expect_value(t, f.deadline_ns, u64(5))
	testing.expect(t, f.grant.live)
}

@(test)
wire_grant_encode_refuses_bad_fields :: proc(t: ^testing.T) {
	g := wt_grant()
	g.grant.max_bytes = -1
	testing.expect(t, encode_grant(g) == nil)
	long := wt_text(MAX_NAME + 1)
	defer delete(long)
	g = wt_grant()
	g.grant.bucket = string(long)
	testing.expect(t, encode_grant(g) == nil)
	g = wt_grant()
	g.grant.prefix = string(long)
	testing.expect(t, encode_grant(g) == nil)
	// The name ceiling itself is accepted by the codec. Names are judged elsewhere.
	g = wt_grant()
	g.grant.bucket = string(long[:MAX_NAME])
	frame := encode_grant(g)
	testing.expect(t, frame != nil)
	delete(frame)
}

@(test)
wire_grant_rejects_every_malformation :: proc(t: ^testing.T) {
	frame := encode_grant(wt_grant())
	defer delete(frame)
	for n in 0 ..< len(frame) {
		_, err := decode_grant(frame[:n])
		testing.expect(t, err != .None, "outer truncation")
	}
	// Truncation with a header that agrees with the short length.
	for n in FRAME_HEADER + 2 ..< len(frame) {
		cut := wt_resized(frame, n, 0)
		_, err := decode_grant(cut)
		testing.expect(t, err != .None, "inner truncation")
		delete(cut)
	}
	// One byte after the frame and one byte inside the declared body.
	outer := make([]u8, len(frame) + 1)
	copy(outer, frame)
	_, oerr := decode_grant(outer)
	testing.expect_value(t, oerr, Wire_Error.Trailing)
	delete(outer)
	inner := wt_resized(frame, len(frame), 1)
	_, ierr := decode_grant(inner)
	testing.expect_value(t, ierr, Wire_Error.Trailing)
	delete(inner)

	mutate :: proc(t: ^testing.T, frame: []u8, at: int, to: u8, want: Wire_Error) {
		c := wt_resized(frame, len(frame), 0)
		defer delete(c)
		c[at] = to
		_, err := decode_grant(c)
		testing.expect_value(t, err, want)
	}
	mutate(t, frame, 4, 2, .Bad_Version)
	mutate(t, frame, 4, 0, .Bad_Version)
	mutate(t, frame, 5, 2, .Bad_Kind)
	mutate(t, frame, 5, 0, .Bad_Kind)
	mutate(t, frame, 13, 0x20, .Bad_Field) // a verb bit past delete
	mutate(t, frame, 13, 0x80, .Bad_Field)
	mutate(t, frame, 14, 0x80, .Bad_Field) // a ceiling above the largest int
	// A string length beyond the field ceiling or the frame.
	mutate(t, frame, 6, 0x04, .Bad_Field)
	mutate(t, frame, 6, 0xff, .Bad_Field)
}

@(test)
wire_frame_header_bounds :: proc(t: ^testing.T) {
	good := [?]struct {
		h: [4]u8,
		n: int,
	}{{{0, 0, 0, 2}, 2}, {{0, 0, 0, 58}, 58}, {{0, 0x1f, 0xff, 0xff}, FRAME_MAX - 1}, {{0, 0x20, 0, 0}, FRAME_MAX}}
	for g in good {
		h := g.h
		n, ok := frame_body_length(h[:])
		testing.expect(t, ok)
		testing.expect_value(t, n, g.n)
	}
	bad := [?][4]u8{{0, 0, 0, 0}, {0, 0, 0, 1}, {0, 0x20, 0, 1}, {0, 0x21, 0, 0}, {1, 0, 0, 0}, {0xff, 0xff, 0xff, 0xff}}
	for b in bad {
		h := b
		_, ok := frame_body_length(h[:])
		testing.expect(t, !ok)
	}
	short := [3]u8{0, 0, 2}
	_, sok := frame_body_length(short[:])
	testing.expect(t, !sok)
	long := [5]u8{0, 0, 0, 2, 0}
	_, lok := frame_body_length(long[:])
	testing.expect(t, !lok)
	// A header that exceeds the cap is a length error even when the data is short.
	over := [8]u8{0, 0x20, 0, 1, 1, 2, 0, 0}
	_, err := decode_start(over[:])
	testing.expect_value(t, err, Wire_Error.Bad_Length)
}

@(test)
wire_request_exact_bytes_and_roundtrip :: proc(t: ^testing.T) {
	payload := [?]u8{'x', 'y', 'z'}
	f := Request_Frame {
		attempt = 9,
		req = Request{bucket = "b", name = "a/x", verb = .Put, length = 3, owner = 7, generation = 3},
		payload = payload[:],
	}
	frame := encode_request(f)
	defer delete(frame)
	expected := [?]u8 {
		0, 0, 0, 52, 1, 2,
		0, 0, 0, 0, 0, 0, 0, 9,
		0, 0, 0, 0, 0, 0, 0, 7,
		0, 0, 0, 0, 0, 0, 0, 3,
		0,
		0, 0, 0, 3,
		0, 0, 0, 0,
		0, 1, 'b',
		0, 3, 'a', '/', 'x',
		0, 0,
		0, 0, 0, 3,
		'x', 'y', 'z',
	}
	testing.expect(t, wt_same(frame, expected[:]), "request bytes")
	got, err := decode_request(frame)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, got.attempt, u64(9))
	testing.expect_value(t, got.req.verb, Verb.Put)
	testing.expect_value(t, got.req.name, "a/x")
	testing.expect_value(t, got.req.bucket, "b")
	testing.expect_value(t, got.req.length, 3)
	testing.expect(t, wt_same(got.payload, payload[:]))
	for n in 0 ..< len(frame) {
		_, terr := decode_request(frame[:n])
		testing.expect(t, terr != .None, "outer truncation")
	}
	for n in FRAME_HEADER + 2 ..< len(frame) {
		cut := wt_resized(frame, n, 0)
		_, cerr := decode_request(cut)
		testing.expect(t, cerr != .None, "inner truncation")
		delete(cut)
	}
	extra := wt_resized(frame, len(frame), 1)
	defer delete(extra)
	_, xerr := decode_request(extra)
	testing.expect_value(t, xerr, Wire_Error.Trailing)
}

@(test)
wire_request_content_limits_are_exact :: proc(t: ^testing.T) {
	body := make([]u8, MAX_CONTENT + 1)
	defer delete(body)
	for i in 0 ..< len(body) {
		body[i] = u8(i)
	}
	exact := Request_Frame {
		attempt = 1,
		req = Request{bucket = "b", name = "a/x", verb = .Put, length = MAX_CONTENT, owner = 7, generation = 3},
		payload = body[:MAX_CONTENT],
	}
	frame := encode_request(exact)
	testing.expect(t, frame != nil)
	got, err := decode_request(frame)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, len(got.payload), MAX_CONTENT)
	testing.expect(t, wt_same(got.payload, body[:MAX_CONTENT]))
	delete(frame)

	over := exact
	over.payload = body[:]
	over.req.length = MAX_CONTENT + 1
	testing.expect(t, encode_request(over) == nil, "limit plus one")

	// Fields at and over their ceilings.
	r := Request_Frame {
		attempt = 1,
		req = Request{bucket = "b", name = "a/", verb = .List, limit = MAX_PAGE, owner = 7, generation = 3},
	}
	ok := encode_request(r)
	testing.expect(t, ok != nil)
	delete(ok)
	r.req.limit = MAX_PAGE + 1
	testing.expect(t, encode_request(r) == nil)
	r.req.limit = -1
	testing.expect(t, encode_request(r) == nil)
	r.req.limit = 1
	long := wt_text(CURSOR_MAX + 1)
	defer delete(long)
	r.cursor = string(long[:CURSOR_MAX])
	maxed := encode_request(r)
	testing.expect(t, maxed != nil)
	delete(maxed)
	r.cursor = string(long)
	testing.expect(t, encode_request(r) == nil)
	r.cursor = ""
	r.req.name = string(long[:MAX_NAME + 1])
	testing.expect(t, encode_request(r) == nil)
	r.req.name = "a/"
	r.req.length = -1
	testing.expect(t, encode_request(r) == nil)
}

@(test)
wire_request_rejects_inconsistent_fields :: proc(t: ^testing.T) {
	one := [?]u8{'q'}
	// Payload and declared length must agree and belong to put alone.
	cases := [?]Request_Frame {
		{attempt = 1, req = Request{bucket = "b", name = "a/x", verb = .Put, length = 3, owner = 7, generation = 3}, payload = one[:]},
		{attempt = 1, req = Request{bucket = "b", name = "a/x", verb = .Put, length = 0, owner = 7, generation = 3}, payload = one[:]},
		{attempt = 1, req = Request{bucket = "b", name = "a/x", verb = .Get, owner = 7, generation = 3}, payload = one[:]},
		{attempt = 1, req = Request{bucket = "b", name = "a/x", verb = .Get, owner = 7, generation = 3}, cursor = "c"},
		{attempt = 1, req = Request{bucket = "b", name = "a/x", verb = .Delete, owner = 7, generation = 3}, cursor = "c"},
	}
	for c in cases {
		frame := encode_request(c)
		_, err := decode_request(frame)
		testing.expect_value(t, err, Wire_Error.Bad_Field)
		delete(frame)
	}
	base := encode_request(Request_Frame{attempt = 1, req = Request{bucket = "b", name = "a/", verb = .List, limit = 1, owner = 7, generation = 3}})
	defer delete(base)
	mutate :: proc(t: ^testing.T, frame: []u8, at: int, to: u8) {
		c := wt_resized(frame, len(frame), 0)
		defer delete(c)
		c[at] = to
		_, err := decode_request(c)
		testing.expect_value(t, err, Wire_Error.Bad_Field)
	}
	mutate(t, base, 30, 5) // unknown verb
	mutate(t, base, 30, 0xff)
	mutate(t, base, 31, 0x7f) // length above the content ceiling
	mutate(t, base, 35, 0x01) // limit above the page ceiling
	mutate(t, base, 38, 101)
}

@(test)
wire_start_frame_exact :: proc(t: ^testing.T) {
	frame := encode_start(Start_Frame{attempt = 9, go = true})
	defer delete(frame)
	expected := [?]u8{0, 0, 0, 11, 1, 3, 0, 0, 0, 0, 0, 0, 0, 9, 1}
	testing.expect(t, wt_same(frame, expected[:]))
	f, err := decode_start(frame)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, f.attempt, u64(9))
	testing.expect(t, f.go)
	refuse := encode_start(Start_Frame{attempt = 9})
	defer delete(refuse)
	g, gerr := decode_start(refuse)
	testing.expect_value(t, gerr, Wire_Error.None)
	testing.expect(t, !g.go)
	for n in 0 ..< len(frame) {
		_, terr := decode_start(frame[:n])
		testing.expect(t, terr != .None)
	}
	bad := wt_resized(frame, len(frame), 0)
	defer delete(bad)
	bad[len(bad) - 1] = 2
	_, berr := decode_start(bad)
	testing.expect_value(t, berr, Wire_Error.Bad_Field)
	extra := wt_resized(frame, len(frame), 1)
	defer delete(extra)
	_, xerr := decode_start(extra)
	testing.expect_value(t, xerr, Wire_Error.Trailing)
	// Another kind is never a start.
	_, kerr := decode_grant(frame)
	testing.expect_value(t, kerr, Wire_Error.Bad_Kind)
}

@(test)
wire_reply_exact_bytes_and_binding :: proc(t: ^testing.T) {
	head := Reply {
		attempt    = 9,
		generation = 3,
		verb       = .Head,
		target     = "a/x",
		status     = .Ok,
		size       = 3,
		etag       = "e1",
	}
	frame := encode_reply(head)
	defer delete(frame)
	expected := [?]u8 {
		0, 0, 0, 37, 1, 4,
		0, 0, 0, 0, 0, 0, 0, 9,
		0, 0, 0, 0, 0, 0, 0, 3,
		2,
		0, 3, 'a', '/', 'x',
		0,
		0, 0, 0, 0, 0, 0, 0, 3,
		0, 2, 'e', '1',
	}
	testing.expect(t, wt_same(frame, expected[:]), "head reply bytes")
	want := Expect{attempt = 9, generation = 3, verb = .Head, target = "a/x"}
	rep, err := decode_reply(frame, want)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, rep.size, u64(3))
	testing.expect_value(t, rep.etag, "e1")
	testing.expect_value(t, rep.status, Status.Ok)

	// Each binding field is swapped on its own.
	swaps := [?]Expect {
		{attempt = 10, generation = 3, verb = .Head, target = "a/x"},
		{attempt = 9, generation = 4, verb = .Head, target = "a/x"},
		{attempt = 9, generation = 3, verb = .Get, target = "a/x"},
		{attempt = 9, generation = 3, verb = .Head, target = "a/y"},
		{attempt = 9, generation = 3, verb = .Head, target = "a/"},
		{attempt = 9, generation = 3, verb = .Head, target = "a/xx"},
	}
	for s in swaps {
		_, serr := decode_reply(frame, s)
		testing.expect_value(t, serr, Wire_Error.Mismatch)
	}
	// A failure reply is bound the same way.
	failed := encode_reply(Reply{attempt = 9, generation = 3, verb = .Head, target = "a/x", status = .Denied})
	defer delete(failed)
	_, ferr := decode_reply(failed, Expect{attempt = 8, generation = 3, verb = .Head, target = "a/x"})
	testing.expect_value(t, ferr, Wire_Error.Mismatch)
	_, gerr := decode_reply(failed, want)
	testing.expect_value(t, gerr, Wire_Error.None)

	for n in 0 ..< len(frame) {
		_, terr := decode_reply(frame[:n], want)
		testing.expect(t, terr != .None, "outer truncation")
	}
	for n in FRAME_HEADER + 2 ..< len(frame) {
		cut := wt_resized(frame, n, 0)
		_, cerr := decode_reply(cut, want)
		testing.expect(t, cerr != .None, "inner truncation")
		delete(cut)
	}
	extra := wt_resized(frame, len(frame), 1)
	defer delete(extra)
	_, xerr := decode_reply(extra, want)
	testing.expect_value(t, xerr, Wire_Error.Trailing)
}

@(test)
wire_reply_failure_shape_and_causes :: proc(t: ^testing.T) {
	want := Expect{attempt = 9, generation = 3, verb = .Delete, target = "a/x"}
	frame := encode_reply(Reply{attempt = 9, generation = 3, verb = .Delete, target = "a/x", status = .Cleanup_Failed, cause = .Storage})
	defer delete(frame)
	expected := [?]u8 {
		0, 0, 0, 26, 1, 4,
		0, 0, 0, 0, 0, 0, 0, 9,
		0, 0, 0, 0, 0, 0, 0, 3,
		4,
		0, 3, 'a', '/', 'x',
		10, 9,
	}
	testing.expect(t, wt_same(frame, expected[:]), "failure reply bytes")
	rep, err := decode_reply(frame, want)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, rep.status, Status.Cleanup_Failed)
	testing.expect_value(t, rep.cause, Status.Storage)

	// A cause belongs to cleanup failure and unknown mutation alone, and is then required.
	for s in Status {
		if s == .Ok {
			continue
		}
		with_cause := encode_reply(Reply{attempt = 9, generation = 3, verb = .Delete, target = "a/x", status = s, cause = .Cancelled})
		_, cerr := decode_reply(with_cause, want)
		allowed := s == .Cleanup_Failed || s == .Unknown_Mutation
		testing.expect_value(t, cerr, allowed ? Wire_Error.None : Wire_Error.Bad_Field)
		delete(with_cause)
		bare := encode_reply(Reply{attempt = 9, generation = 3, verb = .Delete, target = "a/x", status = s})
		_, berr := decode_reply(bare, want)
		testing.expect_value(t, berr, allowed ? Wire_Error.Bad_Field : Wire_Error.None)
		delete(bare)
	}
	// Unknown status and cause bytes.
	bad := wt_resized(frame, len(frame), 0)
	defer delete(bad)
	bad[len(bad) - 2] = 12
	_, serr := decode_reply(bad, want)
	testing.expect_value(t, serr, Wire_Error.Bad_Field)
	bad[len(bad) - 2] = 10
	bad[len(bad) - 1] = 12
	_, cerr := decode_reply(bad, want)
	testing.expect_value(t, cerr, Wire_Error.Bad_Field)
}

@(test)
wire_reply_payload_bounds :: proc(t: ^testing.T) {
	// Etags are required, bounded and checked on both sides.
	put := Reply{attempt = 1, generation = 3, verb = .Put, target = "a/x", status = .Ok, size = 1, etag = ""}
	frame := encode_reply(put)
	_, err := decode_reply(frame, Expect{attempt = 1, generation = 3, verb = .Put, target = "a/x"})
	testing.expect_value(t, err, Wire_Error.Bad_Field)
	delete(frame)
	tag := wt_text(ETAG_MAX + 1)
	defer delete(tag)
	put.etag = string(tag)
	testing.expect(t, encode_reply(put) == nil)
	put.etag = string(tag[:ETAG_MAX])
	maxed := encode_reply(put)
	testing.expect(t, maxed != nil)
	delete(maxed)

	// Get carries exact bytes up to the content ceiling.
	body := make([]u8, MAX_CONTENT + 1)
	defer delete(body)
	for i in 0 ..< len(body) {
		body[i] = u8(i * 7)
	}
	get := Reply{attempt = 1, generation = 3, verb = .Get, target = "a/x", status = .Ok, data = body[:MAX_CONTENT]}
	gframe := encode_reply(get)
	testing.expect(t, gframe != nil)
	got, gerr := decode_reply(gframe, Expect{attempt = 1, generation = 3, verb = .Get, target = "a/x"})
	testing.expect_value(t, gerr, Wire_Error.None)
	testing.expect(t, wt_same(got.data, body[:MAX_CONTENT]))
	testing.expect_value(t, got.size, u64(MAX_CONTENT))
	delete(gframe)
	get.data = body[:]
	testing.expect(t, encode_reply(get) == nil, "get limit plus one")
	get.data = nil
	eframe := encode_reply(get)
	egot, eerr := decode_reply(eframe, Expect{attempt = 1, generation = 3, verb = .Get, target = "a/x"})
	testing.expect_value(t, eerr, Wire_Error.None)
	testing.expect_value(t, len(egot.data), 0)
	delete(eframe)

	// Delete has no fields after the status.
	del := encode_reply(Reply{attempt = 1, generation = 3, verb = .Delete, target = "a/x", status = .Ok})
	_, derr := decode_reply(del, Expect{attempt = 1, generation = 3, verb = .Delete, target = "a/x"})
	testing.expect_value(t, derr, Wire_Error.None)
	delete(del)
}

@(test)
wire_reply_list_roundtrip_and_bounds :: proc(t: ^testing.T) {
	want := Expect{attempt = 4, generation = 3, verb = .List, target = "a/"}
	rows := [?]Entry{{key = "a/b", size = 1, etag = "e1"}, {key = "a/c", size = 22, etag = "e2"}}
	rep := Reply {
		attempt    = 4,
		generation = 3,
		verb       = .List,
		target     = "a/",
		status     = .Ok,
		entries    = rows[:],
		next       = "tok",
	}
	frame := encode_reply(rep)
	defer delete(frame)
	got, err := decode_reply(frame, want)
	testing.expect_value(t, err, Wire_Error.None)
	testing.expect_value(t, len(got.entries), 2)
	testing.expect_value(t, got.entries[0].key, "a/b")
	testing.expect_value(t, got.entries[1].size, u64(22))
	testing.expect_value(t, got.entries[1].etag, "e2")
	testing.expect_value(t, got.next, "tok")
	reply_destroy(&got)
	testing.expect_value(t, len(got.entries), 0)
	for n in 0 ..< len(frame) {
		r, terr := decode_reply(frame[:n], want)
		testing.expect(t, terr != .None, "outer truncation")
		_ = r
	}
	for n in FRAME_HEADER + 2 ..< len(frame) {
		cut := wt_resized(frame, n, 0)
		_, cerr := decode_reply(cut, want)
		testing.expect(t, cerr != .None, "inner truncation")
		delete(cut)
	}
	// An empty page is valid. A hundred rows fit and a hundred and one do not.
	empty := encode_reply(Reply{attempt = 4, generation = 3, verb = .List, target = "a/", status = .Ok})
	eg, eerr := decode_reply(empty, want)
	testing.expect_value(t, eerr, Wire_Error.None)
	testing.expect_value(t, len(eg.entries), 0)
	delete(empty)
	many := make([]Entry, MAX_PAGE + 1)
	defer delete(many)
	for &e in many {
		e = Entry{key = "a/k", size = 1, etag = "e"}
	}
	rep.entries = many[:MAX_PAGE]
	rep.next = ""
	full := encode_reply(rep)
	testing.expect(t, full != nil)
	fg, ferr := decode_reply(full, want)
	testing.expect_value(t, ferr, Wire_Error.None)
	testing.expect_value(t, len(fg.entries), MAX_PAGE)
	reply_destroy(&fg)
	delete(full)
	rep.entries = many[:]
	testing.expect(t, encode_reply(rep) == nil, "page limit plus one")
	// Empty etags in rows and tokens past the ceiling are refused.
	rep.entries = rows[:1]
	rows[0].etag = ""
	bad := encode_reply(rep)
	_, berr := decode_reply(bad, want)
	testing.expect_value(t, berr, Wire_Error.Bad_Field)
	delete(bad)
	rows[0].etag = "e1"
	long := wt_text(CURSOR_MAX + 1)
	defer delete(long)
	rep.next = string(long)
	testing.expect(t, encode_reply(rep) == nil)
}

@(test)
wire_cursor_binds_every_identity_field :: proc(t: ^testing.T) {
	b := wt_binding()
	buf: [CURSOR_MAX]u8
	token, ok := cursor_seal(b, "a/k", buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, len(token), DIGEST_HEX + 3)
	marker, open := cursor_open(b, token)
	testing.expect(t, open)
	testing.expect_value(t, marker, "a/k")

	changed := [?]Binding {
		{dir_dev = 9, dir_ino = 2, owner = 7, generation = 3, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 10},
		{dir_dev = 1, dir_ino = 9, owner = 7, generation = 3, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 10},
		{dir_dev = 1, dir_ino = 2, owner = 8, generation = 3, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 10},
		{dir_dev = 1, dir_ino = 2, owner = 7, generation = 4, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 10},
		{dir_dev = 1, dir_ino = 2, owner = 7, generation = 3, bucket = "c", grant_pfx = "a/", list_prefix = "a/", limit = 10},
		{dir_dev = 1, dir_ino = 2, owner = 7, generation = 3, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 9},
		{dir_dev = 1, dir_ino = 2, owner = 7, generation = 3, bucket = "b", grant_pfx = "a/", list_prefix = "a/", limit = 11},
	}
	for c in changed {
		_, copen := cursor_open(c, token)
		testing.expect(t, !copen)
	}
	// The grant prefix and the listing prefix are bound even when the marker fits both.
	narrower := wt_binding()
	narrower.grant_pfx = "a/k/"
	_, nopen := cursor_open(narrower, token)
	testing.expect(t, !nopen)
	deeper := wt_binding()
	deeper.list_prefix = "a/k/"
	_, dopen := cursor_open(deeper, token)
	testing.expect(t, !dopen)
	// Text fields are length framed, so a byte moved between bucket and prefix changes the digest.
	left := Binding{dir_dev = 1, dir_ino = 2, owner = 7, generation = 3, bucket = "bb", grant_pfx = "a/", list_prefix = "a/", limit = 10}
	right := Binding{dir_dev = 1, dir_ino = 2, owner = 7, generation = 3, bucket = "b", grant_pfx = "ba/", list_prefix = "a/", limit = 10}
	lhex: [DIGEST_HEX]u8
	rhex: [DIGEST_HEX]u8
	binding_hex(left, &lhex)
	binding_hex(right, &rhex)
	testing.expect(t, string(lhex[:]) != string(rhex[:]))

	// Any flipped digest byte is refused. The marker is a seek position outside the digest,
	// so flipping it is only refused when it leaves the scope.
	for i in 0 ..< DIGEST_HEX {
		tampered: [CURSOR_MAX]u8
		copy(tampered[:], token)
		tampered[i] ~= 1
		_, topen := cursor_open(b, string(tampered[:len(token)]))
		testing.expect(t, !topen, "tampered digest byte")
	}
	outside: [CURSOR_MAX]u8
	copy(outside[:], token)
	outside[DIGEST_HEX] = 'b' // "b/k" is outside the grant prefix
	_, oopen := cursor_open(b, string(outside[:len(token)]))
	testing.expect(t, !oopen)
	// A token is more than a digest and at most the ceiling.
	_, shortopen := cursor_open(b, token[:DIGEST_HEX])
	testing.expect(t, !shortopen)
	_, emptyopen := cursor_open(b, "")
	testing.expect(t, !emptyopen)
	long := wt_text(CURSOR_MAX + 1)
	defer delete(long)
	_, longopen := cursor_open(b, string(long))
	testing.expect(t, !longopen)
}

@(test)
wire_cursor_marker_must_be_an_in_scope_key :: proc(t: ^testing.T) {
	b := wt_binding()
	buf: [CURSOR_MAX]u8
	good := [?]string{"a/k", "a/k/l", "a/.k", "a/x"}
	for m in good {
		_, ok := cursor_seal(b, m, buf[:])
		testing.expect(t, ok, m)
	}
	bad := [?]string{"", "a/", "a", "b/k", "ab/k", "a//k", "a/../k", "A/k", "a/k/", "/a/k", "a/.soko-x", "a\\k", "a/k\x00"}
	for m in bad {
		_, ok := cursor_seal(b, m, buf[:])
		testing.expect(t, !ok, m)
	}
	// The marker must also sit inside the listing prefix, not just the grant.
	deeper := wt_binding()
	deeper.list_prefix = "a/d/"
	_, in_grant_only := cursor_seal(deeper, "a/k", buf[:])
	testing.expect(t, !in_grant_only)
	_, in_both := cursor_seal(deeper, "a/d/k", buf[:])
	testing.expect(t, in_both)
	// A sealed marker with the right digest but outside scope still opens as invalid.
	other := wt_binding()
	other.grant_pfx = "a/d/"
	other.list_prefix = "a/d/"
	token, sealed := cursor_seal(other, "a/d/k", buf[:])
	testing.expect(t, sealed)
	_, cross := cursor_open(b, token)
	testing.expect(t, !cross)
	// The longest legal marker fits the token ceiling exactly and one more byte does not.
	stem := wt_text(MAX_NAME)
	defer delete(stem)
	stem[1] = '/'
	_, full := cursor_seal(b, string(stem), buf[:])
	testing.expect(t, full)
	testing.expect_value(t, DIGEST_HEX + len(stem), CURSOR_MAX)
	small: [DIGEST_HEX + 2]u8
	_, tiny := cursor_seal(b, "a/k", small[:])
	testing.expect(t, !tiny, "buffer too small")
}

@(test)
wire_page_checks_progress_order_and_final_marker :: proc(t: ^testing.T) {
	rows := [?]Entry{{key = "a/b", size = 1, etag = "e"}, {key = "a/c", size = 2, etag = "e"}, {key = "a/d", size = 3, etag = "e"}}
	testing.expect(t, page_ok("a/", "", 3, rows[:], ""))
	testing.expect(t, page_ok("a/", "", 3, rows[:], "a/d"))
	testing.expect(t, page_ok("a/", "a/a", 3, rows[:], "a/d"))
	testing.expect(t, page_ok("a/", "", 3, nil, ""))
	// The final marker must equal the last row and a page needs rows to continue.
	testing.expect(t, !page_ok("a/", "", 3, rows[:], "a/c"))
	testing.expect(t, !page_ok("a/", "", 3, rows[:], "a/e"))
	testing.expect(t, !page_ok("a/", "", 3, nil, "a/b"))
	// Strict progress past the marker.
	testing.expect(t, !page_ok("a/", "a/b", 3, rows[:], ""))
	testing.expect(t, !page_ok("a/", "a/c", 3, rows[:], ""))
	testing.expect(t, page_ok("a/", "a/a", 3, rows[:], ""))
	// More rows than the limit and a limit outside 1 to 100.
	testing.expect(t, !page_ok("a/", "", 2, rows[:], ""))
	testing.expect(t, !page_ok("a/", "", 0, nil, ""))
	testing.expect(t, !page_ok("a/", "", MAX_PAGE + 1, nil, ""))
	testing.expect(t, !page_ok("a/", "", -1, nil, ""))
	// Order and duplicates.
	unordered := [?]Entry{{key = "a/c", size = 1, etag = "e"}, {key = "a/b", size = 1, etag = "e"}}
	testing.expect(t, !page_ok("a/", "", 3, unordered[:], ""))
	dup := [?]Entry{{key = "a/b", size = 1, etag = "e"}, {key = "a/b", size = 1, etag = "e"}}
	testing.expect(t, !page_ok("a/", "", 3, dup[:], ""))
	// Rows outside the listing prefix, siblings of it, bad names and bad etags.
	outside := [?]Entry{{key = "ab/x", size = 1, etag = "e"}}
	testing.expect(t, !page_ok("a/", "", 3, outside[:], ""))
	same := [?]Entry{{key = "a/", size = 1, etag = "e"}}
	testing.expect(t, !page_ok("a/", "", 3, same[:], ""))
	deeper := [?]Entry{{key = "a/b/c", size = 1, etag = "e"}}
	testing.expect(t, page_ok("a/b/", "", 3, deeper[:], ""))
	testing.expect(t, !page_ok("a/d/", "", 3, deeper[:], ""))
	traversal := [?]Entry{{key = "a/../b", size = 1, etag = "e"}}
	testing.expect(t, !page_ok("a/", "", 3, traversal[:], ""))
	reserved := [?]Entry{{key = "a/.soko-tmp-0123456789abcdef", size = 1, etag = "e"}}
	testing.expect(t, !page_ok("a/", "", 3, reserved[:], ""))
	noetag := [?]Entry{{key = "a/b", size = 1, etag = ""}}
	testing.expect(t, !page_ok("a/", "", 3, noetag[:], ""))
	tag := wt_text(ETAG_MAX + 1)
	defer delete(tag)
	longetag := [?]Entry{{key = "a/b", size = 1, etag = string(tag)}}
	testing.expect(t, !page_ok("a/", "", 3, longetag[:], ""))
}

@(test)
wire_statuses_have_unique_stable_slugs :: proc(t: ^testing.T) {
	seen: [len(Status)]string
	for s in Status {
		slug := status_slug(s)
		testing.expect(t, len(slug) > 0)
		for other in seen {
			testing.expect(t, other != slug, slug)
		}
		seen[int(s)] = slug
	}
	testing.expect_value(t, status_slug(.Ok), "ok")
	testing.expect_value(t, status_slug(.Unknown_Mutation), "unknown-mutation")
	testing.expect_value(t, status_slug(.Cleanup_Failed), "cleanup-failed")
	// Every decision maps to a stable category and only allow maps to success.
	for d in Decision {
		testing.expect_value(t, status_for(d) == .Ok, d == .Allow)
	}
	testing.expect_value(t, status_for(.Too_Large), Status.Limit)
	testing.expect_value(t, status_for(.Outside_Prefix), Status.Denied)
	testing.expect_value(t, status_for(.Wrong_Generation), Status.Denied)
	testing.expect_value(t, status_for(.Stopped), Status.Denied)
	testing.expect_value(t, status_for(.Bad_Name), Status.Invalid_Input)
	testing.expect_value(t, status_for(.Bad_Limit), Status.Invalid_Input)
}
