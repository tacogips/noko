#+test
package storagecli

// Host side reply checks, failure classification and rendering tests.
// See docs/migration/noko-storage-soko.md. Pure values only.

import "core:testing"
import storage "../storage"

ct_grant :: proc() -> storage.Grant_Frame {
	return storage.Grant_Frame {
		grant = storage.Grant {
			bucket = "b",
			prefix = "a/",
			verbs = {.Put, .Get, .Head, .List, .Delete},
			max_bytes = 10,
			owner = 7,
			generation = 3,
			live = true,
		},
		dir_dev = 1,
		dir_ino = 2,
		deadline_ns = 5,
	}
}

ct_list_request :: proc(prefix: string, limit: int) -> storage.Request {
	return storage.Request{bucket = "b", name = prefix, verb = .List, limit = limit, owner = 7, generation = 3}
}

ct_token :: proc(b: storage.Binding, marker: string, buf: []u8) -> string {
	token, ok := storage.cursor_seal(b, marker, buf)
	if !ok {
		return ""
	}
	return token
}

@(test)
check_etags_are_bounded_visible_ascii :: proc(t: ^testing.T) {
	for s in ([?]string{"e", "abc123", "\"quoted\"", "W/x", "~", "!"}) {
		testing.expect(t, etag_ok(s), s)
	}
	for s in ([?]string{"", " ", "a b", "a\tb", "a\nb", "a\x00", "a\x7f", "é", "\xff", "a\r\n"}) {
		testing.expect(t, !etag_ok(s), s)
	}
	buf: [storage.ETAG_MAX + 1]u8
	for i in 0 ..< len(buf) {
		buf[i] = 'e'
	}
	testing.expect(t, etag_ok(string(buf[:storage.ETAG_MAX])))
	testing.expect(t, !etag_ok(string(buf[:])))
}

@(test)
check_binding_comes_from_the_grant_and_request :: proc(t: ^testing.T) {
	gf := ct_grant()
	b := binding_for(gf, ct_list_request("a/d/", 7))
	testing.expect_value(t, b.dir_dev, u64(1))
	testing.expect_value(t, b.dir_ino, u64(2))
	testing.expect_value(t, b.owner, u64(7))
	testing.expect_value(t, b.generation, u64(3))
	testing.expect_value(t, b.bucket, "b")
	testing.expect_value(t, b.grant_pfx, "a/")
	testing.expect_value(t, b.list_prefix, "a/d/")
	testing.expect_value(t, b.limit, 7)
}

@(test)
check_list_pages_follow_cursor_prefix_order_and_final_marker :: proc(t: ^testing.T) {
	gf := ct_grant()
	b := binding_for(gf, ct_list_request("a/", 2))
	// Tokens borrow their buffers, so every token gets its own.
	cbuf, nbuf, wbuf, ebuf, sbuf, lbuf, fbuf: [storage.CURSOR_MAX]u8
	cursor := ct_token(b, "a/b", cbuf[:])
	next := ct_token(b, "a/d", nbuf[:])
	testing.expect(t, len(cursor) > 0 && len(next) > 0)
	rows := [?]storage.Entry{{key = "a/c", size = 1, etag = "e1"}, {key = "a/d", size = 2, etag = "e2"}}

	testing.expect(t, list_ok(b, cursor, rows[:], next))
	testing.expect(t, list_ok(b, "", rows[:], next))
	testing.expect(t, list_ok(b, cursor, rows[:], ""))
	testing.expect(t, list_ok(b, "", nil, ""))

	// The next token must bind to this identity and equal the final row.
	other := b
	other.limit = 3
	wrong_bind := ct_token(other, "a/d", wbuf[:])
	testing.expect(t, len(wrong_bind) > 0)
	testing.expect(t, !list_ok(b, cursor, rows[:], wrong_bind))
	early := ct_token(b, "a/c", ebuf[:])
	testing.expect(t, len(early) > 0)
	testing.expect(t, !list_ok(b, cursor, rows[:], early))
	testing.expect(t, !list_ok(b, cursor, rows[:], "not a token"))
	testing.expect(t, !list_ok(b, cursor, nil, next))

	// A request cursor from another identity or past the first row is refused.
	moved := b
	moved.generation = 4
	stale := ct_token(moved, "a/b", sbuf[:])
	testing.expect(t, len(stale) > 0)
	testing.expect(t, !list_ok(b, stale, rows[:], next))
	late := ct_token(b, "a/c", lbuf[:])
	testing.expect(t, len(late) > 0)
	testing.expect(t, !list_ok(b, late, rows[:], next), "no strict progress")
	same_as_first := ct_token(b, "a/d", fbuf[:])
	testing.expect(t, len(same_as_first) > 0)
	testing.expect(t, !list_ok(b, same_as_first, rows[:], next))
	testing.expect(t, !list_ok(b, "garbage", rows[:], next))

	// Rows must be ordered, in the prefix and carry a printable etag.
	unordered := [?]storage.Entry{{key = "a/d", size = 1, etag = "e"}, {key = "a/c", size = 1, etag = "e"}}
	testing.expect(t, !list_ok(b, "", unordered[:], ""))
	outside := [?]storage.Entry{{key = "ab/c", size = 1, etag = "e"}}
	testing.expect(t, !list_ok(b, "", outside[:], ""))
	spaced := [?]storage.Entry{{key = "a/c", size = 1, etag = "e 1"}}
	testing.expect(t, !list_ok(b, "", spaced[:], ""))
	three := [?]storage.Entry{{key = "a/c", size = 1, etag = "e"}, {key = "a/d", size = 1, etag = "e"}, {key = "a/e", size = 1, etag = "e"}}
	testing.expect(t, !list_ok(b, "", three[:], ""), "more rows than the limit")
}

@(test)
check_replies_must_agree_with_the_request :: proc(t: ^testing.T) {
	check_success_needs_the_whole_start(t)
	frames_are_owned_at_their_exact_size(t)

	gf := ct_grant()
	body := [?]u8{1, 2, 3}
	put := storage.Request_Frame {
		attempt = 1,
		req = storage.Request{bucket = "b", name = "a/x", verb = .Put, length = 3, owner = 7, generation = 3},
		payload = body[:],
	}
	testing.expect(t, reply_ok(gf, put, storage.Reply{size = 3, etag = "e"}))
	testing.expect(t, !reply_ok(gf, put, storage.Reply{size = 2, etag = "e"}))
	testing.expect(t, !reply_ok(gf, put, storage.Reply{size = 4, etag = "e"}))
	testing.expect(t, !reply_ok(gf, put, storage.Reply{size = 3, etag = ""}))
	testing.expect(t, !reply_ok(gf, put, storage.Reply{size = 3, etag = "a b"}))

	get := storage.Request_Frame {
		attempt = 1,
		req = storage.Request{bucket = "b", name = "a/x", verb = .Get, owner = 7, generation = 3},
	}
	ten: [10]u8
	eleven: [11]u8
	testing.expect(t, reply_ok(gf, get, storage.Reply{data = nil}))
	testing.expect(t, reply_ok(gf, get, storage.Reply{data = ten[:]}))
	testing.expect(t, !reply_ok(gf, get, storage.Reply{data = eleven[:]}), "excess bytes")
	wide := gf
	wide.grant.max_bytes = 1 << 30
	testing.expect(t, reply_ok(wide, get, storage.Reply{data = eleven[:]}))
	zero := gf
	zero.grant.max_bytes = 0
	testing.expect(t, reply_ok(zero, get, storage.Reply{}))
	testing.expect(t, !reply_ok(zero, get, storage.Reply{data = ten[:1]}))

	head := storage.Request_Frame {
		attempt = 1,
		req = storage.Request{bucket = "b", name = "a/x", verb = .Head, owner = 7, generation = 3},
	}
	testing.expect(t, reply_ok(gf, head, storage.Reply{size = 99, etag = "e"}))
	testing.expect(t, !reply_ok(gf, head, storage.Reply{size = 99, etag = ""}))

	del := storage.Request_Frame {
		attempt = 1,
		req = storage.Request{bucket = "b", name = "a/x", verb = .Delete, owner = 7, generation = 3},
	}
	testing.expect(t, reply_ok(gf, del, storage.Reply{}))

	lreq := storage.Request_Frame {
		attempt = 1,
		req = ct_list_request("a/", 2),
	}
	rows := [?]storage.Entry{{key = "a/c", size = 1, etag = "e"}}
	testing.expect(t, reply_ok(gf, lreq, storage.Reply{entries = rows[:]}))
	bad := [?]storage.Entry{{key = "b/c", size = 1, etag = "e"}}
	testing.expect(t, !reply_ok(gf, lreq, storage.Reply{entries = bad[:]}))
	lreq.cursor = "garbage"
	testing.expect(t, !reply_ok(gf, lreq, storage.Reply{entries = rows[:]}))
}

@(private = "file")
check_success_needs_the_whole_start :: proc(t: ^testing.T) {
	testing.expect(t, success_ok(9, 9, true, true, true))
	for written in ([?]int{0, 1, 8}) {
		testing.expectf(t, !success_ok(written, 9, true, true, true), "%d of 9 bytes", written)
	}
	testing.expect(t, !success_ok(0, 0, true, true, true), "no start frame")
	testing.expect(t, !success_ok(9, 9, false, true, true), "exit")
	testing.expect(t, !success_ok(9, 9, true, false, true), "stderr")
	testing.expect(t, !success_ok(9, 9, true, true, false), "reply")
}

@(test)
check_lost_replies_report_unknown_only_for_started_mutations :: proc(t: ^testing.T) {
	for v in storage.Verb {
		for why in ([?]storage.Status{.Cancelled, .Timeout, .Unavailable, .Protocol}) {
			before := lost(v, false, why)
			testing.expect_value(t, before.status, why)
			testing.expect_value(t, before.cause, storage.Status.Ok)
			after := lost(v, true, why)
			if mutates(v) {
				testing.expect_value(t, after.status, storage.Status.Unknown_Mutation)
				testing.expect_value(t, after.cause, why)
			} else {
				testing.expect_value(t, after.status, why)
				testing.expect_value(t, after.cause, storage.Status.Ok)
			}
		}
	}
	testing.expect(t, mutates(.Put))
	testing.expect(t, mutates(.Delete))
	testing.expect(t, !mutates(.Get))
	testing.expect(t, !mutates(.Head))
	testing.expect(t, !mutates(.List))
	when ODIN_OS == .Darwin {
		unconfirmed_silence_closes_authority(t)
	}
}

@(test)
check_slugs_are_exact_known_failures :: proc(t: ^testing.T) {
	for s in storage.Status {
		text := make([]u8, len(storage.status_slug(s)) + 1)
		defer delete(text)
		copy(text, storage.status_slug(s))
		text[len(text) - 1] = '\n'
		got, ok := slug_status(text)
		testing.expect_value(t, ok, s != .Ok)
		if ok {
			testing.expect_value(t, got, s)
		}
	}
	bad := [?]string {
		"",
		"\n",
		"storage",
		"storage\r\n",
		"storage\n\n",
		"storage\nstorage\n",
		"Storage\n",
		"storage \n",
		" storage\n",
		"ok\n",
		"unknown\n",
		"/Users/someone/secret\n",
		"storage: /path\n",
		"stor\x00age\n",
		"denied\x00\n",
	}
	for s in bad {
		_, ok := slug_status(transmute([]u8)s)
		testing.expect(t, !ok, s)
	}
}

@(test)
check_child_exit_codes_are_exact :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		a_failed_spawn_leaves_nothing(t)
	}
	testing.expect(t, exited_with(0, 0))
	testing.expect(t, exited_with(1 << 8, 1))
	testing.expect(t, exited_with(2 << 8, 2))
	testing.expect(t, !exited_with(1 << 8, 0))
	testing.expect(t, !exited_with(0, 1))
	testing.expect(t, !exited_with(1 << 8, 2))
	// A signal death is never a normal exit, even with a matching high byte.
	testing.expect(t, !exited_with(9, 0))
	testing.expect(t, !exited_with(9 | (1 << 8), 1))
	testing.expect(t, !exited_with(0x7f, 0))
	testing.expect(t, !exited_with(15, 0))
}

@(test)
render_numbers_and_rows_are_exact :: proc(t: ^testing.T) {
	o: Out
	defer out_destroy(&o)
	out_u64(&o, 0)
	out_text(&o, "|")
	out_u64(&o, 7)
	out_text(&o, "|")
	out_u64(&o, 1 << 20)
	out_text(&o, "|")
	out_u64(&o, max(u64))
	testing.expect_value(t, string(o.buf[:]), "0|7|1048576|18446744073709551615")

	put := Out{}
	defer out_destroy(&put)
	render_reply(&put, .Put, storage.Reply{size = 3, etag = "e1"})
	testing.expect_value(t, string(put.buf[:]), "3\te1\n")

	head := Out{}
	defer out_destroy(&head)
	render_reply(&head, .Head, storage.Reply{size = 0, etag = "x"})
	testing.expect_value(t, string(head.buf[:]), "0\tx\n")

	del := Out{}
	defer out_destroy(&del)
	render_reply(&del, .Delete, storage.Reply{})
	testing.expect_value(t, string(del.buf[:]), "ok\n")

	// Get renders the exact bytes with no framing, even when they look like text or are empty.
	raw := [?]u8{0, 255, '\n', 'o', 'k', 0}
	get := Out{}
	defer out_destroy(&get)
	render_reply(&get, .Get, storage.Reply{data = raw[:]})
	testing.expect_value(t, string(get.buf[:]), string(raw[:]))
	none := Out{}
	defer out_destroy(&none)
	render_reply(&none, .Get, storage.Reply{})
	testing.expect_value(t, len(none.buf), 0)

	rows := [?]storage.Entry{{key = "a/b", size = 1, etag = "e1"}, {key = "a/c", size = 22, etag = "e2"}}
	page := Out{}
	defer out_destroy(&page)
	render_reply(&page, .List, storage.Reply{entries = rows[:], next = "tok"})
	testing.expect_value(t, string(page.buf[:]), "a/b\t1\te1\na/c\t22\te2\nnext\ttok\n")
	last := Out{}
	defer out_destroy(&last)
	render_reply(&last, .List, storage.Reply{entries = rows[:1]})
	testing.expect_value(t, string(last.buf[:]), "a/b\t1\te1\n")
	empty := Out{}
	defer out_destroy(&empty)
	render_reply(&empty, .List, storage.Reply{})
	testing.expect_value(t, len(empty.buf), 0)
}

@(test)
render_failures_are_one_stable_redacted_line :: proc(t: ^testing.T) {
	for s in storage.Status {
		if s == .Ok {
			continue
		}
		o: Out
		render_failure(&o, Failure{s, .Ok})
		want: [dynamic]u8
		want = make([dynamic]u8, 0, 64)
		defer delete(want)
		prefix: string = "noko: error: storage "
		slug: string = storage.status_slug(s)
		append(&want, prefix)
		append(&want, slug)
		append(&want, u8('\n'))
		testing.expect_value(t, string(o.buf[:]), string(want[:]))
		out_destroy(&o)
	}
	cause := Out{}
	defer out_destroy(&cause)
	render_failure(&cause, Failure{.Unknown_Mutation, .Cancelled})
	testing.expect_value(t, string(cause.buf[:]), "noko: error: storage unknown-mutation after cancelled\n")
	cleanup := Out{}
	defer out_destroy(&cleanup)
	render_failure(&cleanup, Failure{.Cleanup_Failed, .Storage})
	testing.expect_value(t, string(cleanup.buf[:]), "noko: error: storage cleanup-failed after storage\n")
	testing.expect_value(t, WRITE_ERROR, "noko: error: writing the result failed\n")
}

@(test)
render_output_is_bounded :: proc(t: ^testing.T) {
	o: Out
	defer out_destroy(&o)
	chunk := make([]u8, 1 << 16)
	defer delete(chunk)
	for _ in 0 ..< OUT_MAX / len(chunk) {
		out_bytes(&o, chunk)
	}
	testing.expect(t, !o.bad)
	testing.expect_value(t, len(o.buf), OUT_MAX)
	out_bytes(&o, chunk[:1])
	testing.expect(t, o.bad, "one byte over the cap")
	testing.expect_value(t, len(o.buf), OUT_MAX)
	// A bad buffer stays bad and takes nothing more.
	out_text(&o, "x")
	testing.expect(t, o.bad)
	testing.expect_value(t, len(o.buf), OUT_MAX)
	// One oversized write is refused whole.
	big := Out{}
	defer out_destroy(&big)
	out_bytes(&big, chunk[:10])
	huge := make([]u8, OUT_MAX)
	defer delete(huge)
	out_bytes(&big, huge)
	testing.expect(t, big.bad)
	testing.expect_value(t, len(big.buf), 10)
}
