package flowplan

import "core:testing"

@(test)
test_scan_strict_syntax :: proc(t: ^testing.T) {
	cases := []struct {input: string, code: Syntax}{
		{`{"a":[1,true,null,"\uD834\uDD1E"]}`, .None},
		{`{"a":1,}`, .Invalid_Json},
		{`[1,]`, .Invalid_Json},
		{`"\uD800"`, .Invalid_Json},
		{`01`, .Invalid_Json},
		{`true false`, .Invalid_Json},
	}
	for c in cases {
		pool: [256]u8
		tape: [64]Token
		s := scan(transmute([]u8)c.input, pool[:], tape[:])
		testing.expect_value(t, s.code, c.code)
	}
}

@(test)
test_scan_decoded_keys_and_ranges :: proc(t: ^testing.T) {
	input := `{"a": ["x", {"\u0061": "\uD834\uDD1E"}], "b": 2}`
	pool: [256]u8
	tape: [64]Token
	s := scan(transmute([]u8)input, pool[:], tape[:])
	testing.expect_value(t, s.code, Syntax.None)
	testing.expect_value(t, tape[0].next, u32(s.count))
	testing.expect_value(t, string(pool[tape[1].offset:][:tape[1].size]), "a")
	testing.expect_value(t, string(pool[tape[5].offset:][:tape[5].size]), "a")
}
