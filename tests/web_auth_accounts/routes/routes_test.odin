package routes

// Public behavior of the pure account route admission and cookie text.

import lw "../../../odin/localweb"
import wa "../../../odin/webauth"
import "core:testing"

ORIGIN :: "http://localhost:8787"
// 43 characters.
TOKEN :: "AAAAAAAAAA" + "AAAAAAAAAA" + "AAAAAAAAAA" + "AAAAAAAAAA" + "AAA"

admit :: proc(method, target: string, headers: []lw.Header, announced: u64 = 0) -> lw.Auth_Admitted {
	scratch: [512]u8
	gate := lw.Gate{port = 8787, peer_loopback = true}
	return lw.auth_admit(gate, ORIGIN, method, target, headers, announced, scratch[:])
}

@(test)
account_routes_need_method_origin_and_json :: proc(t: ^testing.T) {
	host := lw.Header{"Host", "localhost:8787"}
	origin := lw.Header{"Origin", ORIGIN}
	json := lw.Header{"Content-Type", "application/json"}
	full := []lw.Header{host, origin, json}

	status := admit("GET", "/api/v1/auth/status", {host})
	testing.expect(t, status.is_auth_path && status.status == 0 && status.route == .Status)
	for target in ([]string{
		"/api/v1/auth/register/options",
		"/api/v1/auth/register/finish",
		"/api/v1/auth/login/options",
		"/api/v1/auth/login/finish",
		"/api/v1/auth/logout",
	}) {
		testing.expect_value(t, admit("POST", target, full).status, 0)
		testing.expect_value(t, admit("GET", target, full).status, 405)
		testing.expect_value(t, admit("POST", target, {host, json}).status, 403)
		testing.expect_value(t, admit("POST", target, {host, {"Origin", "http://localhost:1"}, json}).status, 403)
		testing.expect_value(t, admit("POST", target, {host, origin}).status, 415)
		testing.expect_value(t, admit("POST", target, full, lw.AUTH_BODY_MAX + 1).status, 413)
	}
	for device in ([]string{"start", "info", "poll", "cancel"}) {
		buffer: [64]u8
		n := copy(buffer[:], "/api/v1/auth/device/")
		n += copy(buffer[n:], device)
		testing.expect_value(t, admit("POST", string(buffer[:n]), full).status, 503)
	}
	testing.expect_value(t, admit("GET", "/api/v1/auth/other", {host}).status, 404)
	testing.expect(t, !admit("GET", "/healthz", {host}).is_auth_path)
	testing.expect(t, !admit("GET", "/api/v1/auth/status", {{"Host", "example.test"}}).is_auth_path)
}

@(test)
session_cookies_are_strict :: proc(t: ^testing.T) {
	token, ok := lw.extract_session_cookie({{"Cookie", "a=1; noko_session=" + TOKEN + "; b"}})
	testing.expect(t, ok && token == TOKEN)
	refused := [][]lw.Header {
		{},
		{{"Cookie", "noko_session"}},
		{{"Cookie", "noko_session=short"}},
		{{"Cookie", "noko_session=" + TOKEN + "; noko_session=" + TOKEN}},
		{{"Cookie", "noko_session=" + TOKEN}, {"Cookie", "noko_session=" + TOKEN}},
	}
	for headers in refused {
		_, accepted := lw.extract_session_cookie(headers)
		testing.expect(t, !accepted)
	}
	buffer: [256]u8
	set, set_ok := lw.format_set_cookie(buffer[:], TOKEN, ORIGIN, false)
	testing.expect(t, set_ok && set == "noko_session=" + TOKEN + "; Path=/; HttpOnly; SameSite=Strict; Max-Age=28800")
	clear, clear_ok := lw.format_set_cookie(buffer[:], "", "https://noko.example.test", true)
	testing.expect(t, clear_ok && clear == "noko_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0; Secure")
	testing.expect_value(t, lw.AUTH_SESSION_MAX_AGE, wa.SESSION_TTL_SECONDS)
	testing.expect_value(t, lw.AUTH_TOKEN_BYTES, wa.TOKEN_BYTES)
	testing.expect_value(t, lw.AUTH_SESSION_COOKIE, wa.BROWSER_SESSION_COOKIE)
}
