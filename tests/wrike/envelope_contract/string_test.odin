package wrike_envelope_contract

import "core:encoding/json"
import "core:mem"
import "core:testing"

@(private="file")
token_Scalar :: struct {
	label, input, quoted, decoded: string,
}

// Frozen scalar bytes, in the same order on the marshal and read-back paths.
// Read-back feeds the literal token directly to the tokenizer.
@(private="file")
token_scalars :: [?]token_Scalar{
	{"empty", "", `""`, ""},
	{"quote, backslash and slash", "\"\\/", `"\"\\/"`, "\"\\/"},
	{"literal backslash-u", `\u0041`, `"\\u0041"`, `\u0041`},
	{"NUL, CR and LF", "\x00\r\n", `"\u0000\r\n"`, "\x00\r\n"},
	{"escape followed by raw UTF-8", "\xe2\x80\xa8\xc3\xa9", "\"\\u2028\xc3\xa9\"", "\xe2\x80\xa8\xc3\xa9"},
	{"slash and HTML punctuation", `/<>&'`, `"/<>&'"`, `/<>&'`},
	{"literal backslash-u2028", `\u2028`, `"\\u2028"`, `\u2028`},
	{"U+2028", "\xe2\x80\xa8", `"\u2028"`, "\xe2\x80\xa8"},
	{"C1 endpoints", "\xc2\x80\xc2\x9f", `"\u0080\u009f"`, "\xc2\x80\xc2\x9f"},
	{"U+00A0 and U+00AD", "\xc2\xa0\xc2\xad", `"\u00a0\u00ad"`, "\xc2\xa0\xc2\xad"},
	{"U+00E9", "\xc3\xa9", "\"\xc3\xa9\"", "\xc3\xa9"},
	{"decomposed acute", "e\xcc\x81", `"e\u0301"`, "e\xcc\x81"},
	{"U+0300 and U+0345", "\xcc\x80\xcd\x85", "\"\\u0300\xcd\x85\"", "\xcc\x80\xcd\x85"},
	{"U+2028 and U+2029", "\xe2\x80\xa8\xe2\x80\xa9", `"\u2028\u2029"`, "\xe2\x80\xa8\xe2\x80\xa9"},
	{"U+FEFF", "\xef\xbb\xbf", `"\ufeff"`, "\xef\xbb\xbf"},
	{"literal U+FFFD", "\xef\xbf\xbd", "\"\xef\xbf\xbd\"", "\xef\xbf\xbd"},
	{"U+D7FF and U+E000", "\xed\x9f\xbf\xee\x80\x80", `"\ud7ff\ue000"`, "\xed\x9f\xbf\xee\x80\x80"},
	{"U+FFFF and U+10000", "\xef\xbf\xbf\xf0\x90\x80\x80", "\"\\uffff\xf0\x90\x80\x80\"", "\xef\xbf\xbf\xf0\x90\x80\x80"},
	{"U+1000C", "\xf0\x90\x80\x8c", `"\ud800\udc0c"`, "\xf0\x90\x80\x8c"},
	{"U+1F600", "\xf0\x9f\x98\x80", "\"\xf0\x9f\x98\x80\"", "\xf0\x9f\x98\x80"},
	{"U+10FFFF", "\xf4\x8f\xbf\xbf", `"\udbff\udfff"`, "\xf4\x8f\xbf\xbf"},
	{"FF", "\xff", "\"\xef\xbf\xbd\"", "\xef\xbf\xbd"},
	{"stray continuations", "\x80\xbf", "\"\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd"},
	{"two-byte overlong", "\xc0\xaf", "\"\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd"},
	{"three-byte overlong", "\xe0\x9f\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"},
	{"four-byte overlong", "\xf0\x8f\x80\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"",
		"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"},
	{"encoded surrogate", "\xed\xa0\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"},
	{"truncated two-byte sequence", "\xc2", "\"\xef\xbf\xbd\"", "\xef\xbf\xbd"},
	{"truncated three-byte sequence", "\xe2\x82", "\"\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd"},
	{"truncated four-byte sequence", "\xf0\x9f\x98", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"},
	{"above U+10FFFF", "\xf4\x90\x80\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"",
		"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"},
	{"invalid leads", "\xf5\xff", "\"\xef\xbf\xbd\xef\xbf\xbd\"", "\xef\xbf\xbd\xef\xbf\xbd"},
	{"resume at ASCII then valid UTF-8", "\xc2A\xc3\xa9", "\"\xef\xbf\xbdA\xc3\xa9\"", "\xef\xbf\xbdA\xc3\xa9"},
}

@(private="file")
token_ascii_controls :: `\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000b\f\r\u000e\u000f` +
                        `\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f`
@(private="file")
token_ascii_printable :: " !\\\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
@(private="file")
token_ascii_quoted :: `"` + token_ascii_controls + token_ascii_printable + `\u007f"`
#assert(len(token_ascii_quoted) == 277)

@(private="file")
token_expect :: proc(t: ^testing.T, tokenizer: ^json.Tokenizer, label: string,
	kind: json.Token_Kind, pos: json.Pos, raw: string, want_error: json.Error = .None,
) -> (json.Token, bool) {
	got, err := json.get_token(tokenizer)
	error_matches := testing.expectf(t, err == want_error, "%s: token at offset %d error %v, want %v",
		label, pos.offset, err, want_error)
	kind_matches := testing.expectf(t, got.kind == kind, "%s: token at offset %d kind %v, want %v",
		label, pos.offset, got.kind, kind)
	testing.expectf(t, got.pos == pos, "%s: token position %v, want %v", label, got.pos, pos)
	testing.expectf(t, len(got.text) == len(raw), "%s: token at offset %d raw length %d, want %d",
		label, pos.offset, len(got.text), len(raw))
	raw_matches := testing.expectf(t, got.text == raw, "%s: token at offset %d raw bytes %q, want %q",
		label, pos.offset, got.text, raw)
	return got, error_matches && kind_matches && raw_matches
}

@(private="file")
token_expect_string :: proc(t: ^testing.T, tokenizer: ^json.Tokenizer, label: string,
	offset: int, quoted, decoded: string,
) {
	got, matches := token_expect(t, tokenizer, label, .String, {offset, 1, offset+1}, quoted)
	if !matches do return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	// Unquote may return a shortened view. The arena owns the full allocation.
	value, err := json.unquote_string(got, .JSON, mem.dynamic_arena_allocator(&arena))
	if !testing.expectf(t, err == nil, "%s: unquote error %v", label, err) do return
	testing.expectf(t, len(value) == len(decoded), "%s: unquoted length %d, want %d for %q",
		label, len(value), len(decoded), quoted)
	testing.expectf(t, value == decoded, "%s: unquoted bytes %q, want %q for %q", label, value, decoded, quoted)
}

@(private="file")
token_expect_array :: proc(t: ^testing.T, label, quoted, decoded: string, padding := 0) {
	// Vary the position of the opening quote in one stack buffer. Its contents
	// stay live and untouched until the tokenizer and unquote calls finish.
	spaces :: "       "
	ending :: ",0]"
	source: [len(spaces) + 1 + len(token_ascii_quoted) + len(ending)]u8
	spaces_view := spaces
	assert(0 <= padding && padding <= len(spaces) && len(quoted) <= len(token_ascii_quoted))
	copy(source[:padding], spaces_view[:padding])
	source[padding] = '['
	first := padding + 1
	after := first + len(quoted)
	copy(source[first:after], quoted)
	copy(source[after:], ending)

	tokenizer := json.make_tokenizer(string(source[:after+len(ending)]), .JSON, true)
	token_expect(t, &tokenizer, label, .Open_Bracket, {padding, 1, padding+1}, "[")
	token_expect_string(t, &tokenizer, label, first, quoted, decoded)
	token_expect(t, &tokenizer, label, .Comma, {after, 1, after+1}, ",")
	token_expect(t, &tokenizer, label, .Integer, {after+1, 1, after+2}, "0")
	token_expect(t, &tokenizer, label, .Close_Bracket, {after+2, 1, after+3}, "]")
	token_expect(t, &tokenizer, label, .EOF, {after+3, 1, after+4}, "", .EOF)
}

@(private="file")
token_expect_marshal :: proc(t: ^testing.T, label, input, quoted: string) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	// The marshal slice can omit builder capacity. The arena owns the allocation.
	encoded, err := json.marshal(input, {}, mem.dynamic_arena_allocator(&arena))
	if !testing.expectf(t, err == nil, "%s: marshal error %v", label, err) do return
	testing.expectf(t, encoded != nil, "%s: marshal returned nil bytes", label)
	testing.expectf(t, len(encoded) == len(quoted), "%s: marshaled length %d, want %d", label, len(encoded), len(quoted))
	testing.expectf(t, string(encoded) == quoted, "%s: marshaled bytes %q, want %q", label, string(encoded), quoted)
}

@(test)
token_scalar_readback :: proc(t: ^testing.T) {
	ascii: [128]u8
	for &b, i in ascii do b = u8(i)
	token_expect_array(t, "ASCII 00–7F", token_ascii_quoted, string(ascii[:]))
	for row in token_scalars {
		token_expect_array(t, row.label, row.quoted, row.decoded)
	}
}

@(test)
token_scalar_marshal :: proc(t: ^testing.T) {
	ascii: [128]u8
	for &b, i in ascii do b = u8(i)
	token_expect_marshal(t, "ASCII 00–7F", string(ascii[:]), token_ascii_quoted)
	for row in token_scalars {
		token_expect_marshal(t, row.label, row.input, row.quoted)
	}
}

@(private="file")
token_run_lengths :: [8]int{0, 1, 7, 8, 9, 15, 16, 17}

@(test)
token_plain_run_boundaries :: proc(t: ^testing.T) {
	plain :: "a,{}:[]/b12345678"
	#assert(len(plain) == 17)
	quoted: [2+len(plain)]u8
	plain_view := plain
	quoted[0] = '"'
	for padding in 0..<8 {
		for run in token_run_lengths {
			copy(quoted[1:1+run], plain_view[:run])
			quoted[1+run] = '"'
			token_expect_array(t, "plain stop at quote", string(quoted[:2+run]), plain_view[:run], padding)
		}
	}
}

@(test)
token_escape_run_boundaries :: proc(t: ^testing.T) {
	head :: "abcdefghijklmnopq"
	tail :: ",{}:[]/987654321z"
	escape :: `\"\/\u0041` + "\xc3\xa9"
	decoded_escape :: "\"/A\xc3\xa9"
	#assert(len(head) == 17 && len(tail) == 17)
	head_view := head
	tail_view := tail
	for padding in 0..<8 {
		for prefix_len in token_run_lengths {
			for tail_len in token_run_lengths {
				quoted: [2+len(head)+len(escape)+len(tail)]u8
				quoted[0] = '"'
				n := 1 + copy(quoted[1:], head_view[:prefix_len])
				n += copy(quoted[n:], escape)
				n += copy(quoted[n:], tail_view[:tail_len])
				quoted[n] = '"'

				decoded: [len(head)+len(decoded_escape)+len(tail)]u8
				m := copy(decoded[:], head_view[:prefix_len])
				m += copy(decoded[m:], decoded_escape)
				m += copy(decoded[m:], tail_view[:tail_len])
				token_expect_array(t, "adjacent escapes and plain tail",
					string(quoted[:n+1]), string(decoded[:m]), padding)
			}
		}
	}
}

@(test)
token_escape_and_key_readback :: proc(t: ^testing.T) {
	token_expect_array(t, "escaped CR", `"a\rb"`, "a\rb")
	token_expect_array(t, "escaped LF", `"a\nb"`, "a\nb")
	token_expect_array(t, "explicit escaped slash", `"\/"`, "/")
	token_expect_array(t, "escaped quote", `"\""`, "\"")
	token_expect_array(t, "literal surrogate spelling", `"\\ud800"`, `\ud800`)
	token_expect_array(t, "hex place values", `"\u0041"`, "A")
	token_expect_array(t, "surrogate pair", `"\uD800\uDC00"`, "\xf0\x90\x80\x80")
	token_expect_array(t, "surrogate pair before suffix", `"\uD800\uDC00tail"`, "\xf0\x90\x80\x80tail")
	token_expect_array(t, "copy suffix past escape", `"\u0041\nZ"`, "A\nZ")

	source :: `{"\u0069d":"A"}`
	tokenizer := json.make_tokenizer(source, .JSON, true)
	token_expect(t, &tokenizer, "escaped key", .Open_Brace, {0, 1, 1}, "{")
	token_expect_string(t, &tokenizer, "escaped key", 1, `"\u0069d"`, "id")
	token_expect(t, &tokenizer, "escaped key", .Colon, {10, 1, 11}, ":")
	token_expect_string(t, &tokenizer, "key's value", 11, `"A"`, "A")
	token_expect(t, &tokenizer, "escaped key", .Close_Brace, {14, 1, 15}, "}")
	token_expect(t, &tokenizer, "escaped key", .EOF, {15, 1, 16}, "", .EOF)
}

@(test)
token_lexical_surrogates :: proc(t: ^testing.T) {
	// Core checks four hex digits at tokenization. Its unquote substitutes
	// U+FFFD for lone units. Wire's surrogate preflight is a separate check.
	token_expect_array(t, "lone high surrogate", `"\ud800"`, "\xef\xbf\xbd")
	token_expect_array(t, "lone low surrogate", `"\udfff"`, "\xef\xbf\xbd")
	token_expect_array(t, "reversed units", `"\udc00\ud800"`, "\xef\xbf\xbd\xef\xbf\xbd")
	token_expect_array(t, "high followed by BMP", `"\ud800\u0041"`, "\xef\xbf\xbdA")
}

@(test)
token_malformed_strings :: proc(t: ^testing.T) {
	for row in ([?]struct {label, source, raw: string}{
		{"backslash CR", "\"a\\\rb\"", "\"a\\\rb\""},
		{"backslash CRLF", "\"a\\\r\nb\"", "\"a\\\r\nb\""},
		{"backslash LF", "\"a\\\nb\"", "\"a\\\nb\""},
		{"raw CR", "\"a\rb\"", "\"a\rb\""},
		{"raw LF", "\"a\nb\"", "\"a"},
		{"raw NUL", "\"a\x00b\"", "\"a\x00b\""},
		{"escaped apostrophe", `"\'"`, `"\'"`},
		{"short hex escape", `"\u041"`, `"\u041"`},
		{"nonhex escape", `"\u00x1"`, `"\u00x1"`},
		{"unfinished quote", `"abc`, `"abc`},
		{"escaped final quote without closer", `"abc\"`, `"abc\"`},
		{"raw invalid UTF-8", "\"\xff\"", "\"\xff\""},
		{"raw invalid UTF-8 after escape", "\"\\n\xff\"", "\"\\n\xff\""},
	}) {
		tokenizer := json.make_tokenizer(row.source, .JSON, true)
		token_expect(t, &tokenizer, row.label, .String, {0, 1, 1}, row.raw, .Invalid_String)
	}
}
