#+test
package turnproposal

import "core:testing"

CANONICAL_GRANT :: "turn-update-v1 01000000000000000000000000000000 20 02000000000000000000000000000000 64656d6f 1 2 6e 610ac3a9"

@(test)
grant_round_trip :: proc(t: ^testing.T) {
	g, decoded := decode(CANONICAL_GRANT)
	if !testing.expect(t, decoded) {return}
	testing.expect_value(t, string(g.workflow[:g.workflow_len]), "demo")
	testing.expect_value(t, string(g.node[:g.node_len]), "n")
	testing.expect_value(t, string(g.text[:g.text_len]), "a\né")
	testing.expect_value(t, g.expires, i64(20))
	testing.expect_value(t, g.version, i64(1))
	testing.expect_value(t, g.revision, i64(2))
	buf: [MAX_MESSAGE]u8
	text, ok := encode(buf[:], &g)
	testing.expect(t, ok)
	testing.expect_value(t, text, CANONICAL_GRANT)
	_, short := encode(buf[:len(CANONICAL_GRANT) - 1], &g)
	testing.expect(t, !short)
}

@(test)
grant_refuses_noncanonical_input :: proc(t: ^testing.T) {
	base := "turn-update-v1 01000000000000000000000000000000 "
	for suffix in ([]string{
		"020 02000000000000000000000000000000 64656d6f 1 2 6e 61",
		"9223372036854775808 02000000000000000000000000000000 64656d6f 1 2 6e 61",
		"20 02000000000000000000000000000000 64656d6f 1 2 6e 6A",
		"20 02000000000000000000000000000000 64656d6f 1 2 6e ff",
		"20 02000000000000000000000000000000 64656d6f 1 2 6e 00",
		"20 02000000000000000000000000000000 64656d6f 1 2 6e 61 ",
		"20 02000000000000000000000000000000 64656d6f 1 2 6e  61",
	}) {
		buf: [MAX_MESSAGE]u8
		n := copy(buf[:],base)
		n += copy(buf[n:],suffix)
		_, ok := decode(string(buf[:n]))
		testing.expect(t,!ok)
	}
}

@(test)
time_fences :: proc(t: ^testing.T) {
	testing.expect(t, live_at(19,1,20,20,0,false))
	testing.expect(t,!live_at(20,1,20,20,0,false))
	testing.expect(t,!live_at(19,1,20,20,19,false))
	testing.expect(t,!live_at(1,2,20,20,0,false))
	testing.expect(t,live_at(13,1,20,20,0,true))
	testing.expect(t,!live_at(14,1,20,20,0,true))
}
