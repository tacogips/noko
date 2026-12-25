#+test
// Expected values come from RFC 7636, RFC 6749, the Rust scope table and
// docs/migration/noko-google-auth.md, never from the code under test.
package connector_google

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
	testing.expect_value(t, valid, 13)
	for bad in ([]string{"docs:draft", "gmail:writer", "calendar:owner", "youtube", "", "gmail:", ":reader", "Gmail"}) {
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
}

@(test)
replace_rule :: proc(t: ^testing.T) {
	states := [?]auth.State{.Absent, .Active, .Rejected, .Revoked}
	for before in states {
		for after in states {
			held := (before == .Active || before == .Rejected) && (after == .Active || after == .Rejected)
			testing.expectf(t, may_replace({before, 3, "a"}, {after, 3, "b"}), "same generation %v %v", before, after)
			testing.expectf(t, may_replace({before, 3, "a"}, {after, 4, "a"}) == held, "same scopes %v %v", before, after)
			testing.expectf(t, !may_replace({before, 3, "a"}, {after, 4, "b"}), "other scopes %v %v", before, after)
		}
	}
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
	}
	for row in rows {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		message(&b, row.status, "work", row.needs)
		testing.expect_value(t, strings.to_string(b), row.want)
	}
}
