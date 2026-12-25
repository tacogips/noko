#+test
package connector_notion

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import registry "../registry"
import transport "../transport"

@(private = "file")
ID :: "00000000-0000-4000-8000-000000000001"

@(private = "file")
compacted :: proc(t: ^testing.T, input: string, loc := #caller_location) -> string {
	s: Sink
	s.b.buf.allocator = context.temp_allocator
	testing.expect(t, compact(&s, input), "refused", loc = loc)
	testing.expect(t, !s.failed, loc = loc)
	return strings.to_string(s.b)
}

@(test)
compact_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	got := compacted(t, `{ "a" : [1, 2.50,-3e2] , "b\/c":"\u0041\u0022\u005c\u00e9" }`)
	testing.expect_value(t, got, `{"a":[1,2.50,-3e2],"b/c":"A\"\\\u00e9"}`)
	testing.expect_value(t, compacted(t, got), got)
	testing.expect_value(t, compacted(t, " [ 100000000000000000000 ]\r\n\t"), "[100000000000000000000]")
	testing.expect_value(t, compacted(t, "\"a\u202eb\""), `"a\u202eb"`)
	testing.expect_value(t, compacted(t, "\"\u0085\""), `"\u0085"`)
	testing.expect_value(t, compacted(t, "\"\U000E0041\""), `"\udb40\udc41"`)
	testing.expect_value(t, compacted(t, "\"\u007f \u00e9\""), "\"\\u007f \u00e9\"")
	// An escaped backslash does not start a \u escape.
	testing.expect_value(t, compacted(t, `"\\u0041\n"`), `"\\u0041\n"`)
	deep_open := strings.repeat("[", 129, context.temp_allocator)
	deep_close := strings.repeat("]", 129, context.temp_allocator)
	deep := strings.concatenate({deep_open, deep_close}, context.temp_allocator)
	for bad in ([]string {
		`[1,]`, `{"a":1,}`, `{} {}`, "{}\x00", "\"a\x00\"", "\"\xff\"", `NaN`, `[01]`, `// x`, "", "\uFEFF{}", "\"a\tb\"", deep,
	}) {
		s: Sink
		s.b.buf.allocator = context.temp_allocator
		testing.expectf(t, !compact(&s, bad), "accepted %q", bad)
		testing.expect_value(t, len(s.b.buf), 0)
	}
}

@(test)
member_values :: proc(t: ^testing.T) {
	object := `{"first":{"x":[1,{"y":"}"}]},"mid":"a,}\"b","last":-1.5}`
	for row in ([][2]string {
		{"first", `{"x":[1,{"y":"}"}]}`},
		{"mid", `"a,}\"b"`},
		{"last", `-1.5`},
	}) {
		value, ok := member(object, row[0])
		testing.expect(t, ok, row[0])
		testing.expect_value(t, value, row[1])
	}
	for name in ([]string{"x", "y", "missing", ""}) {
		_, ok := member(object, name)
		testing.expectf(t, !ok, "found %q", name)
	}
	_, empty := member(`{}`, "a")
	testing.expect(t, !empty)
}

@(private = "file")
planned :: proc(t: ^testing.T, name, input, path, body: string, loc := #caller_location) {
	op, found := operation_find(name)
	testing.expect(t, found, name, loc = loc)
	p: Plan
	defer plan_close(&p)
	f := plan_open(&p, op, input)
	testing.expect_value(t, f.status, Status.Ok, loc = loc)
	testing.expect_value(t, p.path, path, loc = loc)
	testing.expect_value(t, p.body, body, loc = loc)
}

@(test)
plan_paths :: proc(t: ^testing.T) {
	I :: `{"id":"` + ID + `"}`
	planned(t, "searchPages", "", "search", `{"filter":{"property":"object","value":"page"}}`)
	planned(t, "searchDataSources", `{"startCursor":"c","query":"a b","pageSize":100}`, "search",
		`{"filter":{"property":"object","value":"data_source"},"page_size":100,"query":"a b","start_cursor":"c"}`)
	planned(t, "page", I, "pages/" + ID, "")
	planned(t, "pageMarkdown", I, "pages/" + ID + "/markdown", "")
	planned(t, "pageProperty", `{"id":"` + ID + `","propertyId":"a%2Fb"}`, "pages/" + ID + "/properties/a%2Fb", "")
	planned(t, "pageProperty", `{"id":"` + ID + `","propertyId":"a.b","pageSize":1}`, "pages/" + ID + "/properties/a%2Eb?page_size=1", "")
	planned(t, "block", I, "blocks/" + ID, "")
	planned(t, "blockChildren", `{"id":"` + ID + `","pageSize":2,"startCursor":"fixture+cursor/="}`,
		"blocks/" + ID + "/children?page_size=2&start_cursor=fixture%2Bcursor%2F%3D", "")
	planned(t, "blockChildren", `{"id":"` + ID + `","pageSize":null,"startCursor":"-._~"}`,
		"blocks/" + ID + "/children?start_cursor=-._~", "")
	planned(t, "findChildPage", `{"parentId":"` + ID + `","title":"T"}`, "", "")
	planned(t, "fileUpload", I, "file_uploads/" + ID, "")
	planned(t, "downloadBlockFile", I, "blocks/" + ID, "")
	planned(t, "downloadBlockImage", I, "blocks/" + ID, "")
	planned(t, "database", I, "databases/" + ID, "")
	planned(t, "dataSource", I, "data_sources/" + ID, "")
	planned(t, "queryDataSource",
		`{"id":"` + ID + `","sorts":[],"filter":{"number":{"equals":100000000000000000000}}}`,
		"data_sources/" + ID + "/query",
		`{"filter":{"number":{"equals":100000000000000000000}},"sorts":[]}`)
	planned(t, "queryDataSource", I, "data_sources/" + ID + "/query", `{}`)
	planned(t, "comments", `{"id":"` + ID + `","pageSize":5}`, "comments?block_id=" + ID + "&page_size=5", "")
	planned(t, "comment", I, "comments/" + ID, "")
	planned(t, "page", `{"id":"0000000000004000800000000000000A"}`, "pages/0000000000004000800000000000000A", "")
}

@(private = "file")
refused :: proc(t: ^testing.T, name, input, argument: string, loc := #caller_location) {
	op, _ := operation_find(name)
	p: Plan
	defer plan_close(&p)
	f := plan_open(&p, op, input)
	testing.expect_value(t, f.status, Status.Invalid_Argument, loc = loc)
	testing.expect_value(t, f.argument, argument, loc = loc)
	testing.expect(t, !p.open, loc = loc)
}

@(test)
plan_refusals :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	with_id :: proc(rest: string) -> string {
		return strings.concatenate({`{"id":"`, ID, `",`, rest, `}`}, context.temp_allocator)
	}
	for bad in ([]string{"0", "101", "010", "10.0", `"10"`, "18446744073709551626", "-1", "1e1"}) {
		// 010 is not JSON at all, so the whole input is named.
		refused(t, "blockChildren", with_id(strings.concatenate({`"pageSize":`, bad}, context.temp_allocator)), bad == "010" ? "input" : "pageSize")
	}
	refused(t, "blockChildren", with_id(`"startCursor":""`), "startCursor")
	long_cursor := strings.repeat("c", 2001, context.temp_allocator)
	refused(t, "blockChildren", with_id(strings.concatenate({`"startCursor":"`, long_cursor, `"`}, context.temp_allocator)), "startCursor")
	for id in ([]string{"../../secret", "{" + ID + "}", "urn:uuid:" + ID, "0000000000004000800000000000000"}) {
		refused(t, "page", strings.concatenate({`{"id":"`, id, `"}`}, context.temp_allocator), "id")
	}
	for property in ([]string{"%XX", "%", "%FF", ""}) {
		refused(t, "pageProperty", with_id(strings.concatenate({`"propertyId":"`, property, `"`}, context.temp_allocator)), "propertyId")
	}
	refused(t, "queryDataSource", with_id(`"filter":[]`), "filter")
	refused(t, "queryDataSource", with_id(`"sorts":{}`), "sorts")
	refused(t, "page", with_id(`"other":1`), "argument")
	refused(t, "page", with_id(`"title":"T"`), "argument")
	refused(t, "findChildPage", strings.concatenate({`{"parentId":"`, ID, `","title":"T","x":1}`}, context.temp_allocator), "argument")
	refused(t, "page", strings.concatenate({`{"id":"`, ID, `","id":"`, ID, `"}`}, context.temp_allocator), "input")
	refused(t, "page", `[]`, "input")
	refused(t, "page", `{`, "input")
	refused(t, "page", strings.repeat(" ", 500_001, context.temp_allocator), "input")
	refused(t, "page", ``, "id")
	refused(t, "page", `{"id":null}`, "id")
	refused(t, "findChildPage", `{"title":"T"}`, "parentId")

	title :: proc(runes: int) -> string {
		return strings.concatenate({`{"parentId":"`, ID, `","title":"`, strings.repeat("\u00e9", runes, context.temp_allocator), `"}`}, context.temp_allocator)
	}
	op, _ := operation_find("findChildPage")
	p: Plan
	defer plan_close(&p)
	testing.expect_value(t, plan_open(&p, op, title(2000)).status, Status.Ok)
	testing.expect_value(t, len(p.title), 4000)
	refused(t, "findChildPage", title(2001), "title")
}

@(test)
file_urls :: proc(t: ^testing.T) {
	P :: "https://prod-files-secure.s3.us-west-2.amazonaws.com"
	S :: "https://s3.us-west-2.amazonaws.com"
	for url in ([]string{P + "/a?x=1", P + ":443/a", P + "/a?x=%2F..", S + "/secure.notion-static.com/a"}) {
		testing.expectf(t, trusted_file_url(url), "refused %q", url)
	}
	for url in ([]string {
		"http://prod-files-secure.s3.us-west-2.amazonaws.com/a",
		"https://evil.test/a",
		"https://evil@prod-files-secure.s3.us-west-2.amazonaws.com/a",
		P + "/a%2Fb",
		P + "/a%5cb",
		P + "/%2E%2E/a",
		P + "/a/../b",
		P + "/a#x",
		P + "/a\\b",
		P + "/a b",
		P + ":444/a",
		P + ".evil.test/a",
		P,
		P + "?x=1",
		S + "/other-bucket/a",
	}) {
		testing.expectf(t, !trusted_file_url(url), "accepted %q", url)
	}
}

@(test)
image_types :: proc(t: ^testing.T) {
	for row in ([]struct {
		data, want: string,
		least:      int, // the shortest prefix that is still the type
	} {
		{"\x89PNG\r\n\x1a\n", "image/png", 8},
		{"\xff\xd8\xff", "image/jpeg", 3},
		{"GIF87a", "image/gif", 6},
		{"GIF89a", "image/gif", 6},
		{"RIFF\x00\x00\x00\x00WEBP", "image/webp", 12},
	}) {
		bytes := mem.byte_slice(raw_data(row.data), len(row.data))
		testing.expect_value(t, image_type(bytes), row.want)
		testing.expect_value(t, image_type(bytes[:row.least - 1]), "")
	}
	text := "plain text, not an image"
	testing.expect_value(t, image_type(mem.byte_slice(raw_data(text), len(text))), "")
	testing.expect_value(t, image_type(nil), "")
}

@(private = "file")
answered :: proc(status: int, header := "", body := "", token := "") -> Fault {
	return classify(.None, status, -1, header, mem.byte_slice(raw_data(body), len(body)), {token}, 1000)
}

@(test)
faults :: proc(t: ^testing.T) {
	every_held_token_is_replaced(t)
	for row in ([]struct {
		status: int,
		want:   Status,
	} {
		{200, .Ok}, {204, .Ok}, {302, .Bad_Response}, {400, .Refused}, {401, .Token_Refused}, {403, .Forbidden},
		{404, .Not_Found}, {409, .Refused}, {429, .Rate_Limited}, {500, .Unavailable}, {503, .Unavailable},
	}) {
		f := answered(row.status)
		testing.expect_value(t, f.status, row.want)
		testing.expect_value(t, f.http_status, row.status)
		testing.expect_value(t, f.retry_after, i64(-1))
	}
	for row in ([]struct {
		code:   transport.Code,
		status: int,
		want:   Status,
	} {
		{.Timeout, 0, .Timed_Out}, {.Cancelled, 0, .Cancelled}, {.Memory, 0, .Memory}, {.Unsupported, 0, .Unsupported},
		{.Too_Large, 0, .Too_Large}, {.Too_Large, 200, .Too_Large}, {.Too_Large, 404, .Not_Found},
		{.Encoding, 200, .Bad_Response}, {.Protocol, 0, .Bad_Response}, {.Invalid_Request, 0, .Invalid_Argument},
		{.Io, 0, .Network}, {.Connect, 0, .Network}, {.Tls_Validation, 0, .Network}, {.Host_Refused, 0, .Network},
		{.Rate_Limited, 429, .Rate_Limited}, {.Rate_Limited, 503, .Unavailable},
	}) {
		testing.expect_value(t, classify(row.code, row.status, -1, "", nil, nil, 0).status, row.want)
	}
	testing.expect_value(t, answered(429, "86400").retry_after, i64(86400))
	testing.expect_value(t, answered(429, "86401").retry_after, i64(-1))
	testing.expect_value(t, answered(503, "7").retry_after, i64(7))
	testing.expect_value(t, answered(500, "7").retry_after, i64(-1))
	testing.expect_value(t, classify(.Rate_Limited, 429, 86400, "", nil, nil, 0).retry_after, i64(86400))
	testing.expect_value(t, classify(.Rate_Limited, 429, 86401, "", nil, nil, 0).retry_after, i64(-1))

	a_code_that_holds_a_token_is_dropped(t)

	f := answered(404, "", `{"object":"error","code":"object_not_found","message":"gone"}`)
	testing.expect_value(t, string(f.code[:f.code_n]), "object_not_found")
	testing.expect_value(t, string(f.message[:f.message_n]), "gone")
	f = answered(400, "", `{"code":"Not_plain","message":3}`)
	testing.expect_value(t, f.code_n, 0)
	testing.expect_value(t, f.message_n, 0)
	f = answered(400, "", "<html>")
	testing.expect_value(t, f.message_n, 0)

	defer free_all(context.temp_allocator)
	// 511 bytes and a two byte rune: the cut must not split it.
	long := strings.concatenate({`{"message":"`, strings.repeat("a", 511, context.temp_allocator), "\u00e9z\"}"}, context.temp_allocator)
	f = answered(400, "", long)
	testing.expect_value(t, f.message_n, 511)
	// The token is replaced before the cut, so no prefix of it stays.
	token := "ntn_canary_0123456789"
	echo := strings.concatenate({`{"message":"`, strings.repeat("a", 500, context.temp_allocator), token, `"}`}, context.temp_allocator)
	f = answered(400, "", echo, token)
	testing.expect_value(t, f.message_n, 510)
	testing.expect_value(t, string(f.message[500:510]), REDACTED)

	want := transport.Limits {
		body           = 16 * 1024 * 1024,
		error_body     = 64 * 1024,
		connect        = 10 * time.Second,
		head           = 60 * time.Second,
		idle           = 60 * time.Second,
		total          = 60 * time.Second,
		redirects      = 0,
		attempts       = 3,
		max_retry_wait = 30 * time.Second,
	}
	testing.expect_value(t, read_limits(MAX_BODY), want)
	want.body = 20 * 1024 * 1024
	testing.expect_value(t, read_limits(MAX_FILE), want)
}

@(private = "file")
parsed :: proc(line: string) -> (Request, bool) {
	words := strings.fields(line, context.temp_allocator)
	return cli_parse(words)
}

@(test)
command_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for row in ([]struct {
		line: string,
		want: Request,
	} {
		{"", {verb = .Help, account = "default"}},
		{"help", {verb = .Help, account = "default"}},
		{"--help", {verb = .Help, account = "default"}},
		{"-h", {verb = .Help, account = "default"}},
		{"page", {verb = .Read, account = "default", operation = "page"}},
		{"page {}", {verb = .Read, account = "default", operation = "page", json = "{}"}},
		{"--account work page -", {verb = .Read, account = "work", operation = "page", json = "-", input = .Json}},
		{"--account=work page", {verb = .Read, account = "work", operation = "page"}},
		{"auth login", {verb = .Login, account = "default", input = .Token}},
		{"auth login --account work", {verb = .Login, account = "work", input = .Token}},
		{"auth accounts", {verb = .Accounts, account = "default"}},
		{"auth logout --account=work", {verb = .Logout, account = "work"}},
	}) {
		got, ok := parsed(row.line)
		testing.expectf(t, ok && got == row.want, "%q: got %v %v", row.line, got, ok)
	}
	for line in ([]string {
		"--account", "--account work", "--account= page", "--account Work page", "--account a --account b page",
		"page --account a", "page {} --account", "page {} {}", "--other page", "page --json",
		"--account a auth login", "auth", "auth status", "auth accounts --account a",
		"auth login --account a --account b", "auth login token", "auth logout extra",
	}) {
		_, ok := parsed(line)
		testing.expectf(t, !ok, "accepted %q", line)
	}
	_, empty := cli_parse({"--account", "", "page"})
	testing.expect(t, !empty)

	for row in ([]struct {
		operation, code: string,
	}{{"sendFileUpload", "CAPABILITY_DENIED"}, {"sendAttachmentUpload", "CAPABILITY_DENIED"}, {"nothing", "USAGE"}}) {
		r := Request{verb = .Read, account = "default", operation = row.operation, json = "-", input = .Json}
		out: Sink
		defer sink_destroy(&out)
		code, done := cli_refuse(&r, &out)
		testing.expect(t, done)
		testing.expect_value(t, code, 2)
		testing.expect(t, strings.contains(sink_text(&out), row.code), row.code)
	}
}

@(test)
token_rules :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a_label_that_filters_to_nothing_takes_the_cleaned_id(t)
	a :: proc(n: int) -> string {return strings.repeat("a", n, context.temp_allocator)}
	testing.expect(t, !token_ok(a(19)))
	testing.expect(t, token_ok(a(20)))
	testing.expect(t, token_ok(a(1024)))
	testing.expect(t, !token_ok(a(1025)))
	testing.expect(t, token_ok("secret_AZaz09-_0123456789"))
	testing.expect(t, token_ok("ntn_0123456789abcdefgh"))
	testing.expect(t, !token_ok("secret_abc\"0123456789"))
	testing.expect(t, !token_ok("secret_abc 0123456789"))
	testing.expect(t, !token_ok("1ecret_abc0123456789"))
	testing.expect(t, !token_ok("_ecret_abc0123456789"))
}

@(test)
catalog_matches_registry :: proc(t: ^testing.T) {
	family, found := registry.find(SERVICE)
	testing.expect(t, found)
	if !found {return}
	testing.expect_value(t, len(family.operations), len(OPERATIONS) + len(WRITES))
	if len(family.operations) != len(OPERATIONS) + len(WRITES) {return}
	for op, i in family.operations[:len(OPERATIONS)] {
		testing.expect_value(t, op.id, OPERATIONS[i].name)
		testing.expect_value(t, op.effect, registry.Effect.Read)
		testing.expect_value(t, op.scope, op.id == "comments" || op.id == "comment" ? "read_comments" : "read_content")
	}
	for op, i in family.operations[len(OPERATIONS):] {
		testing.expect_value(t, op.id, WRITES[i].name)
		destroys := op.id == "archivePage" || op.id == "deleteBlock"
		testing.expect_value(t, op.effect, destroys ? registry.Effect.Delete : registry.Effect.Write)
		insert := false
		switch op.id {
		case "createPage", "ensurePagePath", "appendBlocks", "createFileUpload", "createAttachmentUpload", "uploadLocalFile", "publishPage":
			insert = true
		}
		testing.expect_value(t, op.scope, insert ? "insert_content" : "update_content")
	}
	testing.expect_value(t, len(family.credential_hosts), 1)
	testing.expect_value(t, family.credential_hosts[0], API_HOST)
}

// Fails the nth allocation and every later one.
@(private = "file")
Countdown :: struct {
	backing:   mem.Allocator,
	remaining: int,
	refused:   bool,
}

@(private = "file")
countdown_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Countdown)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if c.remaining <= 0 {
			c.refused = true
			return nil, .Out_Of_Memory
		}
		c.remaining -= 1
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
memory_fails :: proc(t: ^testing.T) {
	a_published_value_is_whole_and_clean_or_absent(t)
	released_blocks_hold_no_token(t)

	op, _ := operation_find("queryDataSource")
	input := `{"id":"` + ID + `","filter":{"a":["b",{"c":"d\u0041"}]},"startCursor":"c","pageSize":3}`
	finished := false
	for n in 0 ..< 200 {
		countdown := Countdown{backing = context.allocator, remaining = n}
		p: Plan
		f := plan_open(&p, op, input, {countdown_proc, &countdown})
		if f.status == .Ok {
			testing.expect_value(t, p.path, "data_sources/" + ID + "/query")
			testing.expect_value(t, p.body, `{"filter":{"a":["b",{"c":"dA"}]},"page_size":3,"start_cursor":"c"}`)
		} else {
			testing.expect(t, countdown.refused)
			testing.expect(t, !p.open)
		}
		plan_close(&p)
		if !countdown.refused {
			testing.expect_value(t, f.status, Status.Ok)
			finished = true
			break
		}
	}
	testing.expect(t, finished, "plan_open never ran without a refusal")

	// cli_check: a failed allocation never lets a bad request pass as checked,
	// and a good request passes only when its plan was built.
	backing := context.allocator
	for good in ([]bool{true, false}) {
		finished = false
		for n in 0 ..< 200 {
			countdown := Countdown{backing = backing, remaining = n}
			r := Request{verb = .Read, account = "default", operation = "queryDataSource", json = good ? input : `{}`}
			done: bool
			code: int
			{
				context.allocator = runtime.Allocator{countdown_proc, &countdown}
				out: Sink
				code, done = cli_check(&r, "", &out)
				sink_destroy(&out)
			}
			if !good {testing.expect(t, done && code != 0)}
			if !countdown.refused {
				testing.expect_value(t, done, !good)
				testing.expect_value(t, code, good ? 0 : 2)
				finished = true
				break
			}
		}
		testing.expect(t, finished, "cli_check never ran without a refusal")
	}
}

@(private = "file")
every_held_token_is_replaced :: proc(t: ^testing.T) {
	Row :: struct {
		text:   string,
		tokens: []string,
		want:   string,
	}
	for row in ([]Row {
		{"a AAA b BBB c AAA", {"AAA", "BBB"}, "a [redacted] b [redacted] c [redacted]"},
		{"xxabcdexx", {"abc", "cde"}, "xx[redacted]xx"}, // overlapping
		{"abcab", {"bca", "abcab"}, "[redacted]"}, // one inside another
		{"aaaa", {"aa"}, "[redacted]"}, // overlapping with itself
		{"clean", {"AAA", ""}, "clean"},
		{"", {"AAA"}, ""},
		{"AAA", nil, "AAA"},
	}) {
		out: Sink
		defer sink_destroy(&out)
		testing.expect(t, redacted(&out, row.text, row.tokens))
		testing.expectf(t, sink_text(&out) == row.want, "%q gave %q", row.text, sink_text(&out))
	}
	out: Sink
	defer sink_destroy(&out)
	nine := [MAX_TOKENS + 1]string{}
	testing.expect(t, !redacted(&out, "x", nine[:]))

	s: Session
	defer session_destroy(&s)
	names := [?]string{"t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7"}
	for name in names {testing.expect_value(t, hold_token(&s, name), Status.Ok)}
	testing.expect_value(t, hold_token(&s, "t3"), Status.Ok) // held once
	testing.expect_value(t, s.tokens_n, MAX_TOKENS)
	testing.expect_value(t, hold_token(&s, "t8"), Status.Store_Failed)
	list: [MAX_TOKENS]string
	held := held_tokens(&s, &list)
	testing.expect_value(t, len(held), MAX_TOKENS)
	testing.expect_value(t, held[7], "t7")
}

@(private = "file")
a_label_that_filters_to_nothing_takes_the_cleaned_id :: proc(t: ^testing.T) {
	// The same 32 hex letters are a well formed token and a well formed id.
	TOKEN :: "abcdefabcdefabcdefabcdefabcdefab"
	testing.expect(t, token_ok(TOKEN) && uuid_ok(TOKEN))
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	for row in ([]struct {
		name, id, want: string,
	}{
		{"\n", TOKEN, "[redacted]"},
		{"\u0007\t", ID, ID},
		{"", ID, ID},
		{"W\n", TOKEN, "W"},
	}) {
		bot := make(json.Object, allocator)
		bot["workspace_name"] = json.String(row.name)
		user := make(json.Object, allocator)
		user["bot"] = bot
		label, ok := label_of(user, row.id, TOKEN, allocator)
		testing.expect(t, ok)
		testing.expect_value(t, label, row.want)
	}
}

// A read that sends a token and writes a value that echoes it in two parts.
@(private = "file")
echoing :: proc(s: ^Session, p: ^Plan, value: ^Sink) -> Fault {
	if hold_token(s, "ntn_canary_publish_0123456789") != .Ok {return fault_of(.Memory)}
	put(value, `{"a":"ntn_canary_publish_0123456789","b":"`, strings.repeat("x", 4096, context.temp_allocator), `"}`)
	return fault_of(value.failed ? .Memory : .Ok)
}

// Every allocation of a published value is refused in turn: no part of it
// reaches the caller's sink, and nothing leaks (the test runner tracks that).
@(private = "file")
a_published_value_is_whole_and_clean_or_absent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	want := strings.concatenate({`kept:{"a":"[redacted]","b":"`, strings.repeat("x", 4096, context.temp_allocator), `"}`}, context.temp_allocator)
	finished := false
	for n in 0 ..< 64 {
		countdown := Countdown{backing = context.allocator, remaining = 1_000}
		// lifetime: countdown outlives the sink, the session and the value.
		allocator := mem.Allocator{countdown_proc, &countdown}
		out: Sink
		out.b.buf.allocator = allocator
		defer sink_destroy(&out)
		put(&out, "kept:")
		testing.expect(t, !out.failed)
		f: Fault
		{
			context.allocator = allocator
			countdown.remaining = n
			s: Session
			defer session_destroy(&s)
			p: Plan
			f = publish(&s, &p, &out, echoing)
		}
		testing.expect(t, !out.failed)
		if f.status == .Ok {
			testing.expect(t, sink_text(&out) == want, "the published value is wrong")
			finished = true
			break
		}
		testing.expect_value(t, f.status, Status.Memory)
		testing.expect_value(t, sink_text(&out), "kept:")
	}
	testing.expect(t, finished, "no allocation budget was enough")
}

// The provider echoes a sent token, of this or an earlier generation, where its
// error code belongs. No assertion here prints the code.
@(private = "file")
a_code_that_holds_a_token_is_dropped :: proc(t: ^testing.T) {
	OLDER :: "ntn_canary_older_0123456789"
	NEWER :: "ntn_canary_newer_0123456789"
	for held in ([]string{OLDER, NEWER}) {
		for code, i in ([]string {
			held,
			strings.concatenate({`\u006e`, held[1:]}, context.temp_allocator),
			strings.concatenate({"x_", held, "_y"}, context.temp_allocator),
		}) {
			body := strings.concatenate({`{"code":"`, code, `","message":"m `, held, `"}`}, context.temp_allocator)
			f := classify(.None, 400, -1, "", mem.byte_slice(raw_data(body), len(body)), {OLDER, NEWER}, 1000)
			testing.expect_value(t, f.status, Status.Refused)
			testing.expect_value(t, f.http_status, 400)
			testing.expectf(t, f.code_n == 0 && f.code == [MAX_PROVIDER_CODE]u8{}, "row %d keeps a code", i)
			testing.expectf(t, string(f.message[:f.message_n]) == "m " + REDACTED, "row %d: the message", i)
		}
	}
	body := `{"code":"validation_error","message":"no"}`
	f := classify(.None, 400, -1, "", mem.byte_slice(raw_data(body), len(body)), {OLDER, ""}, 1000)
	testing.expect_value(t, string(f.code[:f.code_n]), "validation_error")
}

// An allocator that always moves a resized block and looks for the marker in
// every block it releases. It refuses after `remaining` allocations.
@(private = "file")
Moving :: struct {
	backing:   mem.Allocator,
	marker:    string,
	remaining: int,
	seen:      bool,
}

@(private = "file")
moving_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Moving)(data) // lifetime: the Moving of the test, which outlives its blocks
	#partial switch mode {
	case .Free, .Resize, .Resize_Non_Zeroed:
		if old_memory != nil && strings.contains(string(([^]u8)(old_memory)[:old_size]), m.marker) {m.seen = true}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if m.remaining <= 0 {return nil, .Out_Of_Memory}
		m.remaining -= 1
	}
	if mode != .Resize && mode != .Resize_Non_Zeroed {
		return m.backing.procedure(m.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	block, err := m.backing.procedure(m.backing.data, .Alloc, size, alignment, nil, 0, loc)
	if err != nil {return nil, err}
	if old_memory != nil {
		mem.copy(raw_data(block), old_memory, min(old_size, size))
		_, _ = m.backing.procedure(m.backing.data, .Free, 0, alignment, old_memory, old_size, loc)
	}
	return block, nil
}

@(private = "file")
MOVED_TOKEN :: "ntn_canary_moving_0123456789"

@(private = "file")
answering :: proc(s: ^Session, p: ^Plan, value: ^Sink) -> Fault {
	if hold_token(s, MOVED_TOKEN) != .Ok {return fault_of(.Memory)}
	return append_answer(value, mem.byte_slice(raw_data(p.body), len(p.body)))
}

// A leading token followed by bytes that widen sixfold: no block released on
// success, on a refused reservation or on a failed publication holds the token.
@(private = "file")
released_blocks_hold_no_token :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	DELS :: 4000
	body := strings.concatenate({`{"a":"`, MOVED_TOKEN, `","b":"`, strings.repeat("\x7f", DELS, context.temp_allocator), `"}`}, context.temp_allocator)
	want := strings.concatenate({`kept:{"a":"[redacted]","b":"`, strings.repeat(`\u007f`, DELS, context.temp_allocator), `"}`}, context.temp_allocator)
	finished := false
	for n in 0 ..< 64 {
		moving := Moving{backing = context.allocator, marker = MOVED_TOKEN, remaining = 1_000}
		// lifetime: moving outlives the sink, the session and the value.
		allocator := mem.Allocator{moving_proc, &moving}
		out: Sink
		out.b.buf.allocator = allocator
		defer sink_destroy(&out)
		put(&out, "kept:")
		testing.expect(t, !out.failed)
		f: Fault
		{
			context.allocator = allocator
			moving.remaining = n
			s: Session
			defer session_destroy(&s)
			p := Plan{body = body}
			f = publish(&s, &p, &out, answering)
		}
		testing.expectf(t, !moving.seen, "budget %d released a block with the token", n)
		if f.status == .Ok {
			testing.expect(t, sink_text(&out) == want, "the published value is wrong")
			finished = true
			break
		}
		testing.expect_value(t, f.status, Status.Memory)
		testing.expect(t, sink_text(&out) == "kept:", "a partial value")
	}
	testing.expect(t, finished, "no allocation budget was enough")
}
