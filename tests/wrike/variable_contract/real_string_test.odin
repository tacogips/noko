package wrike_variable_contract

import "core:encoding/json"
import "core:mem"
import "core:testing"
import reader "../../../odin/connectors/wrike/reader"
import req "../../../odin/connectors/wrike/reader/request"
import spec "../../../odin/connectors/wrike/spec"

@(private)
expect_real_scalar :: proc(t: ^testing.T, label, input: string, value: any, literal: string, byte_count: int) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	// The marshal slice may omit builder capacity. The arena owns the allocation.
	encoded, err := json.marshal(value, {}, mem.dynamic_arena_allocator(&arena))
	if !testing.expectf(t, err == nil, "%s %q: marshal returned %v", label, input, err) do return
	testing.expectf(t, encoded != nil, "%s %q: marshal returned nil bytes", label, input)
	testing.expectf(t, len(encoded) == byte_count, "%s %q: got %d bytes, want %d",
		label, input, len(encoded), byte_count)
	testing.expectf(t, string(encoded) == literal, "%s %q: got %q, want %q",
		label, input, string(encoded), literal)
}

@(test)
real_string_ascii_literals :: proc(t: ^testing.T) {
	ascii: [128]u8
	for &b, i in ascii do b = u8(i)

	controls :: `\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000b\f\r\u000e\u000f` +
	            `\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f`
	printable :: ` !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_` + "`" + `abcdefghijklmnopqrstuvwxyz{|}~`
	all :: `"` + controls + printable + `\u007f"`
	expect_real_scalar(t, "ASCII 00–7F", string(ascii[:]), string(ascii[:]), all, 277)
	cursor_image(t, string(ascii[32:127]), printable, 152)

	expect_real_scalar(t, "empty string", "", "", `""`, 2)
	expect_real_scalar(t, "slash and HTML punctuation", `/<>&'`, `/<>&'`, `"/<>&'"`, 7)
	expect_real_scalar(t, "literal backslash-u", `\u2028`, `\u2028`, `"\\u2028"`, 9)
	expect_real_scalar(t, "actual U+2028", "\xe2\x80\xa8", "\xe2\x80\xa8", `"\u2028"`, 8)
}

@(test)
real_string_unicode_literals :: proc(t: ^testing.T) {
	for row in ([?]struct {label, input, quoted: string, count: int}{
		{"C1 endpoints", "\xc2\x80\xc2\x9f", `"\u0080\u009f"`, 14},
		{"U+00A0 and U+00AD", "\xc2\xa0\xc2\xad", `"\u00a0\u00ad"`, 14},
		{"U+00E9", "\xc3\xa9", "\"\xc3\xa9\"", 4},
		{"decomposed acute", "e\xcc\x81", `"e\u0301"`, 9},
		{"U+0300 and U+0345", "\xcc\x80\xcd\x85", "\"\\u0300\xcd\x85\"", 10},
		{"U+2028 and U+2029", "\xe2\x80\xa8\xe2\x80\xa9", `"\u2028\u2029"`, 14},
		{"U+FEFF", "\xef\xbb\xbf", `"\ufeff"`, 8},
		{"literal U+FFFD", "\xef\xbf\xbd", "\"\xef\xbf\xbd\"", 5},
		{"U+D7FF and U+E000", "\xed\x9f\xbf\xee\x80\x80", `"\ud7ff\ue000"`, 14},
		{"U+FFFF and U+10000", "\xef\xbf\xbf\xf0\x90\x80\x80", "\"\\uffff\xf0\x90\x80\x80\"", 12},
		{"U+1000C", "\xf0\x90\x80\x8c", `"\ud800\udc0c"`, 14},
		{"U+1F600", "\xf0\x9f\x98\x80", "\"\xf0\x9f\x98\x80\"", 6},
		{"U+10FFFF", "\xf4\x8f\xbf\xbf", `"\udbff\udfff"`, 14},
	}) {
		expect_real_scalar(t, row.label, row.input, row.input, row.quoted, row.count)
		cursor_image(t, row.input, row.quoted[1:len(row.quoted)-1], 55 + row.count - 2)
	}

	path :: "/\xc2\x80/\xf4\x8f\xbf\xbf"
	expect_saved_image(t, download_view(path, path),
		{op = .Attachments_Download, target = {.Attachment, "A"}, destination = path},
		`{"id":"A","destination":"/\u0080/\udbff\udfff"}`, 47)
}

@(test)
real_string_malformed_literals_and_guards :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	for row in ([?]struct {label, input, quoted: string, count: int}{
		{"stray continuations", "\x80\xbf", "\"\xef\xbf\xbd\xef\xbf\xbd\"", 8},
		{"two-byte overlong", "\xc0\xaf", "\"\xef\xbf\xbd\xef\xbf\xbd\"", 8},
		{"three-byte overlong", "\xe0\x9f\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", 11},
		{"four-byte overlong", "\xf0\x8f\x80\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", 14},
		{"encoded surrogate", "\xed\xa0\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", 11},
		{"truncated two-byte sequence", "\xc2", "\"\xef\xbf\xbd\"", 5},
		{"truncated three-byte sequence", "\xe2\x82", "\"\xef\xbf\xbd\xef\xbf\xbd\"", 8},
		{"truncated four-byte sequence", "\xf0\x9f\x98", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", 11},
		{"above U+10FFFF", "\xf4\x90\x80\x80", "\"\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\"", 14},
		{"invalid leads", "\xf5\xff", "\"\xef\xbf\xbd\xef\xbf\xbd\"", 8},
		{"resume at ASCII then valid UTF-8", "\xc2A\xc3\xa9", "\"\xef\xbf\xbdA\xc3\xa9\"", 8},
	}) {
		expect_real_scalar(t, row.label, row.input, row.input, row.quoted, row.count)
		expect_request_refusal(t, row.label, saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, row.input}))
		request := req.Request{op = .Tasks_List, target = {.Account, "X"}, cursor = row.input}
		testing.expectf(t, !req.valid(request), "%s: typed request accepted malformed cursor", row.label)
		document, variables, built := reader.direct(request, "", allocator)
		testing.expectf(t, !built && document == "" && variables == "",
			"%s: direct did not return an empty refusal for malformed cursor", row.label)

		// A matching sink and safe path shape isolate the UTF-8 guard.
		path_bytes: [5]u8
		path_bytes[0] = '/'
		n := copy(path_bytes[1:], row.input)
		if !testing.expect(t, n == len(row.input)) do continue
		path := string(path_bytes[:1+n])
		testing.expectf(t, !spec.safe_path(path), "%s: safe_path accepted malformed path", row.label)
		expect_request_refusal(t, row.label, download_view(path, path))
	}
}
