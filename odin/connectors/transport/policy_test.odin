#+test
package connector_transport

import "core:mem"
import "core:testing"
import http "../../../vendor/odin-http-client/odin/http"

@(private = "file")
v6 :: proc(words: ..u16) -> Address {
	a := Address{v6 = true}
	for w, i in words {
		a.b[2 * i] = u8(w >> 8)
		a.b[2 * i + 1] = u8(w)
	}
	return a
}

// First, last, and the neighbour before and after each denied IPv4 block.
@(test)
ipv4_blocks_at_their_edges :: proc(t: ^testing.T) {
	Row :: struct {
		a:    [4]u8,
		open: bool,
	}
	rows := []Row {
		{{0, 0, 0, 0}, false}, {{0, 255, 255, 255}, false}, {{1, 0, 0, 0}, true},
		{{9, 255, 255, 255}, true}, {{10, 0, 0, 0}, false}, {{10, 255, 255, 255}, false}, {{11, 0, 0, 0}, true},
		{{100, 63, 255, 255}, true}, {{100, 64, 0, 0}, false}, {{100, 127, 255, 255}, false}, {{100, 128, 0, 0}, true},
		{{126, 255, 255, 255}, true}, {{127, 0, 0, 0}, false}, {{127, 255, 255, 255}, false}, {{128, 0, 0, 0}, true},
		{{169, 253, 255, 255}, true}, {{169, 254, 0, 0}, false}, {{169, 254, 255, 255}, false}, {{169, 255, 0, 0}, true},
		{{172, 15, 255, 255}, true}, {{172, 16, 0, 0}, false}, {{172, 31, 255, 255}, false}, {{172, 32, 0, 0}, true},
		{{191, 255, 255, 255}, true}, {{192, 0, 0, 0}, false}, {{192, 0, 0, 255}, false}, {{192, 0, 1, 0}, true},
		{{192, 0, 1, 255}, true}, {{192, 0, 2, 0}, false}, {{192, 0, 2, 255}, false}, {{192, 0, 3, 0}, true},
		{{192, 88, 98, 255}, true}, {{192, 88, 99, 0}, false}, {{192, 88, 99, 255}, false}, {{192, 88, 100, 0}, true},
		{{192, 167, 255, 255}, true}, {{192, 168, 0, 0}, false}, {{192, 168, 255, 255}, false}, {{192, 169, 0, 0}, true},
		{{198, 17, 255, 255}, true}, {{198, 18, 0, 0}, false}, {{198, 19, 255, 255}, false}, {{198, 20, 0, 0}, true},
		{{198, 51, 99, 255}, true}, {{198, 51, 100, 0}, false}, {{198, 51, 100, 255}, false}, {{198, 51, 101, 0}, true},
		{{203, 0, 112, 255}, true}, {{203, 0, 113, 0}, false}, {{203, 0, 113, 255}, false}, {{203, 0, 114, 0}, true},
		{{223, 255, 255, 255}, true}, {{224, 0, 0, 0}, false}, {{255, 255, 255, 255}, false}, {{8, 8, 8, 8}, true},
	}
	for r in rows {
		testing.expectf(t, address_public(ipv4(r.a[0], r.a[1], r.a[2], r.a[3])) == r.open, "%v", r.a)
	}
}

@(test)
ipv6_is_global_unicast_minus_special_blocks :: proc(t: ^testing.T) {
	closed := []Address {
		v6(0, 0, 0, 0, 0, 0, 0, 1), v6(0, 0, 0, 0, 0, 0, 0, 0), v6(0, 0, 0, 0, 0, 0xffff, 0x0808, 0x0808),
		v6(0x0064, 0xff9b, 0, 0, 0, 0, 0x0808, 0x0808), v6(0xfc00), v6(0xfdff), v6(0xfe80), v6(0xff02),
		v6(0x1fff, 0xffff), v6(0x4000), v6(0x2001, 0), v6(0x2001, 0x01ff, 0xffff), v6(0x2001, 0x0db8),
		v6(0x2001, 0x0db8, 0xffff), v6(0x2002), v6(0x2002, 0xffff), v6(0x3ff0), v6(0x3fff, 0xffff),
	}
	for a, i in closed {testing.expectf(t, !address_public(a), "closed %d", i)}
	open := []Address {
		v6(0x2000), v6(0x2001, 0x0200), v6(0x2001, 0x0db7), v6(0x2001, 0x0db9), v6(0x2003), v6(0x2606, 0x4700),
		v6(0x3fef, 0xffff),
	}
	for a, i in open {testing.expectf(t, address_public(a), "open %d", i)}
}

@(test)
location_forms :: proc(t: ^testing.T) {
	Row :: struct {
		base, loc, want: string,
	}
	b :: "https://api.test/v1/a?x=1"
	rows := []Row {
		{b, "https://o.test/p", "https://o.test/p"},
		{b, "https://o.test", "https://o.test/"},
		{b, "https://o.test?q=1", "https://o.test/?q=1"},
		{b, "http://o.test/p", "http://o.test/p"},
		{b, "//o.test:8443/p", "https://o.test:8443/p"},
		{b, "//o.test", "https://o.test/"},
		{b, "/next#frag", "https://api.test/next"},
		{b, "?page=2", "https://api.test/v1/a?page=2"},
		{"https://api.test", "?page=2", "https://api.test/?page=2"},
		{b, "next", ""}, {b, "../x", ""}, {b, "HTTPS://o.test/", ""}, {b, "ftp://o.test/", ""},
		{b, "https://u@o.test/", ""}, {b, "https:///p", ""}, {b, "/a b", ""}, {b, "/a\\b", ""},
		{b, "", ""}, {b, "#only", ""},
	}
	for r in rows {
		got, ok := resolve_location(r.base, r.loc, context.temp_allocator)
		testing.expectf(t, ok == (r.want != "") && got == r.want, "%q -> %q %v", r.loc, got, ok)
	}
	long := make([]u8, MAX_LOCATION + 1, context.temp_allocator)
	for &c in long {c = 'a'}
	long[0] = '/'
	_, over := resolve_location(b, string(long), context.temp_allocator)
	testing.expect(t, !over)
	_, at := resolve_location(b, string(long[:MAX_LOCATION]), context.temp_allocator)
	testing.expect(t, at)
}

@(test)
retry_after_forms_and_dates :: proc(t: ^testing.T) {
	// 1994-11-06 08:49:37 UTC is 784111777.
	testing.expect_value(t, parse_retry_after("Sun, 06 Nov 1994 08:49:37 GMT", 784111774), 3)
	testing.expect_value(t, parse_retry_after("Sun, 06 Nov 1994 08:49:37 GMT", 784111777), 0)
	testing.expect_value(t, parse_retry_after("Sun, 06 Nov 1994 08:49:37 GMT", 900000000), 0)
	testing.expect_value(t, parse_retry_after("Thu, 29 Feb 2024 00:00:00 GMT", 1709164799), 1)
	testing.expect_value(t, parse_retry_after("0", 0), 0)
	testing.expect_value(t, parse_retry_after("120", 0), 120)
	testing.expect_value(t, parse_retry_after("9223372036854775807", 0), max(i64))
	testing.expect_value(t, parse_retry_after("99999999999999999999999", 0), max(i64))
	for bad in ([]string{"", "-1", "1.5", "2 ", "Wed, 29 Feb 2023 00:00:00 GMT", "Sun, 06 Nov 1994 08:49:37 UTC",
		"Sunday, 06-Nov-94 08:49:37 GMT", "Xxx, 06 Nov 1994 08:49:37 GMT", "Sun, 06 Nov 1994 24:00:00 GMT"}) {
		testing.expectf(t, parse_retry_after(bad, 0) == -1, "%q", bad)
	}
}

@(test)
authorities_compare_case_and_default_port :: proc(t: ^testing.T) {
	a, ok := authority_of(true, "Api.Test", 443)
	testing.expect(t, ok)
	testing.expect_value(t, authority_host(&a), "api.test")
	for good in ([]string{"api.test", "API.TEST", "api.test:443"}) {testing.expect(t, authority_named(good, &a))}
	for bad in ([]string{"api.test:444", "api.test.", "other.test", "", "api.test:", "api.test:99999"}) {
		testing.expect(t, !authority_named(bad, &a))
	}
}

@(test)
hop_and_retry_edges :: proc(t: ^testing.T) {
	ok := Hop_Facts{status = 302, target_https = true, target_allowed = true, same_authority = true, live = true, max_hops = 1}
	testing.expect_value(t, hop_next(ok), Hop{to_get = true, keep_credential = true})
	f := ok
	f.live = false
	testing.expect_value(t, hop_next(f), Hop{to_get = true})
	f = ok
	f.hop = 1
	testing.expect_value(t, hop_next(f).refuse, Code.Redirect_Limit)
	f = ok
	f.status, f.has_body = 307, true
	testing.expect_value(t, hop_next(f).refuse, Code.Redirect_Refused)
	r := Retry_Facts{repeatable = true, status = 429, attempt = 1, attempts = 3, retry_after = max(i64), max_wait_ms = 30_000, remaining_ms = 60_000}
	testing.expect_value(t, retry_next(r), Retry{limited = true})
	r.retry_after = 30
	testing.expect_value(t, retry_next(r), Retry{again = true, wait_ms = 30_000})
	r.retry_after, r.attempt, r.attempts = -1, 30, 31
	r.remaining_ms, r.max_wait_ms = max(i64), max(i64)
	testing.expect_value(t, retry_next(r), Retry{again = true, wait_ms = 10_000})
}

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

// The continuation of the first request is history too, and a repeat is a
// cycle even where a page or a byte limit is reached with it.
@(test)
pager_seeds_and_cycles_before_limits :: proc(t: ^testing.T) {
	p: Pager
	pager_open(&p, 1, 100)
	testing.expect(t, pager_seed(&p, "X"))
	testing.expect_value(t, pager_advance(&p, "X", 1), Page_Step.Cycle)
	pager_close(&p)

	pager_open(&p, 2, 100)
	testing.expect(t, pager_seed(&p, "X"))
	testing.expect_value(t, pager_advance(&p, "Y", 1), Page_Step.More)
	testing.expect_value(t, pager_advance(&p, "X", 1), Page_Step.Cycle)
	pager_close(&p)

	pager_open(&p, 10, 10)
	testing.expect(t, pager_seed(&p, "X"))
	testing.expect_value(t, pager_advance(&p, "Y", 6), Page_Step.More)
	testing.expect_value(t, pager_advance(&p, "X", 6), Page_Step.Cycle)
	pager_close(&p)

	// A new continuation at the byte limit is still a limit, and so is the end.
	pager_open(&p, 10, 10)
	testing.expect(t, pager_seed(&p, ""))
	testing.expect_value(t, pager_advance(&p, "Z", 11), Page_Step.Limit)
	testing.expect_value(t, pager_advance(&p, "", 1), Page_Step.Limit)
	pager_close(&p)
	pager_open(&p, 1, 10)
	testing.expect_value(t, pager_advance(&p, "", 1), Page_Step.Done)
	pager_close(&p)

	pager_open(&p, 1, 10, mem.Allocator{procedure = no_memory})
	testing.expect(t, !pager_seed(&p, "X"))
	testing.expect(t, pager_seed(&p, ""))
	pager_close(&p)
	header_repeats_are_counted(t)
}

// A field that occurs twice differs from one that occurs once, in any case and
// order, and the value is trimmed.
@(private = "file")
header_repeats_are_counted :: proc(t: ^testing.T) {
	rows := []struct {
		fields: []Field,
		first:  string,
		value:  string,
		count:  int,
	} {
		{{}, "", "", 0},
		{{{"Other", "x"}}, "", "", 0},
		{{{"range", " \tbytes=0-1\t "}}, "bytes=0-1", "bytes=0-1", 1},
		{{{"Range", "bytes=0-1"}, {"RANGE", "bytes=0-9"}}, "bytes=0-1", "bytes=0-9", 2},
		{{{"rAnGe", "bytes=0-9"}, {"Other", "x"}, {"range", "bytes=0-1"}}, "bytes=0-9", "bytes=0-1", 2},
	}
	for row in rows {
		r := Response{inner = {head = http.Head{fields = row.fields}}}
		value, count := header_counted(&r, "Range")
		testing.expect_value(t, count, row.count)
		if count > 0 {testing.expect_value(t, value, row.value)}
		first, found := header(&r, "range")
		testing.expect_value(t, found, row.count > 0)
		testing.expect_value(t, first, row.first)
	}
}
