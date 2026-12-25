#+test
#+build darwin
package adapter

// Expected sizes and records are written by hand from the wire format. Nothing
// here asks Miko for an expected value.

import "core:testing"

// {"type":"user","message":{"role":"user","content":[ is 51 bytes,
// {"type":"text","text":" is 23, "} is 2 and ]}} with LF is 4.
@(private = "file")
FIXED :: 80

@(private = "file")
expect_size :: proc(t: ^testing.T, text: string, want: u64, loc := #caller_location) {
	size, ok := claude_frame_bytes(text)
	testing.expect(t, ok, loc = loc)
	testing.expect_value(t, size, want, loc = loc)
}

@(private = "file")
expect_over :: proc(t: ^testing.T, text: string, loc := #caller_location) {
	size, ok := claude_frame_bytes(text)
	testing.expect(t, !ok, loc = loc)
	testing.expect_value(t, size, u64(0), loc = loc)
}

@(test)
claude_frame_counts_each_escape_class :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		body: u64,
	}
	cases := [?]Case {
		{"", 0},
		{"a", 1},
		{"\"", 2},
		{"\\", 2},
		{"\n\r\t", 6},
		{"\x08\x0c", 4},
		{"\x01", 6},
		{"\x0b", 6},
		{"\x1f", 6},
		{" ", 1},
		{" \t\r\n ", 1 + 2 + 2 + 2 + 1},
		{"a\x00b", 1 + 6 + 1},
		{"\x7f", 1},
		{"é€", 5},
		{"😀", 4},
		{"\u2028\u2029", 6},
		{"a\"\n\x01é", 1 + 2 + 2 + 6 + 2},
	}
	for c in cases {
		expect_size(t, c.text, FIXED + c.body)
	}

	// Every ASCII byte on its own.
	one: [1]u8
	for b in 0 ..< 128 {
		one[0] = u8(b)
		want: u64
		switch b {
		case '"', '\\', 8, 9, 10, 12, 13:
			want = 2
		case 0 ..< 8, 11, 14 ..< 32:
			want = 6
		case:
			want = 1
		}
		expect_size(t, string(one[:]), FIXED + want)
	}

	// Measurement does not validate: malformed UTF-8 costs its raw bytes.
	lone := [?]u8{0x80}
	cut := [?]u8{'a', 0xc3}
	invalid := [?]u8{0xff, 0xfe}
	surrogate := [?]u8{0xed, 0xa0, 0x80}
	expect_size(t, string(lone[:]), FIXED + 1)
	expect_size(t, string(cut[:]), FIXED + 2)
	expect_size(t, string(invalid[:]), FIXED + 2)
	expect_size(t, string(surrogate[:]), FIXED + 3)
}

@(test)
claude_frame_refuses_a_record_above_the_driver_cap :: proc(t: ^testing.T) {
	CAP :: 8_388_608
	testing.expect_value(t, CLAUDE_FRAME_BYTES, CAP)

	buf, err := make([]u8, CAP - FIXED + 1)
	testing.expect(t, err == nil)
	defer delete(buf)

	// Plain text: one byte per input byte.
	for &b in buf {
		b = 'a'
	}
	expect_size(t, string(buf[:CAP - FIXED]), CAP)
	expect_over(t, string(buf))

	// Escaping alone crosses the cap while the raw text is far below it.
	// Each slice one byte longer than an exact fit ends in a plain 'a'.
	QUOTES :: (CAP - FIXED) / 2
	for &b in buf[:QUOTES] {
		b = '"'
	}
	expect_size(t, string(buf[:QUOTES]), CAP)
	expect_over(t, string(buf[:QUOTES + 1]))

	CONTROLS :: (CAP - FIXED) / 6
	for &b in buf {
		b = 'a'
	}
	for &b in buf[:CONTROLS] {
		b = 0x01
	}
	expect_size(t, string(buf[:CONTROLS]), CAP)
	expect_over(t, string(buf[:CONTROLS + 1]))
}

// Whole records as the pinned driver writes them, spelled out. The final LF is
// the one byte that these literals leave out.
@(test)
claude_frame_matches_the_pinned_driver_record :: proc(t: ^testing.T) {
	Case :: struct {
		text:   string,
		record: string,
	}
	cases := [?]Case {
		{"", `{"type":"user","message":{"role":"user","content":[{"type":"text","text":""}]}}`},
		{"hi", `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}`},
		{
			"a\"b\\c\nd\re\tf\x08g\x0ch",
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"a\"b\\c\nd\re\tf\bg\fh"}]}}`,
		},
		{
			"\x00\x1f",
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"\u0000\u001f"}]}}`,
		},
		{
			"é€\u2028\u2029",
			"{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"é€\u2028\u2029\"}]}}",
		},
	}
	for c in cases {
		expect_size(t, c.text, u64(len(c.record) + 1))
	}
}
