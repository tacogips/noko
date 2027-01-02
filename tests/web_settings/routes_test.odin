package web_settings_test

// The public route and authority decisions of odin/localweb/settings.odin.

import "core:testing"
import lw "../../odin/localweb"

TOKEN :: "synthetic-live-token"

@(test)
routes_match_exact_methods_and_targets :: proc(t: ^testing.T) {
	keys := lw.SETTINGS_KEYS_PATH
	testing.expect_value(t, lw.settings_route("GET", keys), lw.Settings_Route.Api_Keys_Read)
	testing.expect_value(t, lw.settings_route("POST", keys), lw.Settings_Route.Api_Keys_Issue)
	testing.expect_value(t, lw.settings_route("PUT", keys), lw.Settings_Route.Api_Keys_Policy)
	testing.expect_value(t, lw.settings_route("DELETE", keys), lw.Settings_Route.Api_Keys_Revoke)
	testing.expect_value(t, lw.settings_route("POST", lw.SETTINGS_SERVER_OPEN_PATH), lw.Settings_Route.Server_Open)
	for target in ([]string {
		"/api/v1/settings/api-keys/",
		"/api/v1/settings/api-keys?x=1",
		"/api/v1/settings/api%2Dkeys",
		"//api/v1/settings/api-keys",
		"/api/v1/settings/server/open/x",
	}) {
		testing.expect_value(t, lw.settings_route("POST", target), lw.Settings_Route.None)
	}
	testing.expect_value(t, lw.settings_route("HEAD", keys), lw.Settings_Route.None)
	testing.expect_value(t, lw.settings_route("GET", lw.SETTINGS_SERVER_OPEN_PATH), lw.Settings_Route.None)
}

@(private = "file")
judge :: proc(route: lw.Settings_Route, writable: bool, headers: []lw.Header) -> lw.Settings_Verdict {
	gate := lw.Gate{port = 4000, csrf = TOKEN, peer_loopback = true}
	return lw.settings_authorized(gate, "team", writable, route, headers)
}

@(test)
authority_needs_every_check :: proc(t: ^testing.T) {
	full := [?]lw.Header {
		{"Host", "127.0.0.1:4000"},
		{"Origin", "http://127.0.0.1:4000"},
		{"X-Noko-Profile", "team"},
		{"X-Noko-CSRF", TOKEN},
		{"X-Noko-Settings-Write", "1"},
		{"Content-Type", "application/json"},
	}
	testing.expect_value(t, judge(.Api_Keys_Read, false, full[:4]), lw.Settings_Verdict.Allowed)
	mutations := [?]lw.Settings_Route{.Api_Keys_Issue, .Api_Keys_Policy, .Api_Keys_Revoke, .Server_Open}
	for route in mutations {
		testing.expect_value(t, judge(route, true, full[:]), lw.Settings_Verdict.Allowed)
		testing.expect_value(t, judge(route, false, full[:]), lw.Settings_Verdict.Forbidden)
		testing.expect_value(t, judge(route, true, full[:4]), lw.Settings_Verdict.Forbidden)
		testing.expect_value(t, judge(route, true, full[:5]), lw.Settings_Verdict.Forbidden)
	}
	testing.expect_value(t, judge(.None, true, full[:]), lw.Settings_Verdict.Forbidden)

	// Drop or change one header at a time.
	for skipped in 0 ..< 4 {
		headers: [dynamic]lw.Header
		defer delete(headers)
		for header, i in full {
			if i != skipped {append(&headers, header)}
		}
		want := lw.Settings_Verdict.Invalid_Csrf if skipped == 3 else lw.Settings_Verdict.Forbidden
		testing.expect_value(t, judge(.Api_Keys_Read, true, headers[:]), want)
	}
	wrong := full
	wrong[3].value = "synthetic-stale-token"
	testing.expect_value(t, judge(.Api_Keys_Read, true, wrong[:]), lw.Settings_Verdict.Invalid_Csrf)
	for name in ([]string{"X-Riela-Profile", "X-Riela-CSRF", "Authorization", "Cookie"}) {
		headers: [dynamic]lw.Header
		defer delete(headers)
		append(&headers, ..full[:])
		append(&headers, lw.Header{name, "synthetic"})
		testing.expect_value(t, judge(.Api_Keys_Read, true, headers[:]), lw.Settings_Verdict.Forbidden)
	}
}
