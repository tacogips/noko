// Test-only exercise of Soko's real pinned s3.Client against a one-run
// loopback fixture. Not part of the worker or any production build graph.
//
// argv[1] is a decimal port 1-65535. The endpoint is always the literal
// http://127.0.0.1:<port> with explicit loopback permission. Credentials,
// token, region, bucket, keys and time are fixed synthetic values. Soko alone
// signs; nothing here computes a signature. Retries are disabled and there is
// no sleep. The client has no redirect or proxy support: a redirect is
// refused, and the fixture checks that its target is never requested.
//
// The fixture (fixture.py) owns the exact wire expectations. This program
// owns the typed results. Any mismatch exits 1. Nothing secret is printed.
package main

import "core:fmt"
import "core:os"
import s3 "../../../vendor/soko/odin/s3"
import "../../../vendor/soko/odin/s3xml"

BUCKET :: "example-bucket"
REGION :: "us-east-1"
KEY_BIN :: "dir/a b+東"
KEY_MISSING :: "dir/missing"
KEY_SHORT :: "dir/short"
KEY_MOVED :: "dir/moved"
LIST_PREFIX :: "dir/"
BAD_PREFIX :: "bad/"
CURSOR :: "tok+/=&"
// 2026-01-01T00:00:00Z. The fixture requires x-amz-date 20260101T000000Z.
FIXED_TIME :: i64(1767225600)

fail :: proc(what: string) -> ! {
	fmt.eprintln("s3 exercise failure:", what)
	os.exit(1)
}

check :: proc(ok: bool, what: string) {
	if !ok { fail(what) }
}

expect_ok :: proc(e: s3.Error, what: string) {
	if e != .None {
		fmt.eprintln("s3 exercise failure:", what, "->", s3.error_string(e))
		os.exit(1)
	}
}

expect_err :: proc(got, want: s3.Error, what: string) {
	if got != want {
		fmt.eprintln("s3 exercise failure:", what, "got", s3.error_string(got), "want", s3.error_string(want))
		os.exit(1)
	}
}

parse_port :: proc(s: string) -> (port: int, ok: bool) {
	if len(s) == 0 || len(s) > 5 || (len(s) > 1 && s[0] == '0') { return 0, false }
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		port = port * 10 + int(c - '0')
	}
	return port, port >= 1 && port <= 65535
}

fixed_clock :: proc(user: rawptr) -> (i64, bool) {
	return FIXED_TIME, true
}

// Retries are zero, so any sleep means an unexpected retry.
no_sleep :: proc(user: rawptr, ms: u64) {
	fail("unexpected retry sleep")
}

// expect_failure checks the retained failure bookkeeping of one attempt.
expect_failure :: proc(f: ^s3.Failure, op: s3.Operation, err: s3.Error, status: int, code: string, what: string) {
	check(f.err == err, what)
	check(f.operation == op, what)
	check(f.status == status, what)
	check(f.code == code, what)
	check(f.attempts == 1 && f.retries == 0, what)
	check(!f.cleanup_failed, what)
}

main :: proc() {
	check(len(os.args) == 2, "usage: s3-exercise <port>")
	port, pok := parse_port(os.args[1])
	check(pok, "port must be a decimal 1-65535")

	endpoint := fmt.aprintf("http://127.0.0.1:%d", port)
	defer delete(endpoint)

	cfg := s3.default_config()
	cfg.endpoint = endpoint
	cfg.region = REGION
	cfg.addressing = .Path_Style
	cfg.auth = .Signed
	cfg.allow_plain_http = true
	cfg.retries = 0
	cfg.connect_timeout = 2_000_000_000
	cfg.request_timeout = 5_000_000_000
	// The oracle in the fixture knows these synthetic values only.
	cfg.credentials = s3.Credentials{"EXAMPLE", "fixture-only", "opaque/+=="}

	c: s3.Client
	hooks := s3.Hooks{clock = fixed_clock, sleep = no_sleep}
	expect_ok(s3.client_init(&c, cfg, hooks), "client_init")
	defer s3.client_destroy(&c)
	a := c.allocator

	// 1. put: binary payload with a escaped key.
	payload := []u8{0x00, 0xff, 'a'}
	pr, pe := s3.put_object_bytes(&c, BUCKET, KEY_BIN, payload)
	expect_ok(pe, "put")
	check(pr.size == 3 && pr.has_etag && !pr.weak && pr.etag == "put-tag", "put result")
	s3.put_result_destroy(&pr, a)

	// 2. head.
	m, he := s3.head_object(&c, BUCKET, KEY_BIN)
	expect_ok(he, "head")
	check(m.status == 200 && m.has_length && m.length == 3, "head length")
	check(m.has_type && s3.bukko_content_type(m) == "application/octet-stream", "head content type")
	check(m.has_etag && !m.etag_weak && m.etag == "put-tag", "head etag")
	check(m.has_modified && m.modified_unix == FIXED_TIME, "head modified")
	s3.object_meta_destroy(&m, a)

	// 3. get.
	g, ge := s3.get_object_bytes(&c, BUCKET, KEY_BIN)
	expect_ok(ge, "get")
	check(len(g.data) == 3 && g.data[0] == 0x00 && g.data[1] == 0xff && g.data[2] == 'a', "get bytes")
	check(g.meta.has_etag && g.meta.etag == "put-tag", "get etag")
	s3.get_result_destroy(&g, a)

	// 4. two ListObjectsV2 pages with an opaque cursor.
	prefix := LIST_PREFIX
	pg1, le1 := s3.list_page(&c, BUCKET, s3.Page_Query{prefix = prefix, max_keys = u32(2)})
	expect_ok(le1, "list page 1")
	check(len(pg1.contents) == 2, "page 1 count")
	check(pg1.contents[0].key == "dir/a" && pg1.contents[0].size == 1, "page 1 first")
	check(pg1.contents[1].key == KEY_BIN && pg1.contents[1].size == 3, "page 1 second")
	check(pg1.is_truncated, "page 1 truncated")
	tok, has_tok := pg1.next_continuation_token.?
	check(has_tok && tok == CURSOR, "page 1 token")
	pg2, le2 := s3.list_page(&c, BUCKET, s3.Page_Query{prefix = prefix, continuation_token = tok, max_keys = u32(2)})
	s3xml.destroy_list_objects_v2(&pg1, a)
	expect_ok(le2, "list page 2")
	check(len(pg2.contents) == 1 && pg2.contents[0].key == "dir/z" && pg2.contents[0].size == 0, "page 2 contents")
	check(!pg2.is_truncated, "page 2 final")
	_, more := pg2.next_continuation_token.?
	check(!more, "page 2 has no token")
	s3xml.destroy_list_objects_v2(&pg2, a)

	// 5. delete.
	expect_ok(s3.delete_object(&c, BUCKET, KEY_BIN), "delete")

	// 6. missing object.
	f: s3.Failure
	defer s3.failure_destroy(&f)
	_, e6 := s3.get_object_bytes(&c, BUCKET, KEY_MISSING, {}, &f)
	expect_err(e6, .Not_Found_Object, "missing object")
	expect_failure(&f, .Get_Object, .Not_Found_Object, 404, "NoSuchKey", "missing failure")
	s3.failure_destroy(&f)

	// 7. malformed list XML on a 200.
	bad := BAD_PREFIX
	_, e7 := s3.list_page(&c, BUCKET, s3.Page_Query{prefix = bad, max_keys = u32(2)}, 0, &f)
	expect_err(e7, .Invalid_Response, "malformed xml")
	check(f.err == .Invalid_Response && f.operation == .List_Objects && f.status == 200, "malformed failure")
	s3.failure_destroy(&f)

	// 8. truncated body: the server closes before Content-Length is met.
	_, e8 := s3.get_object_bytes(&c, BUCKET, KEY_SHORT, {}, &f)
	expect_err(e8, .Unavailable, "truncated body")
	check(f.err == .Unavailable && f.operation == .Get_Object && f.attempts == 1 && f.retries == 0, "truncated failure")
	s3.failure_destroy(&f)

	// 9. redirect refusal: never followed, never retried.
	_, e9 := s3.get_object_bytes(&c, BUCKET, KEY_MOVED, {}, &f)
	expect_err(e9, .Redirect_Refused, "redirect")
	// The client's fallback code for a redirect without a usable error document.
	expect_failure(&f, .Get_Object, .Redirect_Refused, 307, "UnknownError", "redirect failure")
	s3.failure_destroy(&f)

	fmt.println("s3 exercise ok")
}
