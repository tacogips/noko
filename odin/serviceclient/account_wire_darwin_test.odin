#+test
package serviceclient

import "core:strings"
import "core:testing"
import "core:time"
import "core:fmt"
import lw "../localweb"

@(test)
native_account_requests_keep_account_and_device_headers_separate :: proc(t: ^testing.T) {
	buf: [512]u8
	origin :: "https://accounts.example:9443"
	token :: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	for route in ([?]Account_Route{.Start, .Poll, .Cancel}) {
		n, ok := account_header(buf[:], route, 65535, "", "", 2)
		if !testing.expect(t, ok) {return}
		head := string(buf[:n])
		testing.expect(t, strings.contains(head, "\r\nHost: 127.0.0.1:65535\r\n"))
		testing.expect(t, !strings.contains(head, "Origin:") && !strings.contains(head, "Cookie:") && !strings.contains(head, "CSRF"))
		_, refused := account_header(buf[:], route, 65535, origin, "", 2)
		testing.expect(t, !refused)
	}
	n, ok := account_header(buf[:], .Logout, 65535, origin, token, 2)
	if !testing.expect(t, ok) {return}
	testing.expect(t, strings.count(string(buf[:n]), "\r\nOrigin: " + origin + "\r\n") == 1)
	testing.expect(t, strings.count(string(buf[:n]), "\r\nCookie: noko_session=" + token + "\r\n") == 1)
	_, fits := account_header(buf[:n+2], .Logout, 65535, origin, token, 2)
	testing.expect(t, fits)
	buf = {}
	_, oversized := account_header(buf[:n+1], .Logout, 65535, origin, token, 2)
	testing.expect(t, !oversized && buf == {})
}

@(test)
native_finish_body_accepts_exact_cap_and_refuses_before_writing_overflow :: proc(t: ^testing.T) {
	ceremony :: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	assertion := Assertion{id_n = 16, client_n = 250, authenticator_n = 37, signature_n = 64, handle_n = 16}
	probe: [lw.AUTH_BODY_MAX]u8
	body, fits := assertion_body(probe[:], ceremony, &assertion)
	if !testing.expect(t, fits) {return}
	// Vary both base64 ranges to cover all attainable encoded lengths.
	desired := lw.AUTH_BODY_MAX - len(body)
	hits: int
	for client_add in 0..=2 {
		assertion.client_n = 250 + client_add
		for n in (37 + desired * 3 / 4 - 8)..=(37 + desired * 3 / 4 + 8) {
			assertion.authenticator_n = n
			full, ok := assertion_body(probe[:], ceremony, &assertion)
			if !ok || len(full) != lw.AUTH_BODY_MAX {continue}
			hits += 1
			probe = {}
			_, one_over := assertion_body(probe[:lw.AUTH_BODY_MAX-1], ceremony, &assertion)
			testing.expect(t, !one_over && probe == {})
		}
	}
	testing.expect(t, hits > 0)
	_, at_limit := account_header(probe[:512], .Finish, 65535, "https://accounts.example", "", lw.AUTH_BODY_MAX)
	_, above_limit := account_header(probe[:512], .Finish, 65535, "https://accounts.example", "", lw.AUTH_BODY_MAX + 1)
	testing.expect(t, at_limit && !above_limit)
}

@(test)
native_passkey_options_accept_only_an_unexpired_integer_budget :: proc(t: ^testing.T) {
	prefix :: `{"ceremonyID":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","publicKey":{"allowCredentials":[],"challenge":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","rpId":"localhost","timeout":`
	suffix :: `,"userVerification":"required"}}`
	origin :: "http://localhost:8787"
	token: [43]u8
	req: Passkey_Request
	raw := prefix + "300000" + suffix
	since := time.tick_now()
	if !testing.expect(t, decode_options(raw, origin, since, &req, &token)) {return}
	testing.expect_value(t, time.tick_diff(since, req.deadline), 300 * time.Second)
	expired := time.tick_add(since, -300 * time.Second)
	testing.expect(t, !decode_options(raw, origin, expired, &req, &token))
	for bad in ([?]string{"0", "-1", "300001", "3e5", "1.5", `"10"`, "null"}) {
		input := fmt.tprintf("%s%s%s", prefix, bad, suffix)
		testing.expect(t, !decode_options(input, origin, since, &req, &token))
	}
}
