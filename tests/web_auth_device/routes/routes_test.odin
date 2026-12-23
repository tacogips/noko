package routes

import "core:testing"
import lw "../../../odin/localweb"

@(private = "file")
ORIGIN :: "http://127.0.0.1:4000"

@(private = "file")
GATE :: lw.Gate{port = 4000, csrf = "token", peer_loopback = true}

@(test)
only_exact_targets_select_a_route :: proc(t: ^testing.T) {
	testing.expect_value(t, lw.device_route("/api/v1/auth/device/start"), lw.Device_Route.Start)
	testing.expect_value(t, lw.device_route("/api/v1/auth/device/info"), lw.Device_Route.Info)
	testing.expect_value(t, lw.device_route("/api/v1/auth/device/poll"), lw.Device_Route.Poll)
	testing.expect_value(t, lw.device_route("/api/v1/auth/device/cancel"), lw.Device_Route.Cancel)
	for target in ([]string{
		"/api/v1/auth/device/start/", "/api/v1/auth/device/start?a=1", "/api/v1/auth/device/%73tart",
		"/api/v1/auth/device", "/api/v1/auth/login/options",
	}) {
		testing.expect_value(t, lw.device_route(target), lw.Device_Route.None)
	}
}

@(test)
native_and_browser_admission_differ :: proc(t: ^testing.T) {
	json := lw.Header{"Content-Type", "application/json; charset=utf-8"}
	native := []lw.Header{json}
	browser := []lw.Header{{"Host", "127.0.0.1:4000"}, {"Origin", ORIGIN}, {"X-Noko-CSRF", "token"}, json}
	for route in ([]lw.Device_Route{.Start, .Poll, .Cancel}) {
		testing.expect_value(t, lw.device_admit(GATE, "POST", route, native, ORIGIN), lw.Reject.None)
		testing.expect_value(t, lw.device_admit(GATE, "POST", route, browser, ORIGIN), lw.Reject.Invalid_Origin)
		testing.expect_value(t, lw.device_admit(GATE, "POST", route, []lw.Header{{"X-Riela-CSRF", "token"}, json}, ORIGIN), lw.Reject.Invalid_Origin)
		testing.expect_value(t, lw.device_admit(GATE, "GET", route, native, ORIGIN), lw.Reject.Method_Not_Allowed)
		testing.expect_value(t, lw.device_admit(GATE, "POST", route, []lw.Header{}, ORIGIN), lw.Reject.Media_Type)
	}
	testing.expect_value(t, lw.device_admit(GATE, "POST", .Info, browser, ORIGIN), lw.Reject.None)
	testing.expect_value(t, lw.device_admit(GATE, "POST", .Info, native, ORIGIN), lw.Reject.Invalid_Origin)
	stale := []lw.Header{{"Host", "127.0.0.1:4000"}, {"Origin", ORIGIN}, {"X-Noko-CSRF", "stale"}, json}
	testing.expect_value(t, lw.device_admit(GATE, "POST", .Info, stale, ORIGIN), lw.Reject.Invalid_Csrf)
	other := []lw.Header{{"Host", "localhost:4000"}, {"Origin", "http://localhost:4000"}, {"X-Noko-CSRF", "token"}, json}
	testing.expect_value(t, lw.device_admit(GATE, "POST", .Info, other, ORIGIN), lw.Reject.Invalid_Origin)
}

@(private = "file")
parse :: proc(route: lw.Device_Route, body: string, scratch: []u8) -> (lw.Device_Body, bool) {
	return lw.device_parse(route, transmute([]u8)body, scratch)
}

@(test)
bodies_are_strict :: proc(t: ^testing.T) {
	scratch: [256]u8
	_, ok := parse(.Start, " {} ", scratch[:])
	testing.expect(t, ok)
	parsed: lw.Device_Body
	parsed, ok = parse(.Poll, `{"deviceSecret":"s","device\u0049D":"a\/b"}`, scratch[:])
	testing.expect(t, ok && parsed.device_id == "a/b" && parsed.device_secret == "s")
	parsed, ok = parse(.Info, `{"deviceID":"\ud83d\ude00"}`, scratch[:])
	testing.expect(t, ok && parsed.device_id == "\U0001F600")
	for body in ([]string{
		"", "[]", "{", `{"deviceID":1}`, `{"deviceID":"a"}x`, `{"deviceID":"a",}`,
		`{"deviceID":"a","deviceID":"a"}`, `{"deviceID":"a","device\u0049D":"a"}`, `{"deviceID":"a","extra":"b"}`,
		`{"deviceID":"a","deviceSecret":"b"}`, `{"deviceID":"\ud800"}`, `{"deviceID":"\x"}`, "{\"deviceID\":\"\x01\"}",
		"{\"deviceID\":\"\xff\"}", `{}`,
	}) {
		_, accepted := parse(.Info, body, scratch[:])
		testing.expectf(t, !accepted, "info accepted %q", body)
	}
	_, ok = parse(.Start, `{"deviceID":"a"}`, scratch[:])
	testing.expect(t, !ok)
	_, ok = parse(.Cancel, `{"deviceID":"a"}`, scratch[:])
	testing.expect(t, !ok)
}
