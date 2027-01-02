package gmail

import "core:encoding/json"

// Synthetic OAuth responses. They are fixed strings that a test harness can
// select and are parsed in memory only. No token is persisted and nothing here
// reads a credential store. The parser rejects absent, malformed, mismatched,
// expired and overprivileged responses. The whole file compiles to nothing
// unless GMAIL_FIXTURE is set.

// Keeps the import used when the fixture body is excluded.
@(private = "file")
_json_value :: json.Value

when FIXTURE {
	FIXTURE_TOKEN :: "synthetic-bearer-token"

	@(private)
	FIXTURE_OAUTH := [?]string {
		`{"access_token":"synthetic-bearer-token","token_type":"Bearer","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.readonly"}`,
		`{"access_token":"synthetic-bearer-token","token_type":"Bearer","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.readonly https://mail.google.com/"}`,
		`{"access_token":"synthetic-bearer-token","token_type":"Bearer","expires_in":0,"scope":"https://www.googleapis.com/auth/gmail.readonly"}`,
		`{"access_token":"","token_type":"Bearer","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.readonly"}`,
		`{"token_type":"Bearer","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.readonly"}`,
		`{"access_token":"synthetic-bearer-token","token_type":"MAC","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.readonly"}`,
		`{"access_token":"other-token","token_type":"Bearer","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.readonly"}`,
		`not json`,
	}

	@(private)
	FIXTURE_OAUTH_NAMES := [?]string{"good", "overprivileged", "expired", "empty_token", "no_token", "wrong_type", "mismatched", "malformed"}

	fixture_oauth_response :: proc(name: string) -> (body: string, ok: bool) {
		for n, i in FIXTURE_OAUTH_NAMES {
			if n == name {return FIXTURE_OAUTH[i], true}
		}
		return "", false
	}

	// parse_oauth returns the bearer and the absolute expiry. now is the
	// trusted time. The scope must be exactly the readonly scope.
	parse_oauth :: proc(body: string, now: i64) -> (token: string, expires: i64, st: Status) {
		value, err := json.parse(transmute([]u8)body, .JSON, false, context.temp_allocator)
		if err != .None {return "", 0, .Bad_Response}
		defer json.destroy_value(value, context.temp_allocator)
		o, is_obj := value.(json.Object)
		if !is_obj {return "", 0, .Bad_Response}
		tok, tok_ok := string_field(o, "access_token")
		kind, kind_ok := string_field(o, "token_type")
		scope, scope_ok := string_field(o, "scope")
		life, life_ok := o["expires_in"].(json.Float)
		if !tok_ok || !kind_ok || !scope_ok || !life_ok || len(tok) == 0 {return "", 0, .Bad_Response}
		if kind != "Bearer" || scope != READONLY_SCOPE {return "", 0, .Denied}
		if life <= 0 || life > 86400 {return "", 0, .Denied}
		if tok != FIXTURE_TOKEN {return "", 0, .Bad_Response}
		return FIXTURE_TOKEN, now + i64(life), .Ok
	}
}
