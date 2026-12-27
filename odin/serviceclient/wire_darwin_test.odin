#+test
package serviceclient

import "core:testing"
import "core:strings"

@(test)
decodes_exact_responses :: proc(t: ^testing.T) {
	raw :: `{"data":{"sessionStatus":{"sessionId":"7","revision":"4","terminal":{"cause":"succeeded"}}}}`
	value, err := decode_status(raw, 7)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, value, Facts{run = 7, revision = 4, cause = .Succeeded})
	_, mismatch := decode_status(raw, 8)
	testing.expect_value(t, mismatch, Error.Denied)
	bad := []string{
		raw + "x",
		raw + "\x00",
		`{"data":{"sessionStatus":{"sessionId":"7","revision":"4","terminal":null,"terminal":null}}}`,
		`{"data":{"sessionStatus":{"sessionId":"07","revision":"4","terminal":null}}}`,
		`{"data":{"sessionStatus":{"sessionId":"7","revision":"4","terminal":null}},"errors":[]}`,
	}
	for malformed in bad {
		got, issue := decode_status(malformed, 7)
		testing.expect_value(t, issue, Error.Denied)
		testing.expect_value(t, got, Facts{})
	}
	human: Human
	testing.expect(t, decode_auth(`{"status":"authorized","token":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","user":"kim"}`, "kim", &human))
	testing.expect(t, decode_auth(`{"method":"passkey","origin":"http://localhost:8787","status":"signed-in","user":"kim"}`, "kim"))
	// A syntactically valid but oversized user would exhaust the fixed
	// decode arena. An allocation failure cannot produce a human session.
	large: [1024]u8
	wire: [1200]u8
	for &c in large {c = 'a'}
	buffer := strings.builder_from_bytes(wire[:])
	strings.write_string(&buffer, `{"status":"authorized","token":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","user":"`)
	strings.write_string(&buffer, string(large[:]))
	strings.write_string(&buffer, `"}`)
	empty: Human
	testing.expect(t, !decode_auth(strings.to_string(buffer), "kim", &empty) && empty == {})
	head :: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 40"
	count, got := parse_head(head)
	testing.expect_value(t, got, Error.None)
	testing.expect_value(t, count, 40)
	_, duplicate := parse_head(head + "\r\ncontent-length: 40")
	testing.expect_value(t, duplicate, Error.Denied)
}

@(test)
poll_request_is_exact :: proc(t: ^testing.T) {
	w: Wire
	frame :: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\nBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\n"
	body :: `{"deviceID":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","deviceSecret":"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"}`
	expected :: "POST /api/v1/auth/device/poll HTTP/1.1\r\nHost: 127.0.0.1:9876\r\nContent-Type: application/json\r\nContent-Length: 119\r\nConnection: close\r\n\r\n" + body
	testing.expect_value(t, string(build_request(&w, .Poll, 9876, 0, frame)), expected)
}
