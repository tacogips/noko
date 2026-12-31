#+test
// Expected values come from RFC 7636, RFC 6749, the Rust scope table and
// docs/migration/noko-google-auth.md, never from the code under test.
package connector_google

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import auth "../auth"
import secret "../secret"

@(private = "file")
P :: "https://www.googleapis.com/auth/"
@(private = "file")
STATE :: "s3cretstate-s3cretstate-s3cretstate-s3creta"

@(test)
challenge_matches_rfc7636 :: proc(t: ^testing.T) {
	out: [43]u8
	challenge_of("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &out)
	testing.expect_value(t, string(out[:]), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
}

@(test)
scopes_match_the_rust_table :: proc(t: ^testing.T) {
	rows := [?]struct {
		text, scopes: string,
	} {
		{"gmail:reader", P + "gmail.readonly"},
		{"gmail:draft", P + "gmail.readonly " + P + "gmail.compose"},
		{"gmail:sender", P + "gmail.readonly " + P + "gmail.compose " + P + "gmail.send"},
		{"gmail:threads", P + "gmail.readonly " + P + "gmail.modify " + P + "gmail.insert"},
		{"gmail:message-box", "https://mail.google.com/"},
		{"docs:reader", P + "documents.readonly"},
		{"docs:writer", P + "documents"},
		{"sheets:reader", P + "spreadsheets.readonly"},
		{"sheets:writer", P + "spreadsheets"},
		{"drive:reader", P + "drive.readonly"},
		{"drive:writer", P + "drive.file"},
		{"calendar:reader", P + "calendar.events.readonly " + P + "calendar.calendarlist.readonly " + P + "calendar.freebusy"},
		{"google-service:reader", P + "cloud-platform.read-only"},
		{"google-service:writer", P + "cloud-platform"},
		{"google-service:deleter", P + "cloud-platform"},
		{"google-service:admin", P + "cloud-platform"},
		{"google-document-ocr:reader", P + "cloud-platform"},
		{"google-document-ocr:writer", P + "cloud-platform"},
		{"google-document-ocr:deleter", P + "cloud-platform"},
		{"google-storage:reader", P + "devstorage.read_only"},
		{"calendar:writer", P + "calendar.events " + P + "calendar.calendarlist.readonly " + P + "calendar.freebusy"},
	}
	for row in rows {
		need, ok := need_parse(row.text)
		testing.expectf(t, ok, "%s", row.text)
		scopes, found := scopes_for(need)
		testing.expectf(t, found, "%s", row.text)
		joined := strings.join(scopes, " ")
		defer delete(joined)
		testing.expectf(t, joined == row.scopes, "%s: %s", row.text, joined)
		buf: [32]u8
		testing.expect_value(t, need_text(need, buf[:]), row.text)
	}
	valid := 0
	for service in Service {
		for access in Access {
			if _, ok := scopes_for({service, access}); ok {valid += 1}
		}
	}
	testing.expect_value(t, len(rows), 17 + 4)
	testing.expect_value(t, valid, len(rows))
	for bad in ([]string{"google-service", "google-service:draft", "docs:draft", "gmail:writer", "calendar:owner", "youtube", "", "gmail:", ":reader", "Gmail"}) {
		_, ok := need_parse(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
	calendar, _ := need_parse("calendar")
	testing.expect_value(t, calendar, Need{.Calendar, .Reader})
}

@(test)
allows_supersets_only :: proc(t: ^testing.T) {
	rows := [?]struct {
		granted, need: string,
		want:          bool,
	} {
		{P + "gmail.readonly", "gmail:reader", true},
		{P + "gmail.modify", "gmail:reader", true},
		{P + "gmail.modify", "gmail:draft", true},
		{P + "gmail.modify", "gmail:sender", true},
		{P + "gmail.modify", "gmail:threads", true},
		{P + "gmail.modify", "gmail:message-box", false},
		{"https://mail.google.com/", "gmail:threads", true},
		{"https://mail.google.com/", "gmail:message-box", true},
		{P + "gmail.readonly", "gmail:draft", false},
		{P + "gmail.readonly " + P + "gmail.compose", "gmail:draft", true},
		{P + "gmail.readonly " + P + "gmail.compose", "gmail:sender", false},
		{P + "gmail.compose", "gmail:reader", false},
		{P + "documents", "docs:reader", true},
		{P + "documents.readonly", "docs:writer", false},
		{P + "documents.readonlyx", "docs:reader", false},
		{P + "spreadsheets", "sheets:reader", true},
		{P + "spreadsheets.readonly", "sheets:writer", false},
		{P + "drive.file", "drive:reader", false},
		{P + "drive.readonly", "drive:writer", false},
		{P + "calendar.events " + P + "calendar.calendarlist.readonly " + P + "calendar.freebusy", "calendar:reader", true},
		{P + "calendar.events.readonly " + P + "calendar.calendarlist.readonly " + P + "calendar.freebusy", "calendar:writer", false},
		{P + "calendar.events", "calendar:reader", false},
		{"", "gmail:reader", false},
	}
	for row in rows {
		need, _ := need_parse(row.need)
		testing.expectf(t, allows(row.granted, need) == row.want, "%s / %s", row.granted, row.need)
	}
}

@(test)
union_keeps_held_scopes :: proc(t: ^testing.T) {
	got, ok := union_scopes("z " + P + "documents z", {{.Docs, .Writer}, {.Gmail, .Reader}})
	defer delete(got)
	testing.expect(t, ok)
	testing.expect_value(t, got, P + "documents " + P + "gmail.readonly z")
	empty, eok := union_scopes("", nil)
	defer delete(empty)
	testing.expect(t, eok)
	testing.expect_value(t, empty, "")
	no_shortened_list(t)
}

@(private = "file")
Failing :: struct {
	backing:        mem.Allocator,
	fail_at, calls: int,
}

@(private = "file")
failing_allocator :: proc(f: ^Failing) -> mem.Allocator {
	procedure :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		f := (^Failing)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			f.calls += 1
			if f.calls == f.fail_at {return nil, .Out_Of_Memory}
		}
		return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	return {procedure = procedure, data = f}
}

// Every allocation of the request, the grant and the result, one at a time: the
// scopes and the missing needs are whole or absent.
@(private = "file")
no_shortened_list :: proc(t: ^testing.T) {
	backing := context.allocator
	for n := 1; ; n += 1 {
		f := Failing{backing = backing, fail_at = n}
		got, ok := union_scopes("z a", {{.Docs, .Writer}}, failing_allocator(&f))
		if f.calls < n {
			testing.expect(t, ok)
			testing.expect_value(t, got, "a " + P + "documents z")
			delete(got, backing)
			testing.expect(t, n > 2)
			break
		}
		testing.expect(t, !ok && got == "")
	}

	s := Sign_In{expires_at = 5}
	expect_need(&s, {.Gmail, .Reader})
	expect_need(&s, {.Docs, .Reader})
	for n := 1; ; n += 1 {
		f := Failing{backing = backing, fail_at = n}
		context.allocator = failing_allocator(&f)
		out: Result
		ok := prepare_result(&s, "x", &out)
		if f.calls < n {
			testing.expect(t, ok)
			testing.expect_value(t, out.granted, "x")
			testing.expect_value(t, out.expires_at, i64(5))
			testing.expect_value(t, len(out.missing), 2)
			testing.expect_value(t, n, 3)
			result_destroy(&out)
			context.allocator = backing
			break
		}
		testing.expect(t, !ok && out.granted == "" && out.missing == nil)
		context.allocator = backing
	}
}

@(private = "file")
client_json :: proc(kind, redirects: string, secret_value := `,"client_secret":"canary-client"`, token := "https://oauth2.googleapis.com/token") -> string {
	return strings.concatenate({
			`{"`, kind, `":{"client_id":"id.apps.example","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"`,
			token, `"`, secret_value, `,"redirect_uris":[`, redirects, `]}}`,
		}, context.temp_allocator)
}

@(test)
client_files :: proc(t: ^testing.T) {
	rows := [?]struct {
		name, data: string,
		want:       Client_Error,
		port:       u16,
		path:       string,
	} {
		{"desktop as downloaded", client_json("installed", `"http://localhost"`), .None, 0, "/"},
		{"desktop with a port", client_json("installed", `"http://localhost","http://127.0.0.1:8085/cb"`), .None, 8085, "/cb"},
		{"desktop without a secret", client_json("installed", `"http://127.0.0.1"`, ""), .None, 0, "/"},
		{"web with loopback", client_json("web", `"https://example.com/x","http://127.0.0.1:9000/oauth"`), .None, 9000, "/oauth"},
		{"web without loopback", client_json("web", `"http://localhost"`), .Redirect, 0, ""},
		{"web without a secret", client_json("web", `"http://127.0.0.1:9000/x"`, ""), .Malformed, 0, ""},
		{"both kinds", `{"installed":{},"web":{}}`, .Malformed, 0, ""},
		{"neither", `{"other":{}}`, .Malformed, 0, ""},
		{"foreign token_uri", client_json("installed", `"http://localhost"`, token = "https://evil.example/token"), .Malformed, 0, ""},
		{"lookalike host", client_json("installed", `"http://localhost.example.com"`), .Redirect, 0, ""},
		{"port zero", client_json("installed", `"http://127.0.0.1:0/x"`), .Redirect, 0, ""},
		{"port too large", client_json("installed", `"http://127.0.0.1:65536/x"`), .Redirect, 0, ""},
		{"query in path", client_json("installed", `"http://127.0.0.1:80/x?a=1"`), .Redirect, 0, ""},
		{"truncated", `{"installed":{"client_id":"a"`, .Malformed, 0, ""},
		{"not an object", `[1]`, .Malformed, 0, ""},
	}
	for row in rows {
		c: Client_Config
		got := client_parse(transmute([]u8)row.data, &c)
		testing.expectf(t, got == row.want, "%s: %v", row.name, got)
		if got == .None {
			testing.expectf(t, c.port == row.port && c.path == row.path, "%s: %d %q", row.name, c.port, c.path)
			testing.expect_value(t, c.client_id, "id.apps.example")
		}
		client_destroy(&c)
	}
}

@(test)
callback_answers :: proc(t: ^testing.T) {
	ok_state :: "state=" + STATE
	rows := [?]struct {
		name, line: string,
		kind:       Callback_Kind,
		value:      string,
	} {
		{"code", "GET /cb?" + ok_state + "&code=4/abc HTTP/1.1", .Code, "4/abc"},
		{"refusal", "GET /cb?error=access_denied&" + ok_state + " HTTP/1.1", .Refused, "access_denied"},
		{"wrong state", "GET /cb?state=x3cretstate-s3cretstate-s3cretstate-s3creta&code=a HTTP/1.1", .Invalid, ""},
		{"one byte short", "GET /cb?state=s3cretstate-s3cretstate-s3cretstate-s3cret&code=a HTTP/1.1", .Invalid, ""},
		{"no state", "GET /cb?code=a HTTP/1.1", .Invalid, ""},
		{"repeated state", "GET /cb?" + ok_state + "&" + ok_state + "&code=a HTTP/1.1", .Invalid, ""},
		{"code and error", "GET /cb?" + ok_state + "&code=a&error=b HTTP/1.1", .Invalid, ""},
		{"neither", "GET /cb?" + ok_state + " HTTP/1.1", .Invalid, ""},
		{"repeated code", "GET /cb?" + ok_state + "&code=a&code=b HTTP/1.1", .Invalid, ""},
		{"empty code", "GET /cb?" + ok_state + "&code= HTTP/1.1", .Invalid, ""},
		{"wrong iss", "GET /cb?" + ok_state + "&code=a&iss=https://evil.example HTTP/1.1", .Invalid, ""},
		{"right iss", "GET /cb?" + ok_state + "&code=a&iss=https%3A%2F%2Faccounts.google.com HTTP/1.1", .Code, "a"},
		{"unknown ignored", "GET /cb?" + ok_state + "&code=a&authuser=0&hd=x&new=1 HTTP/1.1", .Code, "a"},
		{"scope with spaces", "GET /cb?" + ok_state + "&code=a&scope=x+y%20z HTTP/1.1", .Code, "a"},
		{"POST", "POST /cb?" + ok_state + "&code=a HTTP/1.1", .Invalid, ""},
		{"HTTP/2.0", "GET /cb?" + ok_state + "&code=a HTTP/2.0", .Invalid, ""},
		{"encoded plus", "GET /cb?" + ok_state + "&code=a%2Bb HTTP/1.1", .Code, "a+b"},
		{"plus is a space", "GET /cb?" + ok_state + "&code=a+b HTTP/1.1", .Invalid, ""},
		{"bad encoding", "GET /cb?" + ok_state + "&code=a%2 HTTP/1.1", .Invalid, ""},
		{"bad hex", "GET /cb?" + ok_state + "&code=a%zz HTTP/1.1", .Invalid, ""},
		{"nul byte", "GET /cb?" + ok_state + "&code=a%00 HTTP/1.1", .Invalid, ""},
		{"another path", "GET /other?" + ok_state + "&code=a HTTP/1.1", .Not_Ours, ""},
		{"path prefix", "GET /cbx?" + ok_state + "&code=a HTTP/1.1", .Not_Ours, ""},
		{"no request line", "GET", .Invalid, ""},
	}
	for row in rows {
		head := strings.concatenate({row.line, "\r\nHost: 127.0.0.1\r\n\r\n"}, context.temp_allocator)
		data := make([]u8, len(head), context.temp_allocator)
		copy(data, head)
		got := callback_parse(data, "/cb", STATE)
		testing.expectf(t, got.kind == row.kind && got.value == row.value, "%s: %v %q", row.name, got.kind, got.value)
	}
	long := strings.concatenate({"GET /cb?", ok_state, "&code=", strings.repeat("a", 8193, context.temp_allocator), " HTTP/1.1\r\n\r\n"}, context.temp_allocator)
	data := make([]u8, len(long), context.temp_allocator)
	copy(data, long)
	testing.expect_value(t, callback_parse(data, "/cb", STATE).kind, Callback_Kind.Invalid)
}

@(test)
token_answers :: proc(t: ^testing.T) {
	full := `{"access_token":"canary-a","expires_in":3599,"refresh_token":"canary-r","scope":"x y","token_type":"Bearer"}`
	rows := [?]struct {
		name:    string,
		status:  int,
		body:    string,
		sign_in: bool,
		want:    Token_Result,
	} {
		{"sign-in", 200, full, true, .Ok},
		{"refresh without refresh_token", 200, `{"access_token":"a","expires_in":1}`, false, .Ok},
		{"lower case type", 200, `{"access_token":"a","expires_in":31536000,"token_type":"bearer"}`, false, .Ok},
		{"empty scope on sign-in", 200, `{"access_token":"a","expires_in":10,"refresh_token":"r","scope":""}`, true, .Ok},
		{"invalid_grant", 400, `{"error":"invalid_grant"}`, false, .Grant_Refused},
		{"invalid_rapt", 401, `{"error":"invalid_grant","error_subtype":"invalid_rapt"}`, false, .Grant_Refused},
		{"invalid_client", 401, `{"error":"invalid_client"}`, false, .Client_Refused},
		{"unauthorized_client", 400, `{"error":"unauthorized_client"}`, false, .Client_Refused},
		{"deleted_client", 400, `{"error":"deleted_client"}`, false, .Client_Refused},
		{"other 400", 400, `{"error":"invalid_request"}`, false, .Service_Failed},
		{"400 without JSON", 400, `oops`, false, .Service_Failed},
		{"invalid_grant with 403", 403, `{"error":"invalid_grant"}`, false, .Service_Failed},
		{"rate limit", 429, `{}`, false, .Service_Failed},
		{"server error", 503, ``, false, .Service_Failed},
		{"redirect", 302, ``, false, .Service_Failed},
		{"no JSON", 200, `<html>`, false, .Bad_Response},
		{"no access token", 200, `{"expires_in":10}`, false, .Bad_Response},
		{"space in token", 200, `{"access_token":"a b","expires_in":10}`, false, .Bad_Response},
		{"expires_in zero", 200, `{"access_token":"a","expires_in":0}`, false, .Bad_Response},
		{"expires_in negative", 200, `{"access_token":"a","expires_in":-1}`, false, .Bad_Response},
		{"expires_in text", 200, `{"access_token":"a","expires_in":"10"}`, false, .Bad_Response},
		{"expires_in too large", 200, `{"access_token":"a","expires_in":31536001}`, false, .Bad_Response},
		{"other token type", 200, `{"access_token":"a","expires_in":10,"token_type":"mac"}`, false, .Bad_Response},
		{"sign-in without refresh_token", 200, `{"access_token":"a","expires_in":10,"scope":"x"}`, true, .Bad_Response},
		{"sign-in without scope", 200, `{"access_token":"a","expires_in":10,"refresh_token":"r"}`, true, .Bad_Response},
	}
	for row in rows {
		tokens: Tokens
		got := token_parse(row.status, transmute([]u8)row.body, row.sign_in, &tokens)
		testing.expectf(t, got == row.want, "%s: %v", row.name, got)
		if row.name == "sign-in" {
			testing.expect_value(t, secret.expose(tokens.access), "canary-a")
			testing.expect_value(t, secret.expose(tokens.refresh_key), "canary-r")
			testing.expect_value(t, tokens.expires_in, i64(3599))
			testing.expect_value(t, tokens.scopes, "x y")
		}
		tokens_destroy(&tokens)
	}
	for row in ([?]struct {body: string, want: Token_Result}{
		{`{"access_token":"a","expires_in":10}`, .Ok},
		{`{"access_token":"a","expires_in":10,"scope":"` + P + `cloud-platform"}`, .Ok},
		{`{"access_token":"a","expires_in":10,"scope":""}`, .Bad_Response},
		{`{"access_token":"a","expires_in":10,"scope":false}`, .Bad_Response},
		{`{"access_token":"a","expires_in":10,"scope":"` + P + `cloud-platform.read-only"}`, .Bad_Response},
		{`{"access_token":"a","expires_in":10,"scope":"` + P + `cloud-platform extra"}`, .Bad_Response},
	}) {
		tokens: Tokens
		testing.expect_value(t, token_parse(200, transmute([]u8)row.body, false, &tokens,
			exact_refresh_scope = P + "cloud-platform"), row.want)
		tokens_destroy(&tokens)
	}
	writer := Need{.Google_Service, .Writer}
	got, identified := profile_need("google-service:writer", P + "cloud-platform")
	testing.expect(t, identified && got == writer)
	testing.expect(t, !allows(P + "cloud-platform", Need{.Google_Service, .Admin}))
	an_expiry_fits_a_record(t)
}

// The clock of one POST whose answer lives for an hour.
@(private = "file")
Dated :: struct {
	now:   i64,
	posts: int,
}

@(private = "file")
dated_env :: proc(d: ^Dated) -> Env {
	return {
		ctx = d,
		now = proc(ctx: rawptr) -> i64 {return (^Dated)(ctx).now},
		say = proc(ctx: rawptr, line: string) {},
		post = proc(env: ^Env, url: string, form: []u8) -> Post_Result {
			(^Dated)(env.ctx).posts += 1
			answer := `{"access_token":"canary-a","expires_in":3600,"refresh_token":"canary-r","scope":"https://www.googleapis.com/auth/gmail.readonly","token_type":"Bearer"}`
			body := make([]u8, len(answer), context.temp_allocator)
			copy(body, answer)
			return {status = 200, body = body}
		},
	}
}

// 0 never expires and a record holds no time before it or after max(i64), so the
// sum is one of 1 .. max(i64) or no token is published.
@(private = "file")
an_expiry_fits_a_record :: proc(t: ^testing.T) {
	LAST :: i64(9223372036854775807)
	rows := [?]struct {
		now, expires_at: i64,
		fits:            bool,
	} {
		{-3600, 0, false},
		{-3599, 1, true},
		{LAST - 3600, LAST, true},
		{LAST - 3599, 0, false},
	}
	for row in rows {
		// The exchange of a sign-in.
		d := Dated{now = row.now}
		env := dated_env(&d)
		config := Client_Config{client_id = "cid", path = "/"}
		requested, rerr := strings.clone(P + "gmail.readonly")
		redirect, uerr := strings.clone("http://127.0.0.1:1/")
		code, cok := secret.make_secret("canary-code")
		verifier, vok := secret.make_secret("canary-verifier")
		s := Sign_In{env = &env, account = "work", config = &config, phase = .Answered, requested = requested, redirect = redirect, code = code, verifier = verifier}
		defer signin_end(&s)
		if !testing.expect(t, rerr == nil && uerr == nil && cok && vok) {return}
		testing.expect_value(t, signin_exchange(&s), row.fits ? Status.Ok : Status.Unsaved)
		testing.expect_value(t, d.posts, 1)
		testing.expect_value(t, s.expires_at, row.expires_at)
		testing.expect_value(t, s.phase, row.fits ? Phase.Exchanged : Phase.Idle)
		testing.expect_value(t, s.tokens.access != nil, row.fits)
		testing.expect_value(t, s.tokens.refresh_key != nil, row.fits)

		// The refresh.
		d = {now = row.now}
		key, kok := secret.make_secret("canary-old", context.temp_allocator)
		if !testing.expect(t, kok) {return}
		g := auth.Grant{client_id = "cid", refresh_key = key}
		out: auth.Refreshed
		result := refresh_grant(&env, &g, &out)
		testing.expect_value(t, result, row.fits ? auth.Refresh_Result.Ok : auth.Refresh_Result.Failed)
		testing.expect_value(t, d.posts, 1)
		testing.expect_value(t, out.expires_at, row.expires_at)
		testing.expect_value(t, out.access != nil, row.fits)
		testing.expect_value(t, out.refresh_key != nil, row.fits)
		testing.expect_value(t, env.detail, row.fits ? Token_Result.Ok : Token_Result.Bad_Response)
		secret.destroy(&out.access)
		secret.destroy(&out.refresh_key)
	}
}

@(test)
replace_rule :: proc(t: ^testing.T) {
	states := [?]auth.State{.Absent, .Active, .Rejected, .Revoked}
	one, two := auth.Login{0 = 1}, auth.Login{0 = 2}
	for before in states {
		for after in states {
			held := (before == .Active || before == .Rejected) && (after == .Active || after == .Rejected)
			same := before == after
			rows := [?]struct {
				name:      string,
				seen, now: Seen,
				want:      bool,
			} {
				// .Absent with a generation is not a record that exists.
				{"unchanged", {before, 3, one, "a"}, {after, 3, one, "a"}, same && before != .Absent},
				{"rewritten by its login", {before, 3, one, "a"}, {after, 4, one, "a"}, held},
				{"other scopes", {before, 3, one, "a"}, {after, 4, one, "b"}, false},
				{"another login, equal scopes", {before, 3, one, "a"}, {after, 4, two, "a"}, false},
				{"another login, generation reused", {before, 1, one, "a"}, {after, 1, two, "a"}, false},
				{"unchanged without a login", {before, 3, {}, "a"}, {after, 3, {}, "a"}, false},
				{"rewritten without a login", {before, 3, {}, "a"}, {after, 4, {}, "a"}, false},
			}
			for row in rows {
				testing.expectf(t, may_replace(row.seen, row.now) == row.want, "%s %v %v", row.name, before, after)
			}
		}
	}
	// Real absence, both times, is the only match without a login.
	testing.expect(t, may_replace({.Absent, 0, {}, ""}, {.Absent, 0, {}, ""}))
	a_fixture_stops_at_its_first_failure(t)
	testing.expect(t, !may_replace({.Absent, 0, {}, ""}, {.Active, 1, {}, "a"}))
	testing.expect(t, !may_replace({.Active, 1, {}, "a"}, {.Absent, 0, {}, ""}))
	a_replacement_is_left_alone(t)
	status_describes_the_supplier(t)
	accounts_tell_each_state(t)
	result_lines_are_whole(t)
}

@(private = "file")
Told :: struct {
	lines, posts: int,
}

// The steps that give the fixture below its private store, so that a test can
// make each of them fail.
@(private = "file")
Setup_Ops :: struct {
	ctx:      rawptr,
	create:   proc(ctx: rawptr) -> (string, bool),
	resolve:  proc(ctx: rawptr, made: string) -> (string, bool),
	same:     proc(ctx: rawptr, made, root: string) -> bool,
	restrict: proc(ctx: rawptr, root: string) -> bool,
	join:     proc(ctx: rawptr, root: string) -> (string, bool),
	open:     proc(ctx: rawptr, path: string) -> (auth.Store, auth.Status),
	close:    proc(ctx: rawptr, store: ^auth.Store),
	remove:   proc(ctx: rawptr, root: string),
}

// root is set only once it is known to name the directory that was made here:
// nothing else is ever changed or removed.
@(private = "file")
Fixture :: struct {
	store: auth.Store,
	root:  string, // temporary memory
}

// Stops at the first step that fails. fixture_end releases what was acquired.
@(private = "file")
fixture_begin :: proc(f: ^Fixture, ops: Setup_Ops) -> bool {
	f^ = {store = {dir = -1}}
	made, ok := ops.create(ops.ctx)
	if !ok || made == "" {return false}
	root, resolved := ops.resolve(ops.ctx, made)
	if !resolved || root == "" || !ops.same(ops.ctx, made, root) {return false}
	f.root = root
	if !ops.restrict(ops.ctx, root) {return false}
	path, joined := ops.join(ops.ctx, root)
	if !joined || len(path) != len(root) + len("/store") || !strings.has_prefix(path, root) ||
	   !strings.has_suffix(path, "/store") {
		return false
	}
	store, st := ops.open(ops.ctx, path)
	if st != .Ok || !store.open {return false}
	f.store = store
	return true
}

@(private = "file")
fixture_end :: proc(f: ^Fixture, ops: Setup_Ops) {
	if f.store.open {ops.close(ops.ctx, &f.store)}
	if f.root != "" {ops.remove(ops.ctx, f.root)}
	f^ = {}
}

@(private = "file")
REAL_OPS :: Setup_Ops {
	create = proc(_: rawptr) -> (string, bool) {
		made, err := os.make_directory_temp("", "google-revoke-*", context.temp_allocator)
		return made, err == nil
	},
	resolve = proc(_: rawptr, made: string) -> (string, bool) {
		root, err := os.get_absolute_path(made, context.temp_allocator)
		return root, err == nil
	},
	same = proc(_: rawptr, made, root: string) -> bool {
		a, aerr := os.stat(made, context.temp_allocator)
		b, berr := os.stat(root, context.temp_allocator)
		return aerr == nil && berr == nil && os.same_file(a, b)
	},
	restrict = proc(_: rawptr, root: string) -> bool {
		return os.change_mode(root, os.Permissions{.Read_User, .Write_User, .Execute_User}) == nil
	},
	join = proc(_: rawptr, root: string) -> (string, bool) {
		path, err := strings.concatenate({root, "/store"}, context.temp_allocator)
		return path, err == nil
	},
	open = proc(_: rawptr, path: string) -> (auth.Store, auth.Status) {return auth.open(path, true)},
	close = proc(_: rawptr, store: ^auth.Store) {auth.close(store)},
	remove = proc(_: rawptr, root: string) {os.remove_all(root)},
}

@(private = "file")
Fault :: enum {
	None, Create, Create_Empty, Resolve, Resolve_Empty, Another_Directory, Restrict, Join, Wrong_Child, Open, Closed_Handle,
}

// Counts the steps and fails one. No file is touched.
@(private = "file")
Faulty :: struct {
	fault: Fault,
	calls: strings.Builder,
}

@(private = "file")
step :: proc(ctx: rawptr, name: string) -> Fault {
	f := (^Faulty)(ctx)
	strings.write_string(&f.calls, name)
	strings.write_byte(&f.calls, ' ')
	return f.fault
}

@(private = "file")
a_fixture_stops_at_its_first_failure :: proc(t: ^testing.T) {
	ops := Setup_Ops {
		create = proc(ctx: rawptr) -> (string, bool) {
			fault := step(ctx, "create")
			return fault == .Create_Empty ? "" : "made", fault != .Create
		},
		resolve = proc(ctx: rawptr, made: string) -> (string, bool) {
			fault := step(ctx, "resolve")
			return fault == .Resolve_Empty ? "" : "/root", fault != .Resolve
		},
		same = proc(ctx: rawptr, made, root: string) -> bool {return step(ctx, "same") != .Another_Directory},
		restrict = proc(ctx: rawptr, root: string) -> bool {return step(ctx, "restrict") != .Restrict},
		join = proc(ctx: rawptr, root: string) -> (string, bool) {
			fault := step(ctx, "join")
			return fault == .Wrong_Child ? "/store" : "/root/store", fault != .Join
		},
		open = proc(ctx: rawptr, path: string) -> (auth.Store, auth.Status) {
			fault := step(ctx, "open")
			return {dir = -1, open = fault != .Closed_Handle}, fault == .Open ? .IO : .Ok
		},
		close = proc(ctx: rawptr, store: ^auth.Store) {step(ctx, "close")},
		remove = proc(ctx: rawptr, root: string) {step(ctx, "remove")},
	}
	want := [Fault]string {
		.None              = "create resolve same restrict join open close remove ",
		.Create            = "create ",
		.Create_Empty      = "create ",
		.Resolve           = "create resolve ",
		.Resolve_Empty     = "create resolve ",
		.Another_Directory = "create resolve same ",
		.Restrict          = "create resolve same restrict remove ",
		.Join              = "create resolve same restrict join remove ",
		.Wrong_Child       = "create resolve same restrict join remove ",
		.Open              = "create resolve same restrict join open remove ",
		.Closed_Handle     = "create resolve same restrict join open remove ",
	}
	for fault in Fault {
		faulty := Faulty{fault = fault, calls = strings.builder_make(context.temp_allocator)}
		ops.ctx = &faulty
		fixture: Fixture
		testing.expect_value(t, fixture_begin(&fixture, ops), fault == .None)
		fixture_end(&fixture, ops)
		testing.expectf(t, strings.to_string(faulty.calls) == want[fault], "%v: %s", fault, strings.to_string(faulty.calls))
	}
}

// A sign-in that replaced the one that was observed is neither revoked nor
// spoken of, and lends its token to no command that is bound to the earlier one.
@(private = "file")
a_replacement_is_left_alone :: proc(t: ^testing.T) {
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	store := &fixture.store

	told: Told
	env := Env {
		store = store,
		ctx = &told,
		now = proc(ctx: rawptr) -> i64 {return 1000},
		say = proc(ctx: rawptr, line: string) {(^Told)(ctx).lines += 1},
		post = proc(env: ^Env, url: string, form: []u8) -> Post_Result {
			(^Told)(env.ctx).posts += 1
			return {status = 200}
		},
	}
	access, aok := secret.make_secret("canary-access", context.temp_allocator)
	key, kok := secret.make_secret("canary-refresh", context.temp_allocator)
	if !testing.expect(t, aok && kok) {return}
	grant := auth.Grant{scopes = P + "gmail.modify", access = access, refresh_key = key, expires_at = 0}
	record :: proc(t: ^testing.T, env: ^Env) -> auth.Observed {
		sum, st := usable(env, "work")
		defer auth.summary_destroy(&sum)
		testing.expect_value(t, st, Status.Ok)
		return {sum.state, sum.generation, sum.login}
	}

	_, pst := auth.put(store, SERVICE, "work", grant)
	if !testing.expect_value(t, pst, auth.Status.Ok) {return}
	first := record(t, &env)
	_, pst = auth.put(store, SERVICE, "work", grant)
	if !testing.expect_value(t, pst, auth.Status.Ok) {return}
	second := record(t, &env)
	testing.expect_value(t, revoke_seen(&env, "work", first, .Ok), Status.Replaced)
	rejected := first
	rejected.state = .Rejected
	testing.expect_value(t, revoke_seen(&env, "work", rejected, .Sign_In_Again), Status.Replaced)
	testing.expect_value(t, told, Told{})
	testing.expect_value(t, record(t, &env), second)
	testing.expect(t, !env.unidentified) // a known replacement, so running again helps

	// Sending needs the role and the scope itself on the record that answers.
	SEND :: P + "gmail.send"
	lease_of, lst := lease(&env, "work", {.Gmail, .Sender}, literal = SEND)
	auth.lease_destroy(&lease_of)
	testing.expect_value(t, lst, Status.Scope_Missing)
	lease_of, lst = lease(&env, "work", {.Gmail, .Sender})
	testing.expect_value(t, lst, Status.Ok)
	testing.expect_value(t, lease_of.login, second.login)
	auth.lease_destroy(&lease_of)
	lease_of, lst = lease(&env, "work", {.Gmail, .Sender}, bound = first.login)
	auth.lease_destroy(&lease_of)
	testing.expect_value(t, lst, Status.Replaced)
	grant.scopes = SEND
	_, pst = auth.put(store, SERVICE, "work", grant)
	if !testing.expect_value(t, pst, auth.Status.Ok) {return}
	lease_of, lst = lease(&env, "work", {.Gmail, .Sender}, literal = SEND)
	auth.lease_destroy(&lease_of)
	testing.expect_value(t, lst, Status.Scope_Missing)

	testing.expect_value(t, revoke_seen(&env, "work", record(t, &env), .Ok), Status.Ok)
	testing.expect_value(t, told, Told{lines = 1, posts = 1})
}

@(private = "file")
Change :: enum {
	None, Replace, Revoke,
}

// The clock of the fixtures below. It changes the record once, when auth asks
// the time: after it read the record and before anything is printed.
@(private = "file")
Lines :: struct {
	store:  ^auth.Store,
	change: Change,
	changed: auth.Status,
	posts:  int,
}

@(private = "file")
lines_env :: proc(l: ^Lines) -> Env {
	return {
		store = l.store,
		ctx = l,
		now = proc(ctx: rawptr) -> i64 {
			l := (^Lines)(ctx)
			change := l.change
			l.change = .None
			switch change {
			case .None:
			case .Replace:
				l.changed = put_record(l.store, P + "documents", 9000)
			case .Revoke:
				l.changed = auth.revoke(l.store, SERVICE, "work", nil, nil)
			}
			return 1000
		},
		say = proc(ctx: rawptr, line: string) {},
		post = proc(env: ^Env, url: string, form: []u8) -> Post_Result {
			(^Lines)(env.ctx).posts += 1
			answer := `{"access_token":"canary-a2","expires_in":3600,"token_type":"Bearer"}`
			body := make([]u8, len(answer), context.temp_allocator)
			copy(body, answer)
			return {status = 200, body = body}
		},
	}
}

@(private = "file")
put_record :: proc(store: ^auth.Store, scopes: string, expires_at: i64) -> auth.Status {
	access, aok := secret.make_secret("canary-access", context.temp_allocator)
	key, kok := secret.make_secret("canary-refresh", context.temp_allocator)
	if !aok || !kok {return .Memory}
	_, st := auth.put(store, SERVICE, "work", {scopes = scopes, access = access, refresh_key = key, expires_at = expires_at})
	return st
}

// Status prints the record that supplied its token, also when another sign-in or
// a revoke takes the account before the line is written.
@(private = "file")
status_describes_the_supplier :: proc(t: ^testing.T) {
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	for change in ([]Change{.Replace, .Revoke}) {
		if !testing.expect_value(t, put_record(&fixture.store, P + "gmail.readonly", 5000), auth.Status.Ok) {return}
		l := Lines{store = &fixture.store, change = change}
		env := lines_env(&l)
		r := Request{verb = .Status, account = "work"}
		out, err := strings.builder_make(), strings.builder_make()
		defer strings.builder_destroy(&out)
		defer strings.builder_destroy(&err)
		testing.expect_value(t, cli_run(&env, &r, nil, &out, &err), 0)
		testing.expect_value(t, l.change, Change.None)
		testing.expect_value(t, l.changed, auth.Status.Ok)
		testing.expect_value(t, strings.to_string(out), `{"status":"ok","account":"work","services":["gmail:reader"],"missing":[],"expiresAt":5000}` + "\n")
		testing.expect_value(t, strings.to_string(err), "")
		testing.expect_value(t, l.posts, 0)
	}
}

// One row for each state of an account. 0 is a sign-in that never expires, and
// a listing asks Google nothing.
@(private = "file")
accounts_tell_each_state :: proc(t: ^testing.T) {
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	store := &fixture.store
	access, aok := secret.make_secret("canary-access", context.temp_allocator)
	key, kok := secret.make_secret("canary-refresh", context.temp_allocator)
	if !testing.expect(t, aok && kok) {return}
	// The clock of the listing below reads 1000.
	for row in ([]struct {account: string, expires_at: i64}{{"never", 0}, {"now", 1000}, {"later", 1001}, {"rejected", 10}, {"revoked", 5000}}) {
		g := auth.Grant{scopes = P + "gmail.modify", access = access, refresh_key = key, expires_at = row.expires_at}
		_, st := auth.put(store, SERVICE, row.account, g)
		if !testing.expect_value(t, st, auth.Status.Ok) {return}
	}
	_, got := auth.acquire(store, {
		service = SERVICE,
		account = "rejected",
		now = proc(_: rawptr) -> i64 {return 1000},
		refresh = proc(_: rawptr, _: ^auth.Grant, _: ^auth.Refreshed) -> auth.Refresh_Result {return .Rejected},
	})
	if !testing.expect_value(t, got, auth.Status.Login_Required) {return}
	if !testing.expect_value(t, auth.revoke(store, SERVICE, "revoked", nil, nil), auth.Status.Ok) {return}
	damaged := strings.concatenate({fixture.root, "/store/google/unread.cred"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(damaged, "nonsense\n", os.Permissions{.Read_User, .Write_User}) == nil) {return}

	l := Lines{store = store}
	env := lines_env(&l)
	r := Request{verb = .Accounts}
	out, err := strings.builder_make(), strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	testing.expect_value(t, cli_run(&env, &r, nil, &out, &err), 0)
	ALL_MAIL :: `["gmail:draft","gmail:reader","gmail:sender","gmail:threads"]`
	testing.expect_value(t, strings.to_string(out), `{"accounts":[` +
		`{"account":"later","state":"ready","services":` + ALL_MAIL + `,"expiresAt":1001},` +
		`{"account":"never","state":"ready","services":` + ALL_MAIL + `,"expiresAt":0},` +
		`{"account":"now","state":"expired","services":` + ALL_MAIL + `,"expiresAt":1000},` +
		`{"account":"rejected","state":"sign_in_again","services":` + ALL_MAIL + `,"expiresAt":0},` +
		`{"account":"revoked","state":"revoked","services":[],"expiresAt":0},` +
		`{"account":"unread","state":"unreadable","services":[],"expiresAt":0}]}` + "\n")
	testing.expect_value(t, strings.to_string(err), "")
	testing.expect_value(t, l.posts, 0)
}

// Every growth of the output is refused once. A line is whole or absent, its
// absence is no success, and the command has had its effect exactly once.
@(private = "file")
result_lines_are_whole :: proc(t: ^testing.T) {
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	store := &fixture.store
	damaged := strings.concatenate({fixture.root, "/store/google/gamma.cred"}, context.temp_allocator)

	ALL_MAIL :: `["gmail:draft","gmail:reader","gmail:sender","gmail:threads"]`
	rows := [?]struct {
		verb: Verb,
		want: string,
	} {
		{.Accounts, `{"accounts":[{"account":"gamma","state":"unreadable","services":[],"expiresAt":0},{"account":"work","state":"ready","services":` + ALL_MAIL + `,"expiresAt":5000}]}`},
		{.Status, `{"status":"ok","account":"work","services":` + ALL_MAIL + `,"missing":[],"expiresAt":5000}`},
		{.Refresh, `{"status":"ok","account":"work","services":` + ALL_MAIL + `,"missing":[],"expiresAt":4600}`},
		{.Logout, `{"status":"ok","account":"work"}`},
		{.Revoke, `{"status":"ok","account":"work"}`},
	}
	for row in rows {
		for n := 1; ; n += 1 {
			if !testing.expect_value(t, put_record(store, P + "gmail.modify", 5000), auth.Status.Ok) {return}
			if row.verb == .Accounts {
				wrote := os.write_entire_file(damaged, "nonsense\n", os.Permissions{.Read_User, .Write_User})
				if !testing.expect(t, wrote == nil) {return}
			}
			before, bst := auth.inspect(store, SERVICE, "work", context.temp_allocator)
			if !testing.expect_value(t, bst, auth.Status.Ok) {return}
			l := Lines{store = store}
			env := lines_env(&l)
			r := Request{verb = row.verb, account = "work"}
			f := Failing{backing = context.allocator}
			out := strings.builder_make(failing_allocator(&f))
			defer strings.builder_destroy(&out)
			err := strings.builder_make()
			defer strings.builder_destroy(&err)
			strings.write_string(&out, "sentinel:")
			f.calls, f.fail_at = 0, n
			code := cli_run(&env, &r, nil, &out, &err)

			after, ast := auth.inspect(store, SERVICE, "work", context.temp_allocator)
			switch row.verb {
			case .Refresh:
				testing.expect_value(t, l.posts, 1)
				testing.expect_value(t, after.generation, before.generation + 1)
			case .Logout:
				testing.expect_value(t, ast, auth.Status.Absent)
			case .Revoke:
				testing.expect_value(t, l.posts, 1)
				testing.expect_value(t, after.state, auth.State.Revoked)
			case .Accounts, .Status, .Help, .Login:
				testing.expect_value(t, l.posts, 0)
				testing.expect_value(t, after.generation, before.generation)
			}
			if f.calls < n {
				testing.expect_value(t, code, 0)
				testing.expect_value(t, strings.to_string(out), strings.concatenate({"sentinel:", row.want, "\n"}, context.temp_allocator))
				testing.expect(t, n > 1)
				break
			}
			testing.expectf(t, code == 1, "%v %d: exit %d", row.verb, n, code)
			testing.expectf(t, strings.to_string(out) == "sentinel:", "%v %d: %q", row.verb, n, strings.to_string(out))
			testing.expectf(t, strings.contains(strings.to_string(err), "could not be written"), "%v %d", row.verb, n)
		}
	}

	PARTIAL :: `{"status":"partial","account":"work","services":["gmail:reader"],"missing":["docs:reader"],"expiresAt":500}`
	missing := []Need{{.Docs, .Reader}}
	for n := 1; ; n += 1 {
		f := Failing{backing = context.allocator}
		out := strings.builder_make(failing_allocator(&f))
		defer strings.builder_destroy(&out)
		strings.write_string(&out, "sentinel:")
		f.calls, f.fail_at = 0, n
		ok := write_account(&out, "partial", "work", P + "gmail.readonly", missing, 500)
		if f.calls < n {
			testing.expect(t, ok)
			testing.expect_value(t, strings.to_string(out), "sentinel:" + PARTIAL + "\n")
			break
		}
		testing.expect(t, !ok && strings.to_string(out) == "sentinel:")
	}
}

// A sign-in that has its tokens and has not stored them: new tokens for
// gmail.readonly, asked for Gmail and Docs, so that Docs is missing.
@(private = "file")
exchanged :: proc(s: ^Sign_In, env: ^Env, config: ^Client_Config) -> bool {
	s^ = {env = env, account = "work", config = config, phase = .Exchanged, expires_at = 500}
	read, aok, kok: bool
	s.seen, read = read_seen(env, "work")
	expect_need(s, {.Gmail, .Reader})
	expect_need(s, {.Docs, .Reader})
	s.tokens.access, aok = secret.make_secret("canary-new-access")
	s.tokens.refresh_key, kok = secret.make_secret("canary-new-refresh")
	scopes, err := strings.clone(P + "gmail.readonly")
	s.tokens.scopes = scopes
	return read && aok && kok && err == nil
}

// A shortage of memory while the result is prepared leaves the earlier sign-in
// byte for byte, and the retry publishes one whole partial result. A record
// without a login is left alone and marked for the advice that helps.
@(test)
consent_keeps_the_record_until_it_can_report :: proc(t: ^testing.T) {
	fixture: Fixture
	ready := fixture_begin(&fixture, REAL_OPS)
	defer fixture_end(&fixture, REAL_OPS)
	if !testing.expect(t, ready) {return}
	store := &fixture.store
	told: Told
	env := Env {
		store = store,
		ctx = &told,
		say = proc(ctx: rawptr, line: string) {(^Told)(ctx).lines += 1},
		post = proc(env: ^Env, url: string, form: []u8) -> Post_Result {
			(^Told)(env.ctx).posts += 1
			return {status = 200}
		},
	}
	config := Client_Config{client_id = "new-client", path = "/"}
	access, aok := secret.make_secret("canary-old-access", context.temp_allocator)
	key, kok := secret.make_secret("canary-old-refresh", context.temp_allocator)
	if !testing.expect(t, aok && kok) {return}
	old := auth.Grant{scopes = P + "gmail.modify", client_id = "old-client", access = access, refresh_key = key, expires_at = 100}
	_, pst := auth.put(store, SERVICE, "work", old)
	if !testing.expect_value(t, pst, auth.Status.Ok) {return}
	path := strings.concatenate({fixture.root, "/store/google/work.cred"}, context.temp_allocator)
	stored :: proc(path: string) -> string {
		data, err := os.read_entire_file(path, context.temp_allocator)
		return err == nil ? string(data) : ""
	}
	before := stored(path)
	if !testing.expect(t, before != "") {return}
	first, ist := auth.inspect(store, SERVICE, "work", context.temp_allocator)
	testing.expect_value(t, ist, auth.Status.Ok)

	// The missing list, then the granted text.
	for fail_at in 1 ..= 2 {
		s: Sign_In
		defer signin_end(&s)
		if !testing.expect(t, exchanged(&s, &env, &config)) {return}
		f := Failing{backing = context.allocator, fail_at = fail_at}
		out: Result
		context.allocator = failing_allocator(&f)
		st := signin_store(&s, &out)
		context.allocator = f.backing
		testing.expect_value(t, st, Status.Memory)
		testing.expect_value(t, f.calls, fail_at)
		testing.expect(t, out.granted == "" && out.missing == nil && out.expires_at == 0)
		testing.expect(t, stored(path) == before)
	}

	retry: Sign_In
	defer signin_end(&retry)
	if !testing.expect(t, exchanged(&retry, &env, &config)) {return}
	out: Result
	defer result_destroy(&out)
	testing.expect_value(t, signin_store(&retry, &out), Status.Partial)
	testing.expect_value(t, out.granted, P + "gmail.readonly")
	testing.expect_value(t, out.expires_at, i64(500))
	if testing.expect_value(t, len(out.missing), 1) {
		testing.expect_value(t, out.missing[0], Need{.Docs, .Reader})
	}
	after, ast := auth.inspect(store, SERVICE, "work", context.temp_allocator)
	testing.expect_value(t, ast, auth.Status.Ok)
	testing.expect_value(t, after.generation, first.generation + 1)
	testing.expect_value(t, after.scopes, P + "gmail.readonly")

	// The same record in the first format, which names no login.
	current := stored(path)
	line := strings.index(current, "\nlogin ")
	if !testing.expect(t, line > 0 && strings.has_prefix(current, "noko-credential 2\n")) {return}
	rest := current[line + 1:]
	unnamed := strings.concatenate({"noko-credential 1\n", current[len("noko-credential 2\n"):line + 1], rest[strings.index_byte(rest, '\n') + 1:]}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)unnamed) == nil) {return}

	guarded: Sign_In
	defer signin_end(&guarded)
	if !testing.expect(t, exchanged(&guarded, &env, &config)) {return}
	none: Result
	testing.expect_value(t, signin_store(&guarded, &none), Status.Changed)
	testing.expect(t, env.unidentified)
	testing.expect(t, stored(path) == unnamed)
	env.unidentified = false
	testing.expect_value(t, revoke_seen(&env, "work", {.Active, after.generation, {}}, .Ok), Status.Replaced)
	testing.expect(t, env.unidentified)
	testing.expect_value(t, told, Told{})
	testing.expect(t, stored(path) == unnamed)
}

@(private = "file")
parse_words :: proc(words: string) -> (Request, bool) {
	args := strings.fields(words, context.temp_allocator)
	return cli_parse(args)
}

@(test)
arguments :: proc(t: ^testing.T) {
	for words in ([]string{"", "--help", "auth", "auth --help", "help"}) {
		r, ok := parse_words(words)
		testing.expectf(t, ok && r.verb == .Help, "%q", words)
	}
	r, ok := parse_words("auth login --account work --service calendar:writer --service=gmail --client-file /f --no-browser --timeout=600")
	testing.expect(t, ok)
	testing.expect_value(t, r.verb, Verb.Login)
	testing.expect_value(t, r.account, "work")
	testing.expect_value(t, r.need_count, 2)
	testing.expect_value(t, r.needs[0], Need{.Calendar, .Writer})
	testing.expect_value(t, r.needs[1], Need{.Gmail, .Reader})
	testing.expect_value(t, r.client_file, "/f")
	testing.expect(t, r.no_browser)
	testing.expect_value(t, r.timeout, 600)

	defaults, dok := parse_words("auth status")
	testing.expect(t, dok)
	testing.expect_value(t, defaults.account, "google-personal")
	for words, verb in ([]string{"auth accounts", "auth status --account=a", "auth refresh --account a", "auth logout"}) {
		_, good := parse_words(words)
		testing.expectf(t, good, "%d %q", verb, words)
	}
	one, ook := parse_words("auth login --timeout 1")
	testing.expect(t, ook && one.timeout == 1)
	rv, rok := parse_words("auth revoke --account work --confirm-account=work")
	testing.expect(t, rok && rv.verb == .Revoke)
	bad := []string {
		"login",
		"auth nothing",
		"auth login --timeout 0",
		"auth login --timeout 601",
		"auth login --timeout x",
		"auth login --account a --account b",
		"auth login --no-browser=1",
		"auth login --no-browser --no-browser",
		"auth login --account",
		"auth login --account --no-browser",
		"auth login --account=",
		"auth login --account UPPER",
		"auth login --service youtube",
		"auth login --client-file",
		"auth login extra",
		"auth accounts --account a",
		"auth status --no-browser",
		"auth revoke --account work",
		"auth revoke --confirm-account work",
		"auth revoke --account work --confirm-account other",
		"auth logout --confirm-account a",
		"auth login --service gmail --service gmail --service gmail --service gmail --service gmail --service gmail --service gmail --service gmail --service gmail",
	}
	for words in bad {
		_, good := parse_words(words)
		testing.expectf(t, !good, "%q", words)
	}
}

@(test)
messages_name_the_command :: proc(t: ^testing.T) {
	rows := [?]struct {
		status: Status,
		needs:  []Need,
		want:   string,
	} {
		{.Scope_Missing, {{.Calendar, .Reader}}, `The Google account "work" has not allowed calendar:reader. Run: noko google auth login --account work --service calendar:reader`},
		{.Sign_In_Again, nil, `Google no longer accepts the sign-in of "work". Run: noko google auth login --account work`},
		{.Not_Signed_In, nil, `There is no Google sign-in for "work". Run: noko google auth login --account work`},
		{.Replaced, nil, `Another sign-in of "work" replaced the one this command started with, so it was left alone. Run the command again.`},
	}
	for row in rows {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		message(&b, row.status, "work", row.needs)
		testing.expect_value(t, strings.to_string(b), row.want)
	}
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	unidentified_message(&b, "work", {{.Gmail, .Reader}})
	testing.expect_value(t, strings.to_string(b), `The saved sign-in of "work" has no login identity, because an earlier noko wrote it, so noko cannot tell whether it is the one this command started with. It was left unchanged, and another try gives the same answer. Check the account: noko google auth accounts. Then remove the local copy: noko google auth logout --account work. Then sign in again: noko google auth login --account work --service gmail:reader. Logout does not end the access that Google granted: noko stays listed at https://myaccount.google.com/permissions`)
}
