package line

import "core:testing"
import lw "noko:localweb"

Line_Probe :: struct {
	id, method, target: string,
	expected:           lw.Account_Line,
}

expect_line :: proc(t: ^testing.T, probe: Line_Probe, observed: lw.Account_Line) -> bool {
	return testing.expectf(t, observed.method == probe.expected.method, "%s: method", probe.id) &&
	       testing.expectf(t, observed.path == probe.expected.path, "%s: path", probe.id)
}

observe_line :: proc(t: ^testing.T, probe: Line_Probe) -> bool {
	method_bytes: [8]u8
	target_bytes: [64]u8
	method := method_bytes[:len(probe.method)]
	target := target_bytes[:len(probe.target)]
	copy(method, probe.method)
	copy(target, probe.target)
	if !testing.expectf(t, string(method) == probe.method, "%s: method bytes", probe.id) {return false}
	if !testing.expectf(t, string(target) == probe.target, "%s: target bytes", probe.id) {return false}

	observed := lw.account_request_line(string(method), string(target))
	if !expect_line(t, probe, observed) {return false}
	if !testing.expectf(t, string(method) == probe.method, "%s: method bytes", probe.id) {return false}
	if !testing.expectf(t, string(target) == probe.target, "%s: target bytes", probe.id) {return false}

	for i in 0 ..< len(method) {method[i] = 'x'}
	for i in 0 ..< len(target) {target[i] = 'x'}
	return expect_line(t, probe, observed)
}

@(test)
account_literal_line :: proc(t: ^testing.T) {
	// Keep probe order for the login_finish_to_register_finish control
	// (login_finish: path) and query_stripping control (status?: path).
	probes := [?]Line_Probe{
		// Ceremony 1222 at S.head, input 1047. Compare method and target only,
		// using head row 2326, step 0, inputs.rows["17"], columns 10 and 11.
		{"status", "GET", "/api/v1/auth/status", {.get, .status}},
		{"register_options", "POST", "/api/v1/auth/register/options", {.post, .register_options}},
		{"login_options", "POST", "/api/v1/auth/login/options", {.post, .login_options}},
		{"register_finish", "POST", "/api/v1/auth/register/finish", {.post, .register_finish}},
		{"login_finish", "POST", "/api/v1/auth/login/finish", {.post, .login_finish}},
		{"logout", "POST", "/api/v1/auth/logout", {.post, .logout}},

		{"status_post", "POST", "/api/v1/auth/status", {.post, .status}},
		{"register_options_get", "GET", "/api/v1/auth/register/options", {.get, .register_options}},
		{"login_options_get", "GET", "/api/v1/auth/login/options", {.get, .login_options}},
		{"register_finish_get", "GET", "/api/v1/auth/register/finish", {.get, .register_finish}},
		{"login_finish_get", "GET", "/api/v1/auth/login/finish", {.get, .login_finish}},
		{"logout_get", "GET", "/api/v1/auth/logout", {.get, .logout}},

		{"status_head", "HEAD", "/api/v1/auth/status", {.other, .status}},
		{"status_lower_get", "get", "/api/v1/auth/status", {.other, .status}},
		{"status_empty_method", "", "/api/v1/auth/status", {.other, .status}},
		{"status_get_nul", "GET\x00", "/api/v1/auth/status", {.other, .status}},

		{"status?", "GET", "/api/v1/auth/status?", {.get, .other}},
		{"status?x", "GET", "/api/v1/auth/status?x", {.get, .other}},
		{"status/", "GET", "/api/v1/auth/status/", {.get, .other}},
		{"status_nul", "GET", "/api/v1/auth/status\x00", {.get, .other}},
		{"status#x", "GET", "/api/v1/auth/status#x", {.get, .other}},
		{"escaped_status", "GET", "/api/v1/auth/%73tatus", {.get, .other}},
		{"capitalized_status", "GET", "/api/v1/auth/Status", {.get, .other}},
		{"root", "GET", "/", {.get, .other}},
		{"health", "GET", "/healthz", {.get, .other}},
		{"device_info", "GET", "/api/v1/auth/device/info", {.get, .other}},
		{"account_instances", "GET", "/api/v1/account/instances", {.get, .other}},
		{"empty", "", "", {.other, .other}},
	}
	for probe in probes {
		if !observe_line(t, probe) {return}
	}
}
