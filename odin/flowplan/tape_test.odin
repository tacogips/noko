#+test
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
test_scan_rejects_malformed_token_order :: proc(t: ^testing.T) {
	// A complete syntax pass must reject these even when the token tape fills
	// before the offending token; no partial tape is a valid document.
	cases := []string{
		`{1:2}`, `{"a" 1}`, `{"a":}`, `{"a":1 "b":2}`,
		`{"a":1,,"b":2}`, `[1 2]`, `[1,,2]`, `[{}{}]`,
		`{"a":[1,2}}`, `[{"a":1]}`, `{"a":true} null`,
	}
	for input in cases {
		pool: [128]u8
		full: [32]Token
		short: [1]Token
		bytes := transmute([]u8)input
		testing.expect_value(t, scan(bytes, pool[:], full[:]).code, Syntax.Invalid_Json)
		testing.expect_value(t, scan(bytes, pool[:], short[:]).code, Syntax.Invalid_Json)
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

@(test)
test_scan_limits_and_error_precedence :: proc(t: ^testing.T) {
	pool: [512]u8
	tape: [2]Token
	// Token exhaustion is reported only after the remaining syntax is checked.
	valid := `[1,2]`
	invalid := `[1,2,]`
	testing.expect_value(t, scan(transmute([]u8)valid, pool[:], tape[:]).code, Syntax.Limit)
	testing.expect_value(t, scan(transmute([]u8)invalid, pool[:], tape[:]).code, Syntax.Invalid_Json)

	// Opening a 65th container fails even when the innermost one is empty.
	depth64: [128]u8
	for i in 0..<64 { depth64[i] = '['; depth64[64+i] = ']' }
	large_tape: [65]Token
	testing.expect_value(t, scan(depth64[:], pool[:], large_tape[:]).code, Syntax.None)
	depth65: [130]u8
	for i in 0..<65 { depth65[i] = '['; depth65[65+i] = ']' }
	testing.expect_value(t, scan(depth65[:], pool[:], large_tape[:]).code, Syntax.Limit)
}

@(test)
test_scan_rejects_invalid_utf8_and_numbers :: proc(t: ^testing.T) {
	pool: [128]u8
	tape: [16]Token
	bad_utf8 := [][4]u8{{'"', 0xc0, 0x80, '"'}, {'"', 0xed, 0xa0, '"'}, {'"', 0xf5, 0x80, '"'}}
	for &input in bad_utf8 {
		testing.expect_value(t, scan(input[:], pool[:], tape[:]).code, Syntax.Invalid_Json)
	}
	bad_values := []string{`-`, `1.`, `1e+`, `+1`, `00`, `"\uDC00"`, `"\uD800\u0041"`}
	for input in bad_values {
		testing.expect_value(t, scan(transmute([]u8)input, pool[:], tape[:]).code, Syntax.Invalid_Json)
	}
}

@(test)
test_scan_nested_token_ranges_and_decoding :: proc(t: ^testing.T) {
	input := `[{"x":["\uD83D\uDE00",{}]},false]`
	pool: [128]u8
	tape: [16]Token
	s := scan(transmute([]u8)input, pool[:], tape[:])
	testing.expect_value(t, s.code, Syntax.None)
	testing.expect_value(t, s.count, 7)
	// Container next indices must skip their complete subtrees, including keys.
	testing.expect_value(t, tape[0].next, u32(7))
	testing.expect_value(t, tape[1].next, u32(6))
	testing.expect_value(t, tape[3].next, u32(6))
	testing.expect_value(t, tape[5].next, u32(6))
	testing.expect_value(t, tape[6].kind, Token_Kind.False)
	testing.expect_value(t, string(pool[tape[4].offset:][:tape[4].size]), "😀")
}
