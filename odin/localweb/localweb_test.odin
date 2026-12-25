#+test
package localweb

import "core:testing"

@(private = "file")
TOKEN :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
run :: proc(method, target: string, headers: []Header, announced: u64 = 0) -> (Admitted, Reject) {
	scratch: [256]u8
	return admit(Gate{port = 8787, csrf = TOKEN, peer_loopback = true}, method, target, headers, announced, scratch[:])
}

@(test)
size_decisions_cover_the_boundaries :: proc(t: ^testing.T) {
	top := max(u64)
	testing.expect(t, size_admit(0, 0, 0))
	testing.expect(t, size_admit(10, 10, 10))
	testing.expect(t, !size_admit(11, 0, 10))
	testing.expect(t, !size_admit(0, 11, 10))
	testing.expect(t, !size_admit(top, 0, 10))
	testing.expect(t, append_fits(0, 0, 0))
	testing.expect(t, append_fits(4, 6, 10))
	testing.expect(t, !append_fits(4, 7, 10))
	testing.expect(t, !append_fits(1, top, top))
	testing.expect(t, append_fits(0, top, top))
	testing.expect(t, !append_fits(11, 0, 10))
}

@(test)
authority_must_name_the_bound_port :: proc(t: ^testing.T) {
	for host in ([]string{"127.0.0.1:8787", "localhost:8787"}) {
		_, r := run("GET", "/healthz", []Header{{"Host", host}})
		testing.expect_value(t, r, Reject.None)
	}
	for host in ([]string{"127.0.0.1:8788", "127.0.0.1", "example.test:8787", "127.0.0.1:08787", "LOCALHOST:8787"}) {
		_, r := run("GET", "/healthz", []Header{{"Host", host}})
		testing.expect_value(t, r, Reject.Invalid_Host)
	}
	_, twice := run("GET", "/healthz", []Header{{"Host", "127.0.0.1:8787"}, {"host", "127.0.0.1:8787"}})
	testing.expect_value(t, twice, Reject.Invalid_Host)
}

@(test)
paths_are_decoded_once_and_classified :: proc(t: ^testing.T) {
	host := []Header{{"Host", "127.0.0.1:8787"}}
	for bad in ([]string{"//healthz", "/healthz/", "/api/%2e%2e", "/api/%2f", "/api/%zz", "/api/%00", "/api/%ff", "api", "/a#b"}) {
		_, r := run("GET", bad, host)
		testing.expect_value(t, r, Reject.Invalid_Path)
	}
	a, r := run("GET", "/health%7A?x=1", host)
	testing.expect(t, r == .None && a.action == .Health)
	b, rb := run("GET", "/api/v1/bootstrap", host)
	testing.expect(t, rb == .None && b.action == .Bootstrap)
	c, rc := run("POST", "/api/v1/bootstrap", host)
	testing.expect(t, rc == .None && c.action == .Unknown_Api)
	d, rd := run("GET", "/api/v1/auth/device/poll", host)
	testing.expect(t, rd == .None && d.action == .Auth_Unavailable)
	e, re := run("GET", "/api/v1/auth/other", host)
	testing.expect(t, re == .None && e.action == .Unknown_Auth)
	for gone in ([]string{"/api/v1/pairing/redeem", "/distributed/v1/worker", "/api/v1", "/api/v2/x", "/api/v1/workflow-editor/generations/1"}) {
		_, missing := run("GET", gone, host)
		testing.expect_value(t, missing, Reject.Not_Found)
	}
	_, method := run("HEAD", "/healthz", host)
	testing.expect_value(t, method, Reject.Method_Not_Allowed)
}

@(test)
browser_mutation_needs_origin_token_and_json :: proc(t: ^testing.T) {
	good := [4]Header {
		{"Host", "127.0.0.1:8787"},
		{"Origin", "http://127.0.0.1:8787"},
		{"X-Noko-CSRF", TOKEN},
		{"Content-Type", "application/json; charset=utf-8"},
	}
	_, ok := run("POST", "/api/v1/x", good[:])
	testing.expect_value(t, ok, Reject.None)
	wrong := good
	wrong[1].value = "http://localhost:8787"
	_, origin := run("POST", "/api/v1/x", wrong[:])
	testing.expect_value(t, origin, Reject.Invalid_Origin)
	wrong = good
	wrong[2].value = "0000000000000000000000000000000000000000000000000000000000000000"
	_, csrf := run("POST", "/api/v1/x", wrong[:])
	testing.expect_value(t, csrf, Reject.Invalid_Csrf)
	wrong = good
	wrong[3].value = "text/plain"
	_, media := run("POST", "/api/v1/x", wrong[:])
	testing.expect_value(t, media, Reject.Media_Type)
	mixed := []Header{{"Host", "127.0.0.1:8787"}, {"X-Noko-Profile", "a"}, {"X-Riela-Profile", "a"}}
	_, profile := run("GET", "/healthz", mixed)
	testing.expect_value(t, profile, Reject.Invalid_Profile)
	bearer := []Header{{"Host", "127.0.0.1:8787"}, {"Authorization", "Basic x"}}
	_, authorization := run("GET", "/healthz", bearer)
	testing.expect_value(t, authorization, Reject.Invalid_Bearer)
}

@(test)
announced_limits_follow_the_route :: proc(t: ^testing.T) {
	host := []Header{{"Host", "127.0.0.1:8787"}}
	_, health := run("GET", "/healthz", host, 1)
	testing.expect_value(t, health, Reject.Body_Too_Large)
	_, auth := run("POST", "/api/v1/auth/logout", host, AUTH_BODY_MAX)
	testing.expect_value(t, auth, Reject.None)
	_, auth_over := run("POST", "/api/v1/auth/logout", host, AUTH_BODY_MAX + 1)
	testing.expect_value(t, auth_over, Reject.Body_Too_Large)
	_, api := run("POST", "/api/v1/x", host, API_BODY_MAX)
	testing.expect_value(t, api, Reject.None)
	_, api_over := run("POST", "/api/v1/x", host, API_BODY_MAX + 1)
	testing.expect_value(t, api_over, Reject.Body_Too_Large)
}

@(test)
overview_never_invents_an_empty_inventory :: proc(t: ^testing.T) {
	testing.expect_value(t, reply_for(.Overview, .Proven_Empty).status, 200)
	testing.expect_value(t, reply_for(.Overview, .Present).status, 503)
	testing.expect_value(t, reply_for(.Overview, .Unreadable).status, 503)
}

@(test)
discovery_record_is_strict :: proc(t: ^testing.T) {
	buf: [RECORD_BUF]u8
	text := render_record(buf[:], 7, 4000, TOKEN)
	port, ok := parse_record(transmute([]u8)text)
	testing.expect(t, ok && port == 4000)
	minimal := `{"host":"127.0.0.1","port":1}`
	low, low_ok := parse_record(transmute([]u8)minimal)
	testing.expect(t, low_ok && low == 1)
	bad := []string {
		``,
		`[]`,
		`{"host":"127.0.0.1"}`,
		`{"port":1}`,
		`{"host":"10.0.0.1","port":1}`,
		`{"host":"127.0.0.1","port":0}`,
		`{"host":"127.0.0.1","port":65536}`,
		`{"host":"127.0.0.1","port":"1"}`,
		`{"host":"127.0.0.1","port":1,"port":2}`,
		`{"host":"127.0.0.1","port":1}{}`,
		`{"host":"127.0.0.1","port":1,}`,
		`{"host":"127.0.0.1","port":1.5}`,
	}
	for record in bad {
		_, accepted := parse_record(transmute([]u8)record)
		testing.expectf(t, !accepted, "accepted %s", record)
	}
}

@(test)
cleanup_preserves_missing_unsafe_and_replaced_state :: proc(t: ^testing.T) {
	mine := "mine"
	other := "next"
	a := transmute([]u8)mine
	b := transmute([]u8)other
	testing.expect_value(t, cleanup_decision(true, true, a, a), Cleanup.Remove)
	testing.expect_value(t, cleanup_decision(true, true, b, a), Cleanup.Preserve)
	testing.expect_value(t, cleanup_decision(true, false, a, a), Cleanup.Preserve)
	testing.expect_value(t, cleanup_decision(false, true, a, a), Cleanup.Preserve)
}
