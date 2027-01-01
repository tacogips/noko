package wrike_variable_contract

import "core:testing"
import plan "../../../odin/flowplan"

@(test)
saved_page_size_spelling :: proc(t: ^testing.T) {
	// Explicit base 10 in the pinned parse_u64_of_base permits a leading plus
	// and skips underscores anywhere, but requires a digit and full consumption.
	for row in ([?]struct {spelling: string, number: int, literal: string, byte_count: int}{
		{"0001", 1, `{"scope":{"accountId":"X"},"page":{"pageSize":1}}`, 49},
		{"+001", 1, `{"scope":{"accountId":"X"},"page":{"pageSize":1}}`, 49},
		{"_1__", 1, `{"scope":{"accountId":"X"},"page":{"pageSize":1}}`, 49},
		{"+_1_0_0_0_", 1000, `{"scope":{"accountId":"X"},"page":{"pageSize":1000}}`, 52},
	}) {
		expect_saved_image(t, saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, row.spelling}),
			{op = .Tasks_List, target = {.Account, "X"}, page_size = row.number}, row.literal, row.byte_count)
	}
	for bad in ([?]string{
		"0", "1001", "-1", "+", "_", "+_", "_+1", " 1", "1 ", "1x", "0x1", "1.0",
		"١", "1\x00", "18446744073709551615", "18446744073709551617",
	}) {
		expect_request_refusal(t, bad, saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, bad}))
	}
}

@(test)
saved_cursor_escape_spelling :: proc(t: ^testing.T) {
	for row in ([?]struct {cursor, literal: string, byte_count: int}{
		{`a\n\u2028`, `{"scope":{"accountId":"X"},"page":{"nextPageToken":"a\\n\\u2028"}}`, 66},
		{`/<>&'`, `{"scope":{"accountId":"X"},"page":{"nextPageToken":"/<>&'"}}`, 60},
		{"é😀�", `{"scope":{"accountId":"X"},"page":{"nextPageToken":"é😀�"}}`, 64},
		{"e\xcc\x80\xe2\x80\xa8\xe2\x80\xa9", `{"scope":{"accountId":"X"},"page":{"nextPageToken":"e\u0300\u2028\u2029"}}`, 74},
		{"\xf3\xb0\x80\x80", `{"scope":{"accountId":"X"},"page":{"nextPageToken":"\udb80\udc00"}}`, 67},
	}) {
		expect_saved_image(t, saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, row.cursor}),
			{op = .Tasks_List, target = {.Account, "X"}, cursor = row.cursor}, row.literal, row.byte_count)
	}
}

cursor_image :: proc(t: ^testing.T, cursor, encoded_literal: string, byte_count: int, sweep := false) {
	prefix :: `{"scope":{"accountId":"X"},"page":{"nextPageToken":"`
	suffix :: `"}}`
	#assert(len(prefix) == 52 && len(suffix) == 3)
	// The boundary fixture has at most 4096 quotes, each encoded as two bytes.
	expected: [len(prefix) + 2*4096 + len(suffix)]u8
	prefix_bytes := copy(expected[:], prefix)
	if !testing.expect(t, prefix_bytes == len(prefix), "incomplete cursor prefix") do return
	payload_bytes := copy(expected[prefix_bytes:], encoded_literal)
	if !testing.expect(t, payload_bytes == len(encoded_literal), "incomplete encoded cursor") do return
	payload_end := prefix_bytes + payload_bytes
	suffix_bytes := copy(expected[payload_end:], suffix)
	if !testing.expect(t, suffix_bytes == len(suffix), "incomplete cursor suffix") do return
	literal := string(expected[:payload_end+suffix_bytes])
	request, fields, ok := saved_request(t, saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, cursor}),
		{op = .Tasks_List, target = {.Account, "X"}, cursor = cursor})
	if !ok do return
	expect_image(t, request, fields, literal, byte_count)
	if sweep do testing.expect(t, sweep_direct(t, request, fields, literal) > 0)
}

@(test)
saved_cursor_byte_guards :: proc(t: ^testing.T) {
	quotes: [4097]u8
	for &b in quotes do b = '"'
	escaped_quotes: [8192]u8
	for i in 0..<4096 {
		escaped_quotes[2*i], escaped_quotes[2*i+1] = '\\', '"'
	}
	cursor_image(t, string(quotes[:4095]), string(escaped_quotes[:8190]), 8245)
	cursor_image(t, string(quotes[:4096]), string(escaped_quotes[:]), 8247, sweep = true)
	expect_selection_refusal(t, "4097-byte cursor", saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(quotes[:])}))

	multibyte: [4097]u8
	for &b in multibyte do b = 'x'
	multibyte[4094], multibyte[4095] = 0xc3, 0xa9
	encoded_multibyte: [4096]u8
	for &b in encoded_multibyte do b = 'x'
	if testing.expect(t, copy(encoded_multibyte[4094:], "é") == 2, "incomplete UTF-8 cursor ending") {
		cursor_image(t, string(multibyte[:4096]), string(encoded_multibyte[:]), 4151)
	}
	expect_request_refusal(t, "partial UTF-8 at 4095 bytes",
		saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(multibyte[:4095])}))
	expect_selection_refusal(t, "4097-byte valid UTF-8",
		saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(multibyte[:])}))

	for code in 0..<32 {
		cursor := [3]u8{'a', u8(code), 'b'}
		expect_request_refusal(t, "raw control", saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(cursor[:])}))
	}
	for bad in ([?]string{"a\x7fb", "a\xffb", "\xc0\xaf", "\xed\xa0\x80"}) {
		expect_request_refusal(t, "DEL or malformed UTF-8", saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, bad}))
	}
}

download_view :: proc(path, sink: string) -> plan.Wrike_View {
	return saved(.Attachments_Download, {.ID, "A"}, {.Destination, path}, {.Sink_Grant, sink})
}

@(test)
saved_destination_guards :: proc(t: ^testing.T) {
	expect_saved_image(t, download_view("/a", "/a"),
		{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/a"},
		`{"id":"A","destination":"/a"}`, 29)

	path_bytes: [1001]u8
	for &b in path_bytes do b = 'a'
	// Three 255-byte components followed by a 231-byte component at length 1000.
	path_bytes[0], path_bytes[256], path_bytes[512], path_bytes[768] = '/', '/', '/', '/'
	for length in ([?]int{256, 1000}) {
		path := string(path_bytes[:length])
		expected: [1027]u8
		n := copy(expected[:], `{"id":"A","destination":"`)
		payload := expected[n:n+length]
		for &b in payload do b = 'a'
		payload[0] = '/'
		if length == 1000 do payload[256], payload[512], payload[768] = '/', '/', '/'
		n += length
		n += copy(expected[n:], `"}`)
		request, fields, ok := saved_request(t, download_view(path, path),
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = path})
		if !ok do continue
		expect_image(t, request, fields, string(expected[:n]), 27 + length)
		if length == 1000 do testing.expect(t, sweep_direct(t, request, fields, string(expected[:n])) > 0)
	}
	too_long := string(path_bytes[:])
	expect_request_refusal(t, "1001-byte path", download_view(too_long, too_long))
	path_bytes[256] = 'a'
	wide := string(path_bytes[:257])
	expect_request_refusal(t, "256-byte component", download_view(wide, wide))
	for bad in ([?]string{"/", "relative", "//a", "/a//b", "/a/", "/.", "/a/../b", "/a/./b", "/a\x7f", "/a\n", "/\xff"}) {
		expect_request_refusal(t, "invalid path", download_view(bad, bad))
	}
	expect_selection_refusal(t, "seen empty path", download_view("", "/a"))
	expect_selection_refusal(t, "seen empty sink", download_view("/a", ""))
	expect_request_refusal(t, "different sink bytes", download_view("/a", "/A"))
}
