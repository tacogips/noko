#+test
package anydoc

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"

VECTORS :: #load("proofs/vectors.txt", string)

@(private = "file")
bytes_of :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

// Convert `input` into a fresh buffer of `cap` bytes with a generous budget.
@(private = "file")
conv :: proc(f: Format, input: string, cap: int) -> (out: string, r: Convert_Result) {
	buf := make([]u8, cap, context.temp_allocator)
	b: Budget
	r = convert_textual(f, transmute([]u8)input, buf, &b, DEFAULT_LIMITS)
	if r.failure != .None {return "", r}
	return string(buf[:r.length]), r
}

@(private = "file")
expect_conv :: proc(t: ^testing.T, f: Format, input, want: string, loc := #caller_location) {
	got, r := conv(f, input, 1 << 16)
	testing.expect_value(t, r.failure, Failure.None, loc)
	testing.expect_value(t, got, want, loc)
	testing.expect(t, !r.truncated, "unexpected truncation", loc = loc)
}

@(private = "file")
expect_fail :: proc(t: ^testing.T, f: Format, input: string, want: Failure, loc := #caller_location) {
	_, r := conv(f, input, 1 << 16)
	testing.expect_value(t, r.failure, want, loc)
}

@(test)
csv_vectors :: proc(t: ^testing.T) {
	expect_conv(t, .Csv, "name,value\nalpha,42\n", "| name | value |\n| --- | --- |\n| alpha | 42 |")
	expect_conv(t, .Csv, "a,b", "| a | b |\n| --- | --- |")
	expect_conv(t, .Csv, "", "")
	expect_conv(t, .Csv, "\xEF\xBB\xBF", "")
	expect_conv(t, .Csv, "a\n", "| a |\n| --- |")
	expect_conv(t, .Csv, "a,b,c\n1\n", "| a | b | c |\n| --- | --- | --- |\n| 1 |  |  |")
	expect_conv(t, .Csv, "a,\n", "| a |  |\n| --- | --- |")
	expect_conv(t, .Csv, "a\n\nb\n", "| a |\n| --- |\n|  |\n| b |")
	expect_conv(t, .Csv, "\"x|y\",\"p\\q\"\n", "| x\\|y | p\\\\q |\n| --- | --- |")
	expect_conv(t, .Csv, "\"a\nb\",c\n", "| a<br>b | c |\n| --- | --- |")
	expect_conv(t, .Csv, "\"say \"\"hi\"\"\",z", "| say \"hi\" | z |\n| --- | --- |")
	expect_conv(t, .Csv, "\"\",x\n", "|  | x |\n| --- | --- |")
	expect_conv(t, .Csv, "名前,値\n日本語,42\n", "| 名前 | 値 |\n| --- | --- |\n| 日本語 | 42 |")
	expect_conv(t, .Csv, "\xEF\xBB\xBFa,b\r\n1,2\r", "| a | b |\n| --- | --- |\n| 1 | 2 |")
	expect_conv(t, .Csv, "a,b\r1,2\r\n", "| a | b |\n| --- | --- |\n| 1 | 2 |")
	expect_conv(t, .Csv, "\"a\r\nb\"\n", "| a<br>b |\n| --- |")
}

@(test)
csv_malformed :: proc(t: ^testing.T) {
	expect_fail(t, .Csv, "a\"b\n", .Malformed)
	expect_fail(t, .Csv, "\"a\"b\n", .Malformed)
	expect_fail(t, .Csv, "\"abc", .Malformed)
	expect_fail(t, .Csv, "\"abc\"\"", .Malformed)
	expect_fail(t, .Csv, "a\x01\n", .Malformed)
	expect_fail(t, .Csv, "a\x00", .Malformed)
	expect_fail(t, .Csv, "a\x7f", .Malformed)
	expect_fail(t, .Csv, "a\xc2\x85", .Malformed)
	expect_fail(t, .Csv, "a\xff", .Malformed)
	expect_fail(t, .Csv, "a,\xe6\x97", .Malformed) // truncated multibyte
	expect_fail(t, .Csv, "\xC0\xAF", .Malformed) // overlong
	expect_fail(t, .Csv, "\xed\xa0\x80", .Malformed) // encoded surrogate
}

// The LF lent for a CR or CRLF belongs to its reader: a caller that writes to one
// reaches neither another reader nor a later line end or conversion.
@(test)
a_normalized_line_end_is_not_shared :: proc(t: ^testing.T) {
	for inputs in ([][2]string{{"\r\r", "\r\n"}, {"\r\n\r\n", "\r"}}) {
		first, second := reader_make(bytes_of(inputs[0])), reader_make(bytes_of(inputs[1]))
		_, mine, mine_ok, mine_end := reader_next(&first)
		_, other, other_ok, other_end := reader_next(&second)
		if !testing.expect(t, mine_ok && other_ok && !mine_end && !other_end && len(mine) == 1 && len(other) == 1) {continue}
		kept := mine[0]
		defer mine[0] = kept
		mine[0] = 'X'
		testing.expect_value(t, string(other), "\n")
		expect_conv(t, .Text, "a\r\nb\rc\nd", "a\nb\nc\nd")
		expect_conv(t, .Csv, "\"x\r\ny\",z\r", "| x<br>y | z |\n| --- | --- |")
		cut, r := conv(.Text, "a\r\nb\r", 2)
		testing.expect_value(t, cut, "a\n")
		testing.expect(t, r.truncated)
		c, again, ok, end := reader_next(&first)
		testing.expect(t, c == '\n' && ok && !end)
		testing.expect_value(t, string(again), "\n")
	}
}

@(test)
text_vectors :: proc(t: ^testing.T) {
	expect_conv(t, .Text, "line1\r\nline2\rline3\n", "line1\nline2\nline3\n")
	expect_conv(t, .Markdown, "\xEF\xBB\xBF# 日本語\n\n- a\t|b\n", "# 日本語\n\n- a\t|b\n")
	expect_conv(t, .Text, "no final newline", "no final newline")
	expect_conv(t, .Text, "", "")
	expect_conv(t, .Text, "  keep  spaces  ", "  keep  spaces  ")
	expect_fail(t, .Text, "a\x1b[0m", .Malformed)
	expect_fail(t, .Text, "a\x0c", .Malformed)
	expect_fail(t, .Markdown, "\xf0\x9f\x98", .Malformed)
	expect_fail(t, .Text, "ok\xE6\x97", .Malformed)
}

@(test)
truncation_is_scalar_exact :: proc(t: ^testing.T) {
	got, r := conv(.Text, "aéz", 2)
	testing.expect_value(t, got, "a")
	testing.expect(t, r.truncated)
	got, r = conv(.Text, "aéz", 3)
	testing.expect_value(t, got, "aé")
	testing.expect(t, r.truncated)
	got, r = conv(.Text, "aé", 3)
	testing.expect_value(t, got, "aé")
	testing.expect(t, !r.truncated)
	// A later smaller scalar never resumes after one misses.
	got, r = conv(.Text, "a€x", 3)
	testing.expect_value(t, got, "a")
	testing.expect(t, r.truncated)
	// Emoji cut at every byte count publishes nothing until the whole scalar fits.
	for cap in 0 ..< 4 {
		got, r = conv(.Text, "😀", cap)
		testing.expect_value(t, got, "")
		testing.expect(t, r.truncated)
	}
	got, r = conv(.Text, "😀", 4)
	testing.expect_value(t, got, "😀")
	testing.expect(t, !r.truncated)
	// Malformed tail after a full prefix is still rejected.
	_, r = conv(.Text, "abc\xe6\x97", 2)
	testing.expect_value(t, r.failure, Failure.Malformed)
	// Charged bytes cover what was written even when conversion fails later.
	_, r = conv(.Csv, "a,b\n\"x", 1 << 10)
	testing.expect_value(t, r.failure, Failure.Malformed)
	testing.expect_value(t, r.charged, 0) // pass one failed before any rendering
}

@(test)
csv_truncation_and_sparse_width :: proc(t: ^testing.T) {
	got, r := conv(.Csv, "name,value\nalpha,42\n", 16)
	testing.expect(t, r.truncated)
	testing.expect_value(t, got, "| name | value |")
	// Wide sparse record: one million commas must not render a million cells.
	wide := strings.repeat(",", 1_000_000, context.temp_allocator)
	buf := make([]u8, 64, context.temp_allocator)
	b: Budget
	r = convert_textual(.Csv, transmute([]u8)wide, buf, &b, DEFAULT_LIMITS)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect(t, r.truncated)
	testing.expect(t, r.length <= 64)
	testing.expect(t, b.work <= 2 * 1_000_000 + 64)
	// A malformed quote after the truncation point is found by pass one.
	_, r = conv(.Csv, fmt.tprintf("%s\n\"x", strings.repeat("a,", 1000, context.temp_allocator)), 8)
	testing.expect_value(t, r.failure, Failure.Malformed)
}

@(test)
work_budget_is_enforced :: proc(t: ^testing.T) {
	buf := make([]u8, 64, context.temp_allocator)
	l := DEFAULT_LIMITS
	l.work = 9
	b: Budget
	r := convert_textual(.Text, bytes_of("0123456789"), buf, &b, l)
	testing.expect_value(t, r.failure, Failure.Limit)
	testing.expect_value(t, b.work, u64(0))
	l.work = 10
	r = convert_textual(.Text, bytes_of("0123456789"), buf, &b, l)
	testing.expect_value(t, r.failure, Failure.None)
	testing.expect_value(t, b.work, u64(10))
	r = convert_textual(.Text, bytes_of("x"), buf, &b, l)
	testing.expect_value(t, r.failure, Failure.Limit)
}

@(test)
rtf_vectors :: proc(t: ^testing.T) {
	sample := "{\\rtf1\\ansi{\\fonttbl{\\f0 Arial;}}{\\colortbl;\\red255\\green0\\blue0;}{\\stylesheet{\\s0 hidden;}}{\\info{\\title Secret}}{\\*\\generator Hidden;}Caf\\'e9 and \\u9731? \\uc2\\u233?? end\\par Second line}"
	expect_conv(t, .Rtf, sample, "Café and ☃ é end\nSecond line")
	expect_conv(t, .Rtf, "{\\rtf1 Hello}", "Hello")
	expect_conv(t, .Rtf, "{\\rtf1\\u-10179?\\u-8704? x}", "😀 x")
	expect_conv(t, .Rtf, "{\\rtf1 \\par  Hi  \\par }", "Hi")
	expect_conv(t, .Rtf, "{\\rtf1 caf\\'e9 \\'80}", "café €")
	expect_conv(t, .Rtf, "{\\rtf1\\uc0\\u233}", "é")
	expect_conv(t, .Rtf, "{\\rtf1 a\\{b\\}c\\\\d}", "a{b}c\\d")
	expect_conv(t, .Rtf, "{\\rtf1 a\r\nb\\tab c}\r\n", "ab\tc")
	expect_conv(t, .Rtf, "{\\rtf1\\u26085?\\u26412?\\u-30050?}", "日本語")
	expect_conv(t, .Rtf, "{\\rtf1{\\*\\ignored hidden}shown}", "shown")
	expect_conv(t, .Rtf, "{\\rtf1 {\\pict deadbeef}x}", "x")
	expect_conv(t, .Rtf, "{\\rtf1\\ansicpg1252 x}", "x")
}

@(test)
rtf_malformed :: proc(t: ^testing.T) {
	bad := [?]string {
		"{\\rtf1 abc", // unclosed
		"{\\rtf1 a}}", // extra close
		"{\\rtf1 a} trailing",
		"{\\rtf1\\bin5 abcde}",
		"{\\rtf1\\u55357? x}", // unpaired high
		"{\\rtf1\\u-8704? x}", // lone low
		"{\\rtf1\\u-10179?\\u65 x}", // high then non-low
		"{\\rtf1\\u32768? x}", // out of i16
		"{\\rtf1\\u99999999999 x}", // overflow
		"{\\rtf1\\'zz}",
		"{\\rtf1\\'4}",
		"{\\rtf1\\'81}", // undefined cp1252
		"{\\rtf1\\u233}", // incomplete fallback
		"{\\rtf1\\mac x}",
		"{\\rtf1\\ansicpg932 x}",
		"{\\rtf Hello}", // not rtf1
		"{\\rtf12 x}",
		"plain text",
		"{\\rtf1 a\\",
		"{\\rtf1\\u1? \\u0 x}", // control scalar U+0000
		"{\\rtf1\\uc256 x}",
		"{\\rtf1 \x01}",
	}
	for s in bad {expect_fail(t, .Rtf, s, .Malformed)}
	// Depth: 128 groups open, a 129th is refused.
	ok := strings.concatenate({"{\\rtf1", strings.repeat("{", 127, context.temp_allocator), "x", strings.repeat("}", 128, context.temp_allocator)}, context.temp_allocator)
	expect_conv(t, .Rtf, ok, "x")
	deep := strings.concatenate({"{\\rtf1", strings.repeat("{", 128, context.temp_allocator), "x", strings.repeat("}", 129, context.temp_allocator)}, context.temp_allocator)
	expect_fail(t, .Rtf, deep, .Malformed)
	// Unsupported kinds never become plaintext.
	expect_fail(t, .Pdf, "%PDF-1.7", .Unsupported)
	expect_fail(t, .Unknown, "hello", .Unsupported)
}

@(test)
rtf_truncation_validates_tail :: proc(t: ^testing.T) {
	got, r := conv(.Rtf, "{\\rtf1 abcdef}", 3)
	testing.expect_value(t, got, "abc")
	testing.expect(t, r.truncated)
	_, r = conv(.Rtf, "{\\rtf1 abcdef\\'zz}", 3)
	testing.expect_value(t, r.failure, Failure.Malformed)
	// Trailing whitespace that fills the sink is trimmed and is not a truncation.
	got, r = conv(.Rtf, "{\\rtf1 ab      }", 4)
	testing.expect_value(t, got, "ab")
	testing.expect(t, !r.truncated)
}

@(test)
pdf_page_text :: proc(t: ^testing.T) {
	buf: [64]u8
	s := Sink {
		buf    = buf[:],
		active = true,
	}
	p1 := [?]u16{'H', 'i', '\r', '\n'}
	p2 := [?]u16{'Y', 'o', ' ', 0xD83D, 0xDE00, ' '}
	testing.expect_value(t, pdf_append_page(&s, p1[:], true), Failure.None)
	testing.expect_value(t, pdf_append_page(&s, p2[:], false), Failure.None)
	testing.expect_value(t, string(buf[:s.len]), "Hi\nYo 😀")
	bad := [?]u16{'a', 0xD83D}
	testing.expect_value(t, pdf_append_page(&s, bad[:], false), Failure.Malformed)
	lone := [?]u16{0xDE00}
	testing.expect_value(t, pdf_append_page(&s, lone[:], true), Failure.Malformed)
	ctl := [?]u16{'a', 0x0085}
	testing.expect_value(t, pdf_append_page(&s, ctl[:], true), Failure.Malformed)
}

@(test)
pdf_page_capacity_after_trim :: proc(t: ^testing.T) {
 buf: [3]u8
 s := Sink{buf = buf[:], active = true}
 a := [?]u16{'a', ' ', ' ', ' '}
 b := [?]u16{'b'}
 testing.expect_value(t, pdf_append_page(&s, a[:], true), Failure.None)
 testing.expect_value(t, s.len, 1)
 testing.expect_value(t, s.high, 3)
 testing.expect_value(t, pdf_append_page(&s, b[:], false), Failure.None)
 testing.expect_value(t, string(buf[:s.len]), "a\nb")
 testing.expect_value(t, s.high, 3)
 testing.expect(t, !s.omitted)
 one: [1]u8
 x := Sink{buf = one[:], active = true}
 testing.expect_value(t, pdf_append_page(&x, a[:1], true), Failure.None)
 testing.expect_value(t, pdf_append_page(&x, nil, false), Failure.None)
 testing.expect(t, x.omitted)
 y := Sink{buf = buf[:], active = true}
 euro := [?]u16{'a', 0x20ac}
 testing.expect_value(t, pdf_append_page(&y, euro[:], true), Failure.None)
 testing.expect_value(t, pdf_append_page(&y, b[:], false), Failure.None)
 testing.expect_value(t, string(buf[:y.len]), "a")
 testing.expect(t, y.omitted)
}

@(test)
detect_vectors :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		head: string,
		want: Format,
		fail: Failure,
	}
	cases := [?]Case {
		{"a.csv", "a,b", .Csv, .None},
		{"A.CSV", "a,b", .Csv, .None},
		{"a.txt", "x", .Text, .None},
		{"a.md", "x", .Markdown, .None},
		{"a.MarkDown", "x", .Markdown, .None},
		{"a.rtf", "x", .Rtf, .None},
		{"a.pdf", "x", .Pdf, .None},
		{"a.txt", "%PDF-1.7", .Pdf, .None}, // magic wins over suffix
		{"a.csv", "{\\rtf1", .Rtf, .None},
		{"a.csv", "PK\x03\x04", .Unknown, .Unsupported}, // ZIP
		{"a.docx", "PK\x03\x04", .Unknown, .Unsupported},
		{"a.txt", "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1", .Unknown, .Unsupported}, // OLE
		{"a.xlsx", "x", .Unknown, .Unsupported},
		{"a.epub", "x", .Unknown, .Unsupported},
		{"a.doc", "x", .Unknown, .Unsupported},
		{"noext", "hello", .Unknown, .Unsupported}, // no plaintext fallback
		{"trailing.", "hello", .Unknown, .Unsupported},
		{"a.csv.bak", "hello", .Unknown, .Unsupported},
		{".csv", "hello", .Csv, .None},
	}
	for c in cases {
		f, fail := detect(c.name, transmute([]u8)c.head)
		testing.expect_value(t, f, c.want)
		testing.expect_value(t, fail, c.fail)
	}
	testing.expect(t, !magic_matches(.Pdf, bytes_of("hello")))
	testing.expect(t, !magic_matches(.Rtf, bytes_of("{\\rtf Hello}")))
	testing.expect(t, magic_matches(.Rtf, bytes_of("{\\rtf1}")))
}

@(test)
admit_batches :: proc(t: ^testing.T) {
	good := [?]string{"a.csv", "日本語.txt", "x y.md"}
	mk :: proc(list: []string) -> Request {
		return Request{operation = .Convert, policy = .Stop, limits = DEFAULT_LIMITS, names = list}
	}
	r := mk(good[:])
	testing.expect_value(t, admit(&r, true), Reject.None)
	testing.expect_value(t, admit(&r, false), Reject.No_Grant)
	testing.expect_value(t, admit(nil, true), Reject.No_Grant)
	r.operation = Operation(9)
	testing.expect_value(t, admit(&r, true), Reject.Bad_Operation)
	r = mk(good[:])
	r.policy = Policy(7)
	testing.expect_value(t, admit(&r, true), Reject.Bad_Policy)
	r = mk(good[:])
	for bit in Override {
		r.overrides = {bit}
		testing.expect_value(t, admit(&r, true), Reject.Override)
	}
	r.overrides = transmute(Overrides)u8(0x80) // unknown tag
	testing.expect_value(t, admit(&r, true), Reject.Override)
	r = mk(good[:])
	// Limits: every field must be positive and at most its ceiling (inclusive).
	mutate :: proc(req: ^Request, field: int, value: u64) {
		lim := &req.limits
		switch field {
		case 0:
			lim.documents = value
		case 1:
			lim.input_bytes = value
		case 2:
			lim.markdown_bytes = value
		case 3:
			lim.batch_input_bytes = value
		case 4:
			lim.batch_output_bytes = value
		case 5:
			lim.work = value
		case 6:
			lim.reads = value
		}
	}
	ceil := CEILING_LIMITS
	ceilings := [7]u64{ceil.documents, ceil.input_bytes, ceil.markdown_bytes, ceil.batch_input_bytes, ceil.batch_output_bytes, ceil.work, ceil.reads}
	for field in 0 ..< 7 {
		r = mk(good[:])
		mutate(&r, field, 0)
		testing.expect_value(t, admit(&r, true), Reject.Bad_Limits)
		mutate(&r, field, ceilings[field] + 1)
		testing.expect_value(t, admit(&r, true), Reject.Bad_Limits)
		mutate(&r, field, max(u64))
		testing.expect_value(t, admit(&r, true), Reject.Bad_Limits)
		mutate(&r, field, ceilings[field])
		testing.expect_value(t, admit(&r, true), Reject.None)
	}
	// Count.
	r = mk(nil)
	testing.expect_value(t, admit(&r, true), Reject.Bad_Count)
	r = mk(good[:])
	r.limits.documents = 2
	testing.expect_value(t, admit(&r, true), Reject.Bad_Count)
	// Names: any invalid or repeated entry rejects the whole batch, even the last.
	bad_names := [?]string{"", ".", "..", "a/b", "/abs", "a:b", "a\x00b", "a\nb", "a\x7fb", "\xff", "a\xc2\x85", strings.repeat("x", 256, context.temp_allocator)}
	for bad in bad_names {
		pair := [?]string{"fine.csv", bad}
		r = mk(pair[:])
		testing.expect_value(t, admit(&r, true), Reject.Bad_Name)
	}
	long := [?]string{strings.repeat("x", 255, context.temp_allocator)}
	r = mk(long[:])
	testing.expect_value(t, admit(&r, true), Reject.None)
	dup := [?]string{"a.csv", "b.csv", "a.csv"}
	r = mk(dup[:])
	testing.expect_value(t, admit(&r, true), Reject.Duplicate_Name)
}

@(private = "file")
Vector_Kind :: enum {
	Charge,
	Read,
	Epub_Open,
	Epub_Import,
}

// The input columns of one row of VECTORS; no two rows share them.
@(private = "file")
Vector_Input :: struct {
	kind: Vector_Kind,
	n:    [9]u64, // the unsigned inputs in column order
	size: i64, // of a read row
}

@(private = "file")
Vector :: struct {
	input:    Vector_Input,
	f:        []string, // every column, in the temporary allocator
	accepted: bool, // of a charge row
	want:     u64, // the used units after a charge, or a price
}

// A decimal without a leading zero, or an `0o` octal number, at most `limit`.
@(private = "file")
vector_number :: proc(s: string, limit: u64 = max(u64)) -> (u64, bool) {
	digits := s
	top := u8('9')
	if strings.has_prefix(s, "0o") {
		digits, top = s[2:], '7'
	} else if len(s) > 1 && s[0] == '0' {
		return 0, false
	}
	if digits == "" {return 0, false}
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > top {return 0, false}
	}
	value, ok := strconv.parse_u64_maybe_prefixed(s)
	if !ok || value > limit {return 0, false}
	return value, true
}

// The size of a read row: a decimal that may be negative.
@(private = "file")
vector_size :: proc(s: string) -> (i64, bool) {
	digits := strings.trim_prefix(s, "-")
	if _, ok := vector_number(digits); !ok || strings.has_prefix(digits, "0o") {return 0, false}
	return strconv.parse_i64_maybe_prefixed(s)
}

// One row with its field count, Booleans, digits and widths checked before any
// column is indexed or narrowed.
@(private = "file")
parse_vector :: proc(row: string) -> (Vector, bool) {
	f := strings.fields(row, context.temp_allocator)
	if len(f) == 0 {return {}, false}
	v := Vector{f = f}
	inputs := 0 // the number of numeric input columns
	answer := 0 // the column of the numeric answer, 0 for none
	switch f[0] {
	case "charge":
		if len(f) != 6 || (f[4] != "true" && f[4] != "false") {return {}, false}
		v.input.kind, inputs, answer = .Charge, 3, 5
		v.accepted = f[4] == "true"
	case "read":
		if len(f) != 12 {return {}, false}
		v.input.kind, inputs = .Read, 9
		size, ok := vector_size(f[7])
		if !ok {return {}, false}
		v.input.size = size
	case "epub_open":
		if len(f) != 3 {return {}, false}
		v.input.kind, inputs, answer = .Epub_Open, 1, 2
	case "epub_import":
		if len(f) != 4 {return {}, false}
		v.input.kind, inputs, answer = .Epub_Import, 2, 3
	case:
		return {}, false
	}
	read := v.input.kind == .Read
	for i in 0 ..< inputs {
		// A read row has its size in column 7; its mode and user ids are 32 bits wide.
		column := read && i >= 6 ? i + 2 : i + 1
		limit := read && i < 3 ? u64(max(u32)) : max(u64)
		number, ok := vector_number(f[column], limit)
		if !ok {return {}, false}
		v.input.n[i] = number
	}
	if answer > 0 {
		number, ok := vector_number(f[answer])
		if !ok {return {}, false}
		v.want = number
	}
	return v, true
}

// Whether `text` holds 12 charge, 23 read, 8 epub_open and 6 epub_import rows,
// all of which parse and no two of which have the same inputs.
@(private = "file")
vector_inventory :: proc(text: string) -> bool {
	seen: [12 + 23 + 8 + 6]Vector_Input
	count := 0
	rows: [Vector_Kind]int
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		row := strings.trim_space(line)
		if row == "" || row[0] == '#' {continue}
		v, ok := parse_vector(row)
		if !ok || count == len(seen) || slice.contains(seen[:count], v.input) {return false}
		seen[count] = v.input
		count += 1
		rows[v.input.kind] += 1
	}
	return rows == [Vector_Kind]int{.Charge = 12, .Read = 23, .Epub_Open = 8, .Epub_Import = 6}
}

@(test)
boundary_vectors :: proc(t: ^testing.T) {
	testing.expect(t, vector_inventory(VECTORS), "not the expected rows")
	rest := VECTORS
	for line in strings.split_lines_iterator(&rest) {
		text := strings.trim_space(line)
		if len(text) == 0 || text[0] == '#' {continue}
		v, parsed := parse_vector(text)
		if !parsed {
			testing.expectf(t, false, "vector %q does not parse", text)
			continue
		}
		f, n := v.f, v.input.n
		switch v.input.kind {
		case .Charge:
			used := n[1]
			got := charge(&used, n[0], n[2])
			testing.expectf(t, got == v.accepted && used == v.want, "vector %q", text)
		case .Read:
			facts := File_Facts {
				mode       = u32(n[0]),
				uid        = u32(n[1]),
				euid       = u32(n[2]),
				links      = n[3],
				device     = n[4],
				dir_device = n[5],
				size       = v.input.size,
			}
			l := DEFAULT_LIMITS
			l.input_bytes = n[6]
			l.batch_input_bytes = n[7]
			got := admit_read(facts, l, Budget{input = n[8]})
			testing.expectf(t, fmt.tprint(got) == f[11], "vector %q got %v", text, got)
		case .Epub_Open:
			testing.expectf(t, epub_open_price(n[0]) == v.want, "vector %q got %d", text, epub_open_price(n[0]))
		case .Epub_Import:
			testing.expectf(t, epub_import_price(n[0], n[1]) == v.want, "vector %q got %d", text, epub_import_price(n[0], n[1]))
		}
	}
}

@(test)
vector_readers_are_strict :: proc(t: ^testing.T) {
	refused := [?]string {
		"charge 10 0 11 typo 0",
		"charge 10 0 11 false",
		"charge 10 0 11 false 0 0",
		"charge 1_0 0 11 false 0",
		"charge +10 0 11 false 0",
		"charge 010 0 11 false 0",
		"charge 0x10 0 11 false 0",
		"charge 10 0 18446744073709551616 false 0",
		"read 0o100600 501 501 1 7 7 100 1000 5000 0 Ok extra",
		"read 0o100600 501 501 1 7 7 100 1000 5000 0",
		"read 0o40000100600 501 501 1 7 7 100 1000 5000 0 Ok",
		"read 0o100600 4294967296 501 1 7 7 100 1000 5000 0 Ok",
		"read 0o100608 501 501 1 7 7 100 1000 5000 0 Ok",
		"read 0o100600 501 501 1 7 7 9223372036854775808 1000 5000 0 Ok",
		"read 0o100600 501 501 1 7 7 --1 1000 5000 0 Ok",
		"epub_open 1 36 1",
		"epub_import 0 1",
		"other 1 2",
	}
	for row in refused {
		_, ok := parse_vector(row)
		testing.expectf(t, !ok, "accepted %q", row)
	}
	accepted := [?]string {
		"charge 18446744073709551615 1 18446744073709551615 false 1",
		"read 0o37777777777 4294967295 501 1 7 7 -1 1000 5000 0 Bad_Size",
	}
	for row in accepted {
		_, ok := parse_vector(row)
		testing.expectf(t, ok, "refused %q", row)
	}

	lines := strings.split_lines(VECTORS, context.temp_allocator)
	slice.reverse(lines)
	reordered := strings.join(lines, "\n", context.temp_allocator)
	testing.expect(t, vector_inventory(reordered), "reordered rows refused")
	unpriced := strings.builder_make(context.temp_allocator)
	for line in lines {
		if strings.has_prefix(line, "epub_") {continue}
		strings.write_string(&unpriced, line)
		strings.write_byte(&unpriced, '\n')
	}
	testing.expect(t, !vector_inventory(strings.to_string(unpriced)), "rows without EPUB prices accepted")
	repeated, changed := strings.replace(
		VECTORS,
		"epub_open 1572864 56623104",
		"epub_open 1500000 54000000",
		1,
		context.temp_allocator,
	)
	testing.expect(t, changed && !vector_inventory(repeated), "a repeated row accepted for another")
	longer := strings.concatenate({VECTORS, "\nepub_open 2 72\n"}, context.temp_allocator)
	testing.expect(t, !vector_inventory(longer), "an extra row accepted")
}

@(test)
directory_admission :: proc(t: ^testing.T) {
	testing.expect(t, dir_ok({mode = 0o040700, uid = 5, euid = 5}))
	testing.expect(t, !dir_ok({mode = 0o040750, uid = 5, euid = 5}))
	testing.expect(t, !dir_ok({mode = 0o040705, uid = 5, euid = 5}))
	testing.expect(t, !dir_ok({mode = 0o040500, uid = 5, euid = 5}))
	testing.expect(t, !dir_ok({mode = 0o100600, uid = 5, euid = 5}))
	testing.expect(t, !dir_ok({mode = 0o040700, uid = 6, euid = 5}))
	testing.expect(t, !dir_ok({mode = 0o120700, uid = 5, euid = 5}))
}

@(test)
output_allowance_uses_the_smaller_cap :: proc(t: ^testing.T) {
	l := DEFAULT_LIMITS
	l.markdown_bytes = 100
	l.batch_output_bytes = 250
	b: Budget
	testing.expect_value(t, output_allowance(l, b), u64(100))
	b.output = 200
	testing.expect_value(t, output_allowance(l, b), u64(50))
	b.output = 250
	testing.expect_value(t, output_allowance(l, b), u64(0))
	b.output = 9999 // beyond the cap never underflows
	testing.expect_value(t, output_allowance(l, b), u64(0))
	testing.expect_value(t, arena_bytes(l, 2), u64(200))
	testing.expect_value(t, arena_bytes(l, 5), u64(250))
}

@(test)
advance_policies :: proc(t: ^testing.T) {
	poll :: Event{kind = .Poll}
	// Pre-cancel: nothing starts.
	s, e := advance(state_init(.Continue, 3), Event{kind = .Poll, cancel = true})
	testing.expect_value(t, s.phase, Phase.Cancelled)
	testing.expect_value(t, s.completed, u32(0))
	testing.expect_value(t, e, Effect.Finished)
	// Continue goes past a failure.
	s, e = advance(state_init(.Continue, 2), poll)
	testing.expect_value(t, e, Effect.Start_Item)
	s, e = advance(s, Event{kind = .Commit_Failed})
	testing.expect_value(t, s.phase, Phase.Idle)
	testing.expect_value(t, e, Effect.Committed)
	s, _ = advance(s, poll)
	s, e = advance(s, Event{kind = .Commit_Ok})
	testing.expect_value(t, s.phase, Phase.Done)
	testing.expect_value(t, s.failed, u32(1))
	testing.expect_value(t, s.succeeded, u32(1))
	testing.expect_value(t, e, Effect.Finished)
	// Stop commits the first error and ends.
	s, _ = advance(state_init(.Stop, 3), poll)
	s, e = advance(s, Event{kind = .Commit_Failed})
	testing.expect_value(t, s.phase, Phase.Stopped)
	testing.expect_value(t, s.completed, u32(1))
	// Terminal states absorb everything.
	before := s
	for kind in Event_Kind {
		for c in 0 ..< 2 {
			s, e = advance(before, Event{kind = kind, cancel = c == 1})
			testing.expect(t, s == before && e == .None)
		}
	}
	// Completion beats a later cancel; cancel between items stops the suffix.
	s, _ = advance(state_init(.Continue, 1), poll)
	s, _ = advance(s, Event{kind = .Commit_Ok})
	s, _ = advance(s, Event{kind = .Poll, cancel = true})
	testing.expect_value(t, s.phase, Phase.Done)
	s, _ = advance(state_init(.Continue, 2), poll)
	s, _ = advance(s, Event{kind = .Commit_Ok})
	s, e = advance(s, Event{kind = .Poll, cancel = true})
	testing.expect_value(t, s.phase, Phase.Cancelled)
	testing.expect_value(t, s.completed, u32(1))
	// Commit without a started item and a poll while busy are ignored.
	s = state_init(.Continue, 2)
	s, e = advance(s, Event{kind = .Commit_Ok})
	testing.expect_value(t, e, Effect.None)
	testing.expect_value(t, s.completed, u32(0))
	s, _ = advance(s, poll)
	s, e = advance(s, Event{kind = .Poll, cancel = true})
	testing.expect_value(t, e, Effect.None)
	testing.expect_value(t, s.phase, Phase.Busy)
	// An empty batch is immediately complete.
	s, e = advance(state_init(.Stop, 0), poll)
	testing.expect_value(t, s.phase, Phase.Done)
	// Completion beats cancel even when nothing was ever admitted.
	s, e = advance(state_init(.Continue, 0), Event{kind = .Poll, cancel = true})
	testing.expect_value(t, s.phase, Phase.Done)
	testing.expect_value(t, e, Effect.Finished)
}

@(test)
batch_ownership :: proc(t: ^testing.T) {
	b, ok := batch_make(3, 128, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(b.items), 3)
	testing.expect_value(t, len(b.arena), 128)
	b.items[0].markdown = b.arena[0:4]
	b.completed = 1
	testing.expect_value(t, len(batch_results(b)), 1)
	batch_release(&b)
	testing.expect(t, b.items == nil && b.arena == nil)
	batch_release(&b) // repeated release is harmless
	z, ok2 := batch_make(-1, 0, context.allocator)
	testing.expect(t, !ok2)
	batch_release(&z)
}
