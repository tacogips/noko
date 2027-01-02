#+test
// Expected values are written by hand from docs/migration/noko-calendar.md,
// RFC 3339, RFC 3986, RFC 8259 and the tests of the Rust version.
package connector_calendar

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import transport "../transport"
import spec "spec"

@(private = "file")
ROOT :: "https://www.googleapis.com/calendar/v3/"

// Every test works in its own arena.
@(private = "file")
open_arena :: proc(t: ^testing.T, arena: ^virtual.Arena) -> mem.Allocator {
	testing.expect(t, virtual.arena_init_growing(arena) == nil, "arena")
	return virtual.arena_allocator(arena)
}

@(private = "file")
status_of :: proc(a: mem.Allocator, args: ..string) -> Status {
	_, st := prepare(args, a)
	return st
}

@(test)
plans :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	expect :: proc(t: ^testing.T, a: mem.Allocator, op: Op, method: Method, url, body: string, args: []string, loc := #caller_location) {
		p, st := prepare(args, a)
		testing.expect_value(t, st, Status.Ok, loc = loc)
		testing.expect_value(t, p.op, op, loc = loc)
		testing.expect_value(t, p.method, method, loc = loc)
		testing.expect_value(t, p.url, url, loc = loc)
		testing.expect_value(t, string(p.body), body, loc = loc)
		testing.expect_value(t, p.account, "google-personal", loc = loc)
		testing.expect(t, !p.help && !p.writer, "flags", loc = loc)
	}
	expect(t, a, .Calendars, .Get, ROOT + "users/me/calendarList", "", {"calendars"})
	expect(t, a, .Events, .Get, ROOT + "calendars/primary/events", "", {"events", "primary"})
	expect(t, a, .Events, .Get, ROOT + "calendars/en.usa%23holiday%40group.v.calendar.google.com/events", "", {"events", "en.usa#holiday@group.v.calendar.google.com"})
	expect(t, a, .Event, .Get, ROOT + "calendars/team%2Fone/events/x%3Fy", "", {"event", "team/one", "x?y"})
	expect(t, a, .Create, .Post, ROOT + "calendars/primary/events", `{"a":2,"z":1}`, {"create", "primary", `{"z":1, "a":2}`})
	expect(t, a, .Update, .Patch, ROOT + "calendars/c/events/e", `{"conferenceData":{"createRequest":{"requestId":"kept"}}}`, {"update", "c", "e", `{"conferenceData":{"createRequest":{"requestId":"kept"}}}`})
	expect(t, a, .Delete, .Delete, ROOT + "calendars/c/events/e", "", {"delete", "c", "e"})
	expect(t, a, .Free_Busy, .Post, ROOT + "freeBusy", `{"items":[{"id":"primary"}],"timeMax":"2026-01-02T00:00:00Z","timeMin":"2026-01-01T00:00:00Z"}`, {"free-busy", `{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2026-01-02T00:00:00Z","items":[{"id":"primary"}]}`})

	named, st := prepare({"--account", "work", "calendars"}, a)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, named.account, "work")

	for words in ([][]string{{}, {"help"}, {"--help"}, {"-h"}, {"--account", "work", "help"}}) {
		p, hst := prepare(words, a)
		testing.expect(t, hst == .Ok && p.help, "help")
	}

	// A conference request gets a new version 4 UUID.
	made, mst := prepare({"create", "c", `{"conferenceData":{"createRequest":{"requestId":"discard-me"}}}`}, a)
	testing.expect_value(t, mst, Status.Ok)
	prefix :: `{"conferenceData":{"createRequest":{"requestId":"`
	body := string(made.body)
	testing.expect_value(t, len(body), len(prefix) + 36 + len(`"}}}`))
	if len(body) == len(prefix) + 36 + 4 {
		id := body[len(prefix):len(prefix) + 36]
		testing.expect_value(t, id[14], '4')
		testing.expect(t, id[8] == '-' && id[13] == '-' && id[18] == '-' && id[23] == '-', "hyphens")
		testing.expect(t, strings.index_byte("89ab", id[19]) >= 0, "variant")
	}
}

@(test)
refused_arguments :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	for words in ([][]string{{"nothing"}, {"events"}, {"events", "a", "b"}, {"calendars", "x"}, {"--account"}, {"--account", "work"}, {"--account", "A", "calendars"}, {"create", "c"}, {"delete", "c"}}) {
		testing.expectf(t, status_of(a, ..words) == .Usage, "usage: %v", words)
	}
	for words in ([][]string{{"event", "", "x"}, {"events", "."}, {"event", "c", ".."}, {"delete", "..", "e"}, {"create", "c", "[1]"}, {"create", "c", "{"}, {"update", "c", "e", "1"}}) {
		testing.expectf(t, status_of(a, ..words) == .Invalid_Request, "invalid: %v", words)
	}
	// ROOT, "calendars/" and "/events" are 56 bytes; 8192 - 56 = 8136.
	long, err := strings.repeat("a", 8137, a)
	testing.expect(t, err == nil, "memory")
	testing.expect_value(t, status_of(a, "events", long), Status.Invalid_Request)
	testing.expect_value(t, status_of(a, "events", long[:8136]), Status.Ok)
}

@(test)
raw_paths :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	testing.expect_value(t, status_of(a, "raw-api", "POST", "x", "read"), Status.Write_Disabled)
	testing.expect_value(t, status_of(a, "raw-api", "POST", "x", "auto"), Status.Write_Disabled)
	testing.expect_value(t, status_of(a, "raw-api", "get", "x", "auto"), Status.Write_Disabled)
	testing.expect_value(t, status_of(a, "raw-api", "GET", "x", "other"), Status.Usage)
	testing.expect_value(t, status_of(a, "raw-api", "HEAD", "x", "write"), Status.Invalid_Request)
	testing.expect_value(t, status_of(a, "raw-api", "GET", "x", "read", "{}"), Status.Invalid_Request)

	p, st := prepare({"raw-api", "GET", "x", "write"}, a)
	testing.expect(t, st == .Ok && p.writer && p.op == .Raw_Read && p.method == .Get, "GET with write")

	for path in ([]string{"", "/", "a//b", "a/", "a/../b", "./a", "a%2fb", "a#b", "a\\b", "x?", "x?$httpHeaders=x", "x?key=1", "x?access_token=1", "x?oauth_token=1", "x?a=b c", "x?a&&b", "x?=1", "x?a=%zz", "x?a=%4", "x?a=#"}) {
		testing.expectf(t, status_of(a, "raw-api", "GET", path, "read") == .Invalid_Request, "path %q", path)
	}

	for c in ([]struct{path, url: string}{
		{"x?privateExtendedProperty=a%3Db&maxResults=5", ROOT + "x?privateExtendedProperty=a%3Db&maxResults=5"},
		{"/calendars/team@x/events", ROOT + "calendars/team%40x/events"},
		{"users/me/calendarList?showHidden", ROOT + "users/me/calendarList?showHidden"},
	}) {
		got, gst := prepare({"raw-api", "GET", c.path, "auto"}, a)
		testing.expect_value(t, gst, Status.Ok)
		testing.expect_value(t, got.url, c.url)
		testing.expect(t, got.body == nil && !got.writer, "plain read")
	}

	post, pst := prepare({"raw-api", "POST", "freeBusy", "write", `{"b":1,"a":2}`}, a)
	testing.expect(t, pst == .Ok && post.op == .Raw_Write && post.method == .Post && is_change(&post), "POST")
	testing.expect_value(t, string(post.body), `{"a":2,"b":1}`)
	gone, dst := prepare({"raw-api", "DELETE", "calendars/c", "write"}, a)
	testing.expect(t, dst == .Ok && gone.op == .Raw_Delete && gone.method == .Delete && gone.body == nil, "DELETE")
}

@(private = "file")
free_busy :: proc(a: mem.Allocator, low := "2026-01-01T00:00:00Z", high := "2026-01-02T00:00:00Z", items := `[{"id":"primary"}]`, extra := "") -> Status {
	text, err := strings.concatenate({`{"timeMin":"`, low, `","timeMax":"`, high, `","items":`, items, extra, "}"}, a)
	if err != nil {return .Memory}
	return status_of(a, "free-busy", text)
}

@(private = "file")
item_list :: proc(a: mem.Allocator, n: int) -> string {
	b := strings.builder_make(a)
	strings.write_byte(&b, '[')
	for i in 0 ..< n {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `{"id":"x"}`)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(test)
free_busy_rules :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	testing.expect_value(t, free_busy(a), Status.Ok)
	bad := Status.Invalid_Request
	testing.expect_value(t, free_busy(a, low = "2026-01-02T00:00:00Z"), bad)
	testing.expect_value(t, free_busy(a, low = "2026-01-03T00:00:00Z"), bad)
	testing.expect_value(t, free_busy(a, low = "invalid"), bad)
	testing.expect_value(t, free_busy(a, high = "invalid"), bad)
	testing.expect_value(t, free_busy(a, items = `[]`), bad)
	testing.expect_value(t, free_busy(a, items = item_list(a, 51)), bad)
	testing.expect_value(t, free_busy(a, items = item_list(a, 50)), Status.Ok)
	testing.expect_value(t, free_busy(a, items = `[{"id":""}]`), bad)
	testing.expect_value(t, free_busy(a, items = `[{}]`), bad)
	testing.expect_value(t, free_busy(a, items = `["primary"]`), bad)
	for extra in ([]string{`,"groupExpansionMax":0`, `,"groupExpansionMax":101`, `,"groupExpansionMax":1.0`, `,"groupExpansionMax":1e1`, `,"groupExpansionMax":"1"`, `,"calendarExpansionMax":0`, `,"calendarExpansionMax":51`, `,"timeZone":""`, `,"timeZone":1`}) {
		testing.expectf(t, free_busy(a, extra = extra) == bad, "%s", extra)
	}
	for extra in ([]string{`,"groupExpansionMax":1`, `,"groupExpansionMax":100`, `,"calendarExpansionMax":50`, `,"timeZone":"Asia/Tokyo"`, `,"unknown":true`}) {
		testing.expectf(t, free_busy(a, extra = extra) == .Ok, "%s", extra)
	}
	// 2024 is a leap year: exactly 366 days.
	testing.expect_value(t, free_busy(a, "2024-01-01T00:00:00Z", "2025-01-01T00:00:00Z"), Status.Ok)
	testing.expect_value(t, free_busy(a, "2024-01-01T00:00:00Z", "2025-01-01T00:00:01Z"), bad)
	testing.expect_value(t, free_busy(a, "2024-01-01T00:00:00Z", "2025-01-01T00:00:00.000000001Z"), bad)
	testing.expect_value(t, free_busy(a, high = "2026-01-01T09:00:00+09:00"), bad)
	testing.expect_value(t, free_busy(a, high = "2025-12-31T20:00:00-05:00"), Status.Ok)
	testing.expect_value(t, free_busy(a, high = "2026-01-02T00:00:00.000Z"), Status.Ok)
	testing.expect_value(t, free_busy(a, high = "2026-01-01T00:00:00.000000001Z"), Status.Ok)
	for high in ([]string{"2026-02-29T00:00:00Z", "2026-01-02T00:00:00", "2026-01-02T00:00:00Zx", "2026-01-02T24:00:00Z", "2026-01-02T00:00:00.Z", "2026-01-02T00:00:00+0900", "2026-13-01T00:00:00Z"}) {
		testing.expectf(t, free_busy(a, high = high) == bad, "%s", high)
	}

	epoch, _, x := parse_time("1970-01-01T00:00:00Z")
	next, nanos, y := parse_time("1970-01-02 00:00:00.5z")
	testing.expect(t, x && y, "parsed")
	testing.expect_value(t, next - epoch, 86_400)
	testing.expect_value(t, nanos, 500_000_000)
	_, many, z := parse_time("1970-01-01t00:00:00.1234567891Z")
	testing.expect(t, z, "ten digits")
	testing.expect_value(t, many, 123_456_789)
}

@(test)
graphql_roots :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	for c in ([]struct{text, root: string}{
		{"query { events { id } }", "events"},
		{"{ calendars }", "calendars"},
		{"query{freeBusy{calendars{busy}}}", "freeBusy"},
		{"# comment\n{ event }", "event"},
	}) {
		root, ok := root_field(c.text)
		testing.expect(t, ok, c.text)
		testing.expect_value(t, root, c.root)
	}
	for text in ([]string{"", "{}", "events", "{ events", "{ events } }", "{ events } { event }", "mutation { events { id } }", "{ one two }", "{ x: events { id } }", "{ ...frag }", "{ events @skip { id } }", "{ events(id: $id) { id } }", `{ events(calendar: "a:b") { id } }`, "{ __schema { types } }", "{ fragment }"}) {
		_, ok := root_field(text)
		testing.expect(t, !ok, text)
	}
	deep :: proc(a: mem.Allocator, levels: int) -> bool {
		open, _ := strings.repeat("{", levels - 1, a)
		close, _ := strings.repeat("}", levels, a)
		text, _ := strings.concatenate({"{a", open, "b", close}, a)
		_, ok := root_field(text)
		return ok
	}
	testing.expect(t, deep(a, 16), "depth 16")
	testing.expect(t, !deep(a, 17), "depth 17")
	spaces, _ := strings.repeat(" ", 65_537 - 3, a)
	sized, _ := strings.concatenate({"{a}", spaces}, a)
	_, over := root_field(sized)
	_, exact := root_field(sized[:65_536])
	testing.expect(t, !over, "65537 bytes")
	testing.expect(t, exact, "65536 bytes")

	p, st := prepare({"graphql", "query { event }", `{"calendar":"c","id":"a/b"}`}, a)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, p.url, ROOT + "calendars/c/events/a%2Fb")
	testing.expect_value(t, status_of(a, "graphql", "query", "{ events }"), Status.Invalid_Request)
	testing.expect_value(t, status_of(a, "graphql", "{ other }"), Status.Invalid_Request)
	testing.expect_value(t, status_of(a, "graphql", "query", "{ calendarList }"), Status.Ok)
	wrapped, wst := prepare({"graphql", "{freeBusy}", `{"input":{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2026-01-02T00:00:00Z","items":[{"id":"p"}]}}`}, a)
	testing.expect_value(t, wst, Status.Ok)
	testing.expect_value(t, string(wrapped.body), `{"items":[{"id":"p"}],"timeMax":"2026-01-02T00:00:00Z","timeMin":"2026-01-01T00:00:00Z"}`)
}

// The canonical line of one JSON text, or "refused".
@(private = "file")
canonical :: proc(a: mem.Allocator, text: string, token := "") -> string {
	v, e := json_parse(transmute([]u8)text, a)
	if e != .None {return "refused"}
	out := make([dynamic]u8, a)
	switch json_line(&out, v, token) {
	case .Memory: return "memory"
	case .Unsafe: return len(out) == 0 ? "unsafe" : "unsafe with output"
	case .None:
	}
	return strings.trim_suffix(string(out[:]), "\n")
}

@(test)
json_canonical :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	testing.expect_value(t, canonical(a, `{"z":[{"z":1,"a":2}],"a":3}`), `{"a":3,"z":[{"a":2,"z":1}]}`)
	testing.expect_value(t, canonical(a, " [ 18446744073709551616 , 1.0,\n1e400, -0, true, false, null, {}, [] ] "), `[18446744073709551616,1.0,1e400,-0,true,false,null,{},[]]`)
	testing.expect_value(t, canonical(a, `"\u0041\ud83d\ude00\/"`), "\"A\U0001F600/\"")
	testing.expect_value(t, canonical(a, `"\b\f\n\r\t\u0001\"\\"`), `"\b\f\n\r\t\u0001\"\\"`)
	for text in ([]string{`"\ud800"`, `"\udc00"`, `{"a":1,"a":2}`, `{"a":1,"\u0061":2}`, `{} x`, `01`, `"\x"`, `[1,]`, `{"a":1,}`, `1.`, `.5`, `+1`, `{a:1}`, `"`, "\"\x01\"", "\"\xff\"", ""}) {
		testing.expectf(t, canonical(a, text) == "refused", "%q", text)
	}
	for depth in ([]int{128, 129}) {
		open, _ := strings.repeat("[", depth, a)
		close, _ := strings.repeat("]", depth, a)
		text, _ := strings.concatenate({open, close}, a)
		testing.expect_value(t, canonical(a, text), depth == 128 ? text : "refused")
	}
	check_member_budget(t)
}

// "[0,0,...]" with n elements.
@(private = "file")
zeros :: proc(a: mem.Allocator, n: int) -> []u8 {
	b := strings.builder_make(a)
	strings.write_byte(&b, '[')
	for i in 0 ..< n {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_byte(&b, '0')
	}
	strings.write_byte(&b, ']')
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
check_member_budget :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	// Five members and elements: a, 1, 2, b and c.
	for c in ([]struct{text: string, members: int}{{`[0,0,0]`, 3}, {`{"a":[1,2],"b":{"c":3}}`, 5}}) {
		_, exact := json_parse(transmute([]u8)c.text, a, c.members)
		testing.expect_value(t, exact, Json_Error.None)
		_, over := json_parse(transmute([]u8)c.text, a, c.members - 1)
		testing.expect_value(t, over, Json_Error.Limit)
	}
	f := Failing{backing = a, fail_at = 1}
	_, refused := json_parse(transmute([]u8)string(`[0]`), mem.Allocator{failing_proc, &f}, 1)
	testing.expect_value(t, refused, Json_Error.Memory)

	// The tree of N members takes at most 4 N * size_of(Member) bytes, in one
	// dense array and in many small ones: 3333 * [0,0] is 9999 members.
	N :: 10_000
	siblings := strings.builder_make(a)
	strings.write_byte(&siblings, '[')
	for i in 0 ..< 3333 {
		if i > 0 {strings.write_byte(&siblings, ',')}
		strings.write_string(&siblings, "[0,0]")
	}
	strings.write_byte(&siblings, ']')
	for body in ([][]u8{zeros(a, N), transmute([]u8)strings.to_string(siblings)}) {
		tree: virtual.Arena
		ta := open_arena(t, &tree)
		_, e := json_parse(body, ta, N)
		testing.expect_value(t, e, Json_Error.None)
		testing.expectf(t, tree.total_used <= 4 * N * size_of(Member) + 4096, "tree of %d bytes", tree.total_used)
		virtual.arena_destroy(&tree)
	}

	for over in 0 ..= 1 {
		out := make([dynamic]u8, a)
		body := zeros(a, MAX_RESPONSE_MEMBERS + over)
		st := render(body, "synthetic", false, a, &out)
		testing.expect_value(t, st, over == 0 ? Status.Ok : Status.Too_Large)
		testing.expect_value(t, len(out), over == 0 ? len(body) + 1 : 0)
	}
}

@(test)
token_hidden :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	testing.expect_value(t, canonical(a, `"x abc/dabc/d y"`, "abc/d"), `"x [REDACTED][REDACTED] y"`)
	testing.expect_value(t, canonical(a, `"abc%2Fd"`, "abc/d"), `"[REDACTED]"`)
	testing.expect_value(t, canonical(a, `"\u0061bc/d"`, "abc/d"), `"[REDACTED]"`)
	testing.expect_value(t, canonical(a, `{"v":["abc/d"]}`, "abc/d"), `{"v":["[REDACTED]"]}`)
	testing.expect_value(t, canonical(a, `{"abc/d":1}`, "abc/d"), "unsafe")
	testing.expect_value(t, canonical(a, `{"a\"b":1}`, `a"b`), "unsafe")
	testing.expect_value(t, canonical(a, `12`, "12"), "unsafe")
	testing.expect_value(t, canonical(a, `"RED"`, "RED"), "unsafe")
	testing.expect_value(t, canonical(a, `"abc"`, ""), `"abc"`)

	// A '%' of the token may be written as %25 or as itself, and both readings
	// must be followed.
	T :: "canary-%25Z"
	for text in ([]string{`"canary-%25Z"`, `"canary-%25%5A"`, `"canary-%2525Z"`, `"canary-%\u0032\u0035Z"`, `"\u0063anary-%2525Z"`, `"%63anary-%25Z"`}) {
		testing.expectf(t, canonical(a, text, T) == `"[REDACTED]"`, "%s: %s", text, canonical(a, text, T))
	}
	testing.expect_value(t, canonical(a, `"x canary-%25%5A y canary-%25Z"`, T), `"x [REDACTED] y [REDACTED]"`)
	for text in ([]string{`"canary-%25Y"`, `"canary-%24Z"`, `"canary-%2524Z"`, `"canary-%2"`}) {
		testing.expect_value(t, canonical(a, text, T), text)
	}
	for text in ([]string{`{"canary-%25Z":1}`, `{"canary-%25%5A":1}`, `{"canary-%2525Z":1}`}) {
		testing.expect_value(t, canonical(a, text, T), "unsafe")
	}
	// Of two readings from one start the longer one is taken, so that no digit of a
	// written %25 is left behind. An encoding may also start before the literal
	// byte that completes first.
	for c in ([]struct{token, text, want: string}{
		{"canary-%25", `"canary-%2525"`, `"[REDACTED]"`},
		{"canary-%", `"canary-%25"`, `"[REDACTED]"`},
		{"canary-%25", `"canary-%25"`, `"[REDACTED]"`},
		{"3", `"%33"`, `"[REDACTED]"`},
		{"3", `"x%33y"`, `"x[REDACTED]y"`},
		{"canary-%25", `"x canary-%2525canary-%2525 y"`, `"x [REDACTED][REDACTED] y"`},
		{"canary-%25", `"canary-%25canary-%2525."`, `"[REDACTED][REDACTED]."`},
	}) {
		testing.expectf(t, canonical(a, c.text, c.token) == c.want, "%s: %s", c.text, canonical(a, c.text, c.token))
	}
	// A failed search table publishes nothing.
	v, e := json_parse(transmute([]u8)string(`["a","canary-%25Z"]`), a)
	testing.expect_value(t, e, Json_Error.None)
	for n in 1 ..= 2 {
		f := Failing{backing = a, fail_at = n}
		out := make([dynamic]u8, a)
		testing.expect_value(t, json_line(&out, v, T, mem.Allocator{failing_proc, &f}), Write_Error.Memory)
		testing.expect_value(t, len(out), 0)
	}
	check_token_work(t)
}

// The work of one search, counted by the matcher.
@(private = "file")
search :: proc(t: ^testing.T, a: mem.Allocator, token, text: string) -> (steps, start, end: int, found: bool) {
	m: Matcher
	testing.expect(t, matcher_init(&m, token, a), "memory")
	defer matcher_destroy(&m)
	start, end, found = matcher_find(&m, text, 0)
	return m.steps, start, end, found
}

@(private = "file")
check_token_work :: proc(t: ^testing.T) {
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	// T = 1000 bytes, 16 words. The text is a near match at every byte.
	run, _ := strings.repeat("a", 999, a)
	token, _ := strings.concatenate({run, "b"}, a)
	for b in ([]int{20_000, 40_000}) {
		near, _ := strings.repeat("a", b, a)
		steps, _, _, found := search(t, a, token, near)
		testing.expect(t, !found, "no occurrence")
		testing.expectf(t, steps >= b && steps <= 2 * b, "%d bytes took %d comparisons", b, steps)

		matched, _ := strings.concatenate({near, "b"}, a)
		_, start, end, hit := search(t, a, token, matched)
		testing.expect(t, hit && start == b - 999 && end == b + 1, "the occurrence at the end")

		// With a '%' every state is followed: at most one word step per byte and word.
		mixed, _ := strings.concatenate({"%", near}, a)
		slow, _, _, none := search(t, a, token, mixed)
		testing.expect(t, !none, "no occurrence after a '%'")
		testing.expectf(t, slow <= 16 * len(mixed), "%d bytes took %d word steps", len(mixed), slow)

		// An occurrence after a '%' also costs 8 T + 1 positions for its bounds.
		ended, _ := strings.concatenate({mixed, "b"}, a)
		bounded, first, last, seen := search(t, a, token, ended)
		testing.expect(t, seen && first == len(ended) - 1000 && last == len(ended), "the occurrence after a '%'")
		testing.expectf(t, bounded <= 16 * (len(ended) + 8 * 1000 + 1), "%d bytes took %d word steps", len(ended), bounded)

		// Text without states costs one word per byte.
		other, _ := strings.repeat("x", b, a)
		plain, _ := strings.concatenate({"%", other}, a)
		cheap, _, _, _ := search(t, a, token, plain)
		testing.expect_value(t, cheap, len(plain))
	}
}

@(test)
change_table :: proc(t: ^testing.T) {
	answered :: proc(status: int, retry_after: i64 = -1, readable := true, rate_limited := false) -> Evidence {
		return {kind = .Answered, status = status, retry_after = retry_after, readable = readable, rate_limited = rate_limited}
	}
	wait :: proc(ms: i64) -> Step {return {kind = .Wait, wait_ms = ms}}
	end :: proc(o: Outcome) -> Step {return {kind = .Done, outcome = o}}
	check :: proc(t: ^testing.T, e: Evidence, before: int, want: Step, after: int, loc := #caller_location) {
		for renewed in ([]bool{false, true}) {
			c := Change{retries = before, renewed = renewed}
			testing.expect_value(t, change_next(&c, e), want, loc = loc)
			testing.expect_value(t, c, Change{retries = after, renewed = renewed}, loc = loc)
		}
	}
	for r in ([]int{0, 2, 3}) {
		check(t, {}, r, end(.Unknown), r) // the zero value is Lost
		check(t, {kind = .Not_Sent}, r, end(.Not_Sent), r)
		check(t, answered(200), r, end(.Applied), r)
		check(t, answered(299), r, end(.Applied), r)
		check(t, answered(200, readable = false), r, end(.Applied_Unread), r)
		check(t, answered(101), r, end(.Unknown), r)
		check(t, answered(500), r, end(.Unknown), r)
		check(t, answered(503, 2), r, end(.Unknown), r)
		check(t, answered(307), r, end(.Refused), r)
		check(t, answered(403), r, end(.Refused), r)
		check(t, answered(404), r, end(.Refused), r)
		check(t, answered(429, 61), r, end(.Rate_Limited), r)
		check(t, answered(429, max(i64)), r, end(.Rate_Limited), r)
		check(t, answered(429, readable = false), r, end(.Rate_Limited), r)
		check(t, answered(403, 61, rate_limited = true), r, end(.Rate_Limited), r)
	}
	check(t, {kind = .Not_Sent, transient = true}, 0, wait(500), 1)
	check(t, {kind = .Not_Sent, transient = true}, 2, wait(2000), 3)
	check(t, {kind = .Not_Sent, transient = true}, 3, end(.Not_Sent), 3)
	check(t, answered(429), 0, wait(500), 1)
	check(t, answered(429), 1, wait(1000), 2)
	check(t, answered(429), 2, wait(2000), 3)
	check(t, answered(429), 3, end(.Rate_Limited), 3)
	check(t, answered(429, 0), 0, wait(0), 1)
	check(t, answered(429, 60), 2, wait(60_000), 3)
	check(t, answered(429, 2), 3, end(.Rate_Limited), 3)
	check(t, answered(403, rate_limited = true), 0, wait(500), 1)
	check(t, answered(403, 2, rate_limited = true), 2, wait(2000), 3)
	check(t, answered(403, rate_limited = true), 3, end(.Rate_Limited), 3)
	for r in ([]int{0, 2, 3}) {
		c := Change{retries = r}
		testing.expect_value(t, change_next(&c, answered(401)), Step{kind = .Renew})
		testing.expect_value(t, c, Change{retries = r, renewed = true})
		testing.expect_value(t, change_next(&c, answered(401)), end(.Unauthorized))
		testing.expect_value(t, c, Change{retries = r, renewed = true})
	}
}

// The evidence of a 429 whose body failed ends the change: the delay it asked
// for is not known.
@(test)
cut_rate_limit_ends :: proc(t: ^testing.T) {
	for code in ([]transport.Code{.Protocol, .Too_Large}) {
		env: Env
		resp: transport.Response
		f := transport.Failure{code = code, delivery = .Answered, status = 429}
		c: Change
		step := change_next(&c, evidence(&env, &resp, f, "synthetic", context.temp_allocator))
		testing.expect_value(t, step, Step{kind = .Done, outcome = .Rate_Limited})
		testing.expect_value(t, c, Change{})
		testing.expect_value(t, env.http, 429)
	}
}

// Refuses the allocation with number fail_at and passes on every other one.
@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	calls:   int,
	fail_at: int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
failed_allocations :: proc(t: ^testing.T) {
	check_saved_summary_allocations(t)
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	event := `{"summary":"a\nb","conferenceData":{"createRequest":{}},"attendees":[{"email":"a"},{"email":"b"}]}`
	failures := 0
	for n in 1 ..< 500 {
		f := Failing{backing = a, fail_at = n}
		p, st := prepare({"create", "primary", event}, mem.Allocator{failing_proc, &f})
		if f.calls < n {
			testing.expect_value(t, st, Status.Ok)
			testing.expect(t, strings.has_prefix(string(p.body), `{"attendees":[{"email":"a"},{"email":"b"}],"conferenceData":{"createRequest":{"requestId":"`), "whole body")
			testing.expect(t, strings.has_suffix(string(p.body), `"}},"summary":"a\nb"}`), "whole body")
			testing.expect(t, failures > 0, "something was refused")
			return
		}
		failures += 1
		testing.expectf(t, st == .Memory && p.url == "" && p.body == nil, "allocation %d: %v", n, st)
	}
	testing.expect(t, false, "never succeeded")
}

// The test runner tracks leaks, but does not check sizes passed to free or resize.
@(private = "file")
Summary_Allocations :: struct {
	backing: mem.Allocator,
	sizes: map[rawptr]int,
	bad_sizes: int,
}

@(private = "file")
summary_checked_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Summary_Allocations)(data)
	#partial switch mode {
	case .Free, .Resize, .Resize_Non_Zeroed:
		if old != nil {
			want, known := s.sizes[old]
			if !known || old_size != want {s.bad_sizes += 1}
		}
	}
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if err != nil {return bytes, err}
	#partial switch mode {
	case .Free:
		delete_key(&s.sizes, old)
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if old != nil {delete_key(&s.sizes, old)}
		if bytes != nil {s.sizes[raw_data(bytes)] = size}
	}
	return bytes, nil
}

@(private = "file")
check_saved_summary_allocations :: proc(t: ^testing.T) {
	cases := []struct{body, want: string}{
		{`{"summary":"a\nb","attendees":[{"email":"a@example.test"},{}],"description":"private"}`,
			`  "attendees": ["a@example.test","(email omitted)"]` + "\n" +
			`  "description": (included)` + "\n" + `  "summary": "a\nb"` + "\n"},
		{`["raw",0]`, "  Body is a JSON value.\n"},
		{`{}`, ""},
		{"", ""},
	}
	arena: virtual.Arena
	a := open_arena(t, &arena)
	defer virtual.arena_destroy(&arena)
	for c in cases {
		selection := spec.Selection{id = .Raw_Write}
		selection.args[.Method] = "PATCH"
		selection.args[.Path] = "calendars/primary/events/e"
		selection.args[.Access] = "write"
		selection.args[.Body] = c.body
		prepared, st := prepare_saved(selection, "work", a)
		if !testing.expect_value(t, st, Status.Ok) {continue}
		frozen, fst := freeze_saved(&prepared, a)
		if !testing.expect_value(t, fst, Status.Ok) {continue}

		completed := false
		for n in 1 ..< 64 {
			s := Summary_Allocations{backing = context.allocator}
			defer delete(s.sizes)
			f := Failing{backing = {summary_checked_proc, &s}, fail_at = n}
			details, ok := saved_summary(&frozen, {failing_proc, &f})
			if f.calls < n {
				testing.expect(t, ok, "summary succeeds when no allocation is refused")
				testing.expect_value(t, string(details[:]), c.want)
				testing.expect_value(t, len(s.sizes), 1 if c.want != "" else 0)
				completed = true
			} else {
				testing.expectf(t, !ok && cap(details) == 0, "allocation %d returned a partial summary", n)
				testing.expect_value(t, len(s.sizes), 0)
			}
			delete(details)
			testing.expect_value(t, s.bad_sizes, 0)
			testing.expect_value(t, len(s.sizes), 0)
			if completed {break}
		}
		testing.expect(t, completed, "summary allocation sweep never succeeded")
	}
}
