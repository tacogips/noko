#+test
package webhost

import "core:testing"
import "../envlive"

@(test)
control_requests_need_an_exact_frame :: proc(t: ^testing.T) {
	buf: [512]u8
	n, ok := encode_request(buf[:], {.Reload, "default", "alpha"})
	testing.expect(t, ok)
	request, decoded := decode_request(buf[:n])
	testing.expect(t, decoded && request.verb == .Reload && request.profile == "default" && request.identity == "alpha")
	for cut in 0 ..< n {
		_, partial := decode_request(buf[:cut])
		testing.expect(t, !partial)
	}
	_, trailing := decode_request(buf[:n + 1])
	testing.expect(t, !trailing)
	for at in ([]int{2, 3}) {
		changed := buf
		changed[at] = 9
		_, accepted := decode_request(changed[:n])
		testing.expect(t, !accepted)
	}
	big: [CONTROL_MAX + 1]u8
	_, oversized := decode_request(big[:])
	testing.expect(t, !oversized)
	_, bad_name := encode_request(buf[:], {.Status, "default", "a/b"})
	_, bad_profile := encode_request(buf[:], {.Status, "..", "alpha"})
	testing.expect(t, !bad_name && !bad_profile)
}

@(test)
control_replies_round_trip_names_only :: proc(t: ^testing.T) {
	reply := Control_Reply{code = .Ok, generation = max(u64), identity = "alpha"}
	testing.expect(t, envlive.names_add(&reply.names, "B") && envlive.names_add(&reply.names, "a"))
	buf: [CONTROL_MAX]u8
	n, ok := encode_reply(buf[:], reply)
	testing.expect(t, ok)
	back, decoded := decode_reply(buf[:n])
	testing.expect(t, decoded && back.code == .Ok && back.generation == max(u64) && back.identity == "alpha" && back.names == reply.names)
	_, partial := decode_reply(buf[:n - 1])
	testing.expect(t, !partial)
	m, encoded := encode_reply(buf[:], {code = .Exhausted, generation = 7})
	testing.expect(t, encoded && m == 4)
	empty, fine := decode_reply(buf[:m])
	testing.expect(t, fine && empty.code == .Exhausted && empty.generation == 0 && empty.names.count == 0)
}
