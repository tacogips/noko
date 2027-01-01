package wrike_envelope_contract

import "core:encoding/json"
import "core:mem"
import "core:testing"
import operands "../../../odin/connectors/wrike/operands"
import reader "../../../odin/connectors/wrike/reader"
import req "../../../odin/connectors/wrike/reader/request"
import spec "../../../odin/connectors/wrike/spec"
import wire "../../../odin/connectors/wrike/wire"
import plan "../../../odin/flowplan"

@(private="file")
envelope_Operand :: struct {option: spec.Option, value: string}

@(private="file")
envelope_saved :: proc(op: spec.ID, options: ..envelope_Operand) -> plan.Wrike_View {
	view := plan.Wrike_View{version = 1, account = "demo", operation = op}
	for item in options do view.options[item.option], view.seen[item.option] = item.value, true
	return view
}

@(private="file")
envelope_string :: proc(t: ^testing.T, object: json.Object, key, want: string) {
	item, present := object[key]
	value, tagged := item.(json.String)
	testing.expectf(t, present && tagged && len(value) == len(want) && value == want,
		"%q: expected String %q, got %q (present=%v, tagged=%v)", key, want, value, present, tagged)
}

@(private="file")
envelope_object :: proc(t: ^testing.T, value: json.Value, label: string, count: int) -> (json.Object, bool) {
	object, tagged := value.(json.Object)
	if !testing.expectf(t, tagged, "%s: expected Object", label) do return nil, false
	testing.expectf(t, len(object) == count, "%s: expected %d members, got %d", label, count, len(object))
	return object, true
}

@(private="file")
envelope_integer :: proc(t: ^testing.T, value: json.Value, label: string, want: i64) {
	actual, tagged := value.(json.Integer)
	testing.expectf(t, tagged && actual == want, "%s: expected Integer %d, got %d (tagged=%v)", label, want, actual, tagged)
}

@(private="file")
envelope_shape :: proc(t: ^testing.T, value: json.Value, expected: req.Request, scope_key: string) {
	has_page := expected.page_size != 0 || expected.cursor != ""
	has_destination := expected.destination != ""
	count := 2 if has_page || has_destination else 1
	root, object := envelope_object(t, value, "saved root", count)
	if !object do return
	if scope_key != "" {
		scope, ok := envelope_object(t, root["scope"], "scope", 1)
		if ok do envelope_string(t, scope, scope_key, expected.target.id)
	} else {
		envelope_string(t, root, "id", expected.target.id)
	}
	_, has_id := root["id"]
	_, has_scope := root["scope"]
	_, actual_page := root["page"]
	_, actual_destination := root["destination"]
	testing.expect(t, has_id == (scope_key == "") && has_scope == (scope_key != "") &&
		actual_page == has_page && actual_destination == has_destination)
	if has_destination do envelope_string(t, root, "destination", expected.destination)
	if !has_page do return
	page_count := 2 if expected.page_size != 0 && expected.cursor != "" else 1
	page, ok := envelope_object(t, root["page"], "page", page_count)
	if !ok do return
	size, has_size := page["pageSize"]
	_, has_cursor := page["nextPageToken"]
	testing.expect(t, has_size == (expected.page_size != 0) && has_cursor == (expected.cursor != ""))
	if expected.page_size != 0 do envelope_integer(t, size, "pageSize", i64(expected.page_size))
	if expected.cursor != "" do envelope_string(t, page, "nextPageToken", expected.cursor)
}

@(private="file")
envelope_saved_read :: proc(t: ^testing.T, view: plan.Wrike_View, want: req.Request, scope_key, literal: string) {
	selection, selected := plan.wrike_selection(view)
	if !testing.expectf(t, selected, "%v: saved selection refused", view.operation) do return
	testing.expect(t, selection.mode == .Read && selection.op == want.op && selection.account == "demo")
	for granted, op in selection.grants {
		testing.expect(t, granted == (op == want.op))
	}
	for item, option in view.options {
		if option == .Account || option == .Grant do continue
		testing.expectf(t, selection.options[option] == item && selection.seen[option] == view.seen[option],
			"%v: changed saved operand %v", view.operation, option)
	}
	testing.expect(t, selection.seen[.Account] && selection.seen[.Grant] &&
		selection.options[.Account] == "demo" && selection.options[.Grant] == "")

	request, formed := operands.direct_request(&selection)
	if !testing.expectf(t, formed, "%v: saved request refused", view.operation) do return
	testing.expect(t, req.valid(request))
	testing.expect(t, request.op == want.op && request.target.kind == want.target.kind &&
		request.target.id == want.target.id && request.page_size == want.page_size &&
		request.cursor == want.cursor && request.destination == want.destination)
	f := request.filters
	testing.expect(t, f.status == "" && f.importance == "" && f.title == "" && f.responsibles == nil &&
		f.sub_tasks == nil && f.descendants == nil && f.deleted == nil && f.versions == nil && f.with_urls == nil &&
		f.permalink == "" && f.metadata == "" && f.start == "" && f.end == "" && f.created_date == "")

	built_storage, parsed_storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&built_storage)
	defer mem.dynamic_arena_destroy(&built_storage)
	mem.dynamic_arena_init(&parsed_storage)
	defer mem.dynamic_arena_destroy(&parsed_storage)
	document, source, built := reader.direct(request, selection.options[.Select], mem.dynamic_arena_allocator(&built_storage))
	if !testing.expectf(t, built && document != "", "%v: direct refused saved request", view.operation) do return
	testing.expectf(t, source == literal && len(source) == len(literal),
		"%v/%v: full variables frame differs, got %q (%d bytes), want %q (%d bytes)",
		want.op, want.target.kind, source, len(source), literal, len(literal))
	value, parsed := wire.parse(source, 65536, mem.dynamic_arena_allocator(&parsed_storage))
	if !testing.expectf(t, parsed, "%v: wire rejected a saved frame", view.operation) do return
	envelope_shape(t, value, want, scope_key)
}

@(private="file")
envelope_download :: proc(path, sink: string) -> plan.Wrike_View {
	return envelope_saved(.Attachments_Download, {.ID, "A"}, {.Destination, path}, {.Sink_Grant, sink})
}

@(test)
envelope_saved_literal_frames :: proc(t: ^testing.T) {
	for row in ([?]struct {view: plan.Wrike_View, request: req.Request, key, literal, fields: string}{
		{envelope_saved(.Tasks_List, {.Tenant, "X"}), {op = .Tasks_List, target = {.Account, "X"}},
			"accountId", `{"scope":{"accountId":"X"}}`, " id title "},
		{envelope_saved(.Tasks_List, {.Folder, "F"}, {.Page_Size, "1"}), {op = .Tasks_List, target = {.Folder, "F"}, page_size = 1},
			"folderId", `{"scope":{"folderId":"F"},"page":{"pageSize":1}}`, " id title "},
		{envelope_saved(.Tasks_List, {.Space, "S"}, {.Cursor, `a"b\c`}), {op = .Tasks_List, target = {.Space, "S"}, cursor = `a"b\c`},
			"spaceId", `{"scope":{"spaceId":"S"},"page":{"nextPageToken":"a\"b\\c"}}`, " id title "},
		{envelope_saved(.Tasks_List, {.Project, "P"}, {.Page_Size, "1000"}, {.Cursor, "next+? x"}),
			{op = .Tasks_List, target = {.Project, "P"}, page_size = 1000, cursor = "next+? x"},
			"projectId", `{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"next+? x"}}`, " id title "},
		{envelope_saved(.Tasks_List, {.Project, "P"}, {.Page_Size, "1000"}, {.Cursor, "P"}),
			{op = .Tasks_List, target = {.Project, "P"}, page_size = 1000, cursor = "P"},
			"projectId", `{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"P"}}`, " id title "},
		{envelope_saved(.Tasks_Get, {.ID, "T"}), {op = .Tasks_Get, target = {.Task, "T"}}, "", `{"id":"T"}`, " id title "},
		{envelope_saved(.Folders_List, {.Space, "S"}), {op = .Folders_List, target = {.Space, "S"}},
			"spaceId", `{"scope":{"spaceId":"S"}}`, " id title "},
		{envelope_saved(.Folders_Get, {.ID, "F"}), {op = .Folders_Get, target = {.Folder, "F"}}, "", `{"id":"F"}`, " id title "},
		{envelope_saved(.Attachments_List, {.Task, "T"}), {op = .Attachments_List, target = {.Task, "T"}},
			"taskId", `{"scope":{"taskId":"T"}}`, " id name "},
		{envelope_saved(.Attachments_Get, {.ID, "A"}), {op = .Attachments_Get, target = {.Attachment, "A"}}, "", `{"id":"A"}`, " id name "},
		{envelope_download(`/tmp/a"b\c`, `/tmp/a"b\c`), {op = .Attachments_Download, target = {.Attachment, "A"}, destination = `/tmp/a"b\c`},
			"", `{"id":"A","destination":"/tmp/a\"b\\c"}`, " path "},
		{envelope_saved(.Folders_List, {.Tenant, "X"}), {op = .Folders_List, target = {.Account, "X"}},
			"accountId", `{"scope":{"accountId":"X"}}`, " id title "},
		{envelope_saved(.Folders_List, {.Folder, "F"}), {op = .Folders_List, target = {.Folder, "F"}},
			"folderId", `{"scope":{"folderId":"F"}}`, " id title "},
		{envelope_saved(.Attachments_List, {.Tenant, "X"}), {op = .Attachments_List, target = {.Account, "X"}},
			"accountId", `{"scope":{"accountId":"X"}}`, " id name "},
		{envelope_saved(.Attachments_List, {.Folder, "F"}), {op = .Attachments_List, target = {.Folder, "F"}},
			"folderId", `{"scope":{"folderId":"F"}}`, " id name "},
		{envelope_saved(.Attachments_List, {.Project, "P"}), {op = .Attachments_List, target = {.Project, "P"}},
			"projectId", `{"scope":{"projectId":"P"}}`, " id name "},
	}) {
		envelope_saved_read(t, row.view, row.request, row.key, row.literal)
		for fields in ([?]string{row.fields, "id #\xff\x00\r\n", "\"\xc3(\""}) {
			view := row.view
			view.options[.Select], view.seen[.Select] = fields, true
			envelope_saved_read(t, view, row.request, row.key, row.literal)
		}
	}
}

@(private="file")
envelope_page :: proc(t: ^testing.T, spelling, digits: string, size: int) {
	prefix :: `{"scope":{"accountId":"X"},"page":{"pageSize":`
	literal: [len(prefix) + 4 + 2]u8
	at := copy(literal[:], prefix)
	at += copy(literal[at:], digits)
	at += copy(literal[at:], `}}`)
	envelope_saved_read(t, envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, spelling}),
		{op = .Tasks_List, target = {.Account, "X"}, page_size = size}, "accountId", string(literal[:at]))
}

@(test)
envelope_saved_page_sizes :: proc(t: ^testing.T) {
	for size in 1..=1000 {
		bytes: [4]u8
		n := 0
		for place in ([?]int{1000, 100, 10, 1}) {
			if size < place do continue
			bytes[n] = '0' + u8((size / place) % 10)
			n += 1
		}
		digits := string(bytes[:n])
		envelope_page(t, digits, digits, size)
	}
	envelope_page(t, "0001", "1", 1)
	envelope_page(t, "+001", "1", 1)
	envelope_page(t, "_1__", "1", 1)
	envelope_page(t, "+_1_0_0_0_", "1000", 1000)
}

@(private="file")
envelope_refuse_saved :: proc(t: ^testing.T, label: string, view: plan.Wrike_View, at_request := false) {
	selection, selected := plan.wrike_selection(view)
	if !at_request {
		testing.expectf(t, !selected, "%s: selection accepted", label)
		return
	}
	if !testing.expectf(t, selected && selection.mode == .Read, "%s: expected selection before refusal", label) do return
	_, formed := operands.direct_request(&selection)
	testing.expectf(t, !formed, "%s: request accepted for %v", label, view.operation)
}

@(test)
envelope_saved_selection_refusals :: proc(t: ^testing.T) {
	for view in ([?]plan.Wrike_View{
		envelope_saved(.Tasks_List),
		envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Folder, "F"}),
		envelope_saved(.Tasks_List, {.Tenant, "X"}, {.ID, "T"}),
		envelope_saved(.Tasks_List, {.Task, "T"}),
		envelope_saved(.Folders_List, {.Project, "P"}),
		envelope_saved(.Folders_List, {.Task, "T"}),
		envelope_saved(.Attachments_List, {.Space, "S"}),
		envelope_saved(.Tasks_Get),
		envelope_saved(.Tasks_Get, {.ID, ""}),
		envelope_saved(.Tasks_Get, {.ID, "T"}, {.Tenant, "X"}),
		envelope_saved(.Folders_List, {.Folder, "F"}, {.Page_Size, "1"}),
		envelope_saved(.Attachments_Get, {.ID, "A"}, {.Cursor, "x"}),
		envelope_saved(.Attachments_Download, {.ID, "A"}, {.Destination, "/a"}),
		envelope_saved(.Attachments_Download, {.ID, "A"}, {.Sink_Grant, "/a"}),
		envelope_saved(.Attachments_Download, {.ID, "A"}),
		envelope_saved(.Attachments_Get, {.ID, "A"}, {.Sink_Grant, "/a"}),
		envelope_saved(.Attachments_Get, {.ID, "A"}, {.Destination, "/a"}, {.Sink_Grant, "/a"}),
		envelope_download("", "/a"),
		envelope_download("/a", ""),
	}) {
		envelope_refuse_saved(t, "operand shape", view)
	}
	for option in ([?]spec.Option{.Tenant, .Select, .Page_Size, .Cursor}) {
		envelope_refuse_saved(t, "seen empty", envelope_saved(.Tasks_List, {.Tenant, "X"}, {option, ""}))
	}
	for item in ([?]envelope_Operand{{.Folder, "F"}, {.Select, "id"}, {.Page_Size, "1"}, {.Cursor, "x"},
		{.Destination, "/a"}, {.Sink_Grant, "/a"}}) {
		view := envelope_saved(.Tasks_List, {.Tenant, "X"})
		view.options[item.option] = item.value
		envelope_refuse_saved(t, "hidden operand", view)
	}
	for fields in ([?]string{"}", "{id", "# unterminated comment", "\"unterminated"}) {
		envelope_refuse_saved(t, "Select containment", envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Select, fields}))
	}
	view := envelope_saved(.Tasks_List, {.Tenant, "X"})
	view.version = 0
	envelope_refuse_saved(t, "version", view)
	view.version, view.account = 1, "Demo"
	envelope_refuse_saved(t, "account syntax", view)
}

@(test)
envelope_saved_identifier_and_size_refusals :: proc(t: ^testing.T) {
	id_bytes: [513]u8
	for &b in id_bytes do b = 'i'
	id := string(id_bytes[:512])
	literal: [521]u8
	copy(literal[:], `{"id":"`)
	for &b in literal[7:519] do b = 'i'
	copy(literal[519:], `"}`)
	envelope_saved_read(t, envelope_saved(.Tasks_Get, {.ID, id}), {op = .Tasks_Get, target = {.Task, id}},
		"", string(literal[:]))
	envelope_saved_read(t, envelope_saved(.Tasks_Get, {.ID, "Az09-_"}),
		{op = .Tasks_Get, target = {.Task, "Az09-_"}}, "", `{"id":"Az09-_"}`)
	for bad in ([?]string{string(id_bytes[:]), "a.b", "a/b", "a b", "é", `a"b`, `a\b`}) {
		envelope_refuse_saved(t, "invalid ID", envelope_saved(.Tasks_Get, {.ID, bad}), true)
		envelope_refuse_saved(t, "invalid scope ID", envelope_saved(.Tasks_List, {.Tenant, bad}), true)
	}
	for bad in ([?]string{
		"0", "+000", "1001", "-1", "+", "_", "+_", "_+1", " 1", "1 ", "1x", "0x1", "1.0",
		"١", "1\x00", "18446744073709551615", "18446744073709551616", "18446744073709551617",
	}) {
		envelope_refuse_saved(t, bad, envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Page_Size, bad}), true)
	}
}

@(private="file")
envelope_cursor :: proc(t: ^testing.T, cursor, encoded: string) {
	prefix :: `{"scope":{"accountId":"X"},"page":{"nextPageToken":"`
	literal: [len(prefix) + 8192 + 3]u8
	at := copy(literal[:], prefix)
	at += copy(literal[at:], encoded)
	at += copy(literal[at:], `"}}`)
	envelope_saved_read(t, envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, cursor}),
		{op = .Tasks_List, target = {.Account, "X"}, cursor = cursor}, "accountId", string(literal[:at]))
}

@(test)
envelope_saved_cursor_boundaries :: proc(t: ^testing.T) {
	for row in ([?]struct {cursor, encoded: string}{
		{`a\n\u2028`, `a\\n\\u2028`},
		{`/<>&'`, `/<>&'`},
		{"é😀�", "é😀�"},
		{"e\xcc\x80\xe2\x80\xa8\xe2\x80\xa9", `e\u0300\u2028\u2029`},
		{"\xf3\xb0\x80\x80", `\udb80\udc00`},
	}) {
		envelope_cursor(t, row.cursor, row.encoded)
	}
	quotes: [4097]u8
	escaped: [8192]u8
	for &b in quotes do b = '"'
	for i in 0..<4096 do escaped[2*i], escaped[2*i+1] = '\\', '"'
	for length in ([?]int{4095, 4096}) {
		envelope_cursor(t, string(quotes[:length]), string(escaped[:2*length]))
	}
	envelope_refuse_saved(t, "4097-byte cursor", envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(quotes[:])}))
	plain: [4097]u8
	encoded: [4096]u8
	for &b in plain do b = 'x'
	for &b in encoded do b = 'x'
	plain[4094], plain[4095] = 0xc3, 0xa9
	copy(encoded[4094:], "é")
	envelope_cursor(t, string(plain[:4096]), string(encoded[:]))
	envelope_refuse_saved(t, "truncated UTF-8", envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(plain[:4095])}), true)
	envelope_refuse_saved(t, "4097-byte UTF-8", envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(plain[:])}))
	for code in 0..<32 {
		cursor := [3]u8{'a', u8(code), 'b'}
		envelope_refuse_saved(t, "cursor control", envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, string(cursor[:])}), true)
	}
	for bad in ([?]string{"a\x7fb", "a\xffb", "\xc0\xaf", "\xed\xa0\x80"}) {
		envelope_refuse_saved(t, "cursor DEL or malformed UTF-8", envelope_saved(.Tasks_List, {.Tenant, "X"}, {.Cursor, bad}), true)
	}
}

@(test)
envelope_saved_path_boundaries :: proc(t: ^testing.T) {
	envelope_saved_read(t, envelope_download("/a", "/a"),
		{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/a"}, "", `{"id":"A","destination":"/a"}`)
	path_bytes: [1001]u8
	for &b in path_bytes do b = 'a'
	path_bytes[0], path_bytes[256], path_bytes[512], path_bytes[768] = '/', '/', '/', '/'
	for length in ([?]int{256, 1000}) {
		path := string(path_bytes[:length])
		prefix :: `{"id":"A","destination":"`
		literal: [len(prefix) + 1000 + 2]u8
		at := copy(literal[:], prefix)
		payload := literal[at:at+length]
		for &b in payload do b = 'a'
		payload[0] = '/'
		if length == 1000 do payload[256], payload[512], payload[768] = '/', '/', '/'
		at += length
		at += copy(literal[at:], `"}`)
		envelope_saved_read(t, envelope_download(path, path),
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = path}, "", string(literal[:at]))
	}
	long := string(path_bytes[:])
	envelope_refuse_saved(t, "1001-byte path", envelope_download(long, long), true)
	path_bytes[256] = 'a'
	wide := string(path_bytes[:257])
	envelope_refuse_saved(t, "256-byte component", envelope_download(wide, wide), true)
	for bad in ([?]string{"/", "relative", "//a", "/a//b", "/a/", "/.", "/..", "/a/../b", "/a/./b", "/a\x7f", "/a\n", "/\xff"}) {
		envelope_refuse_saved(t, "path syntax", envelope_download(bad, bad), true)
	}
	envelope_refuse_saved(t, "unequal sink", envelope_download("/a", "/A"), true)
}

@(private="file")
envelope_wire_refusal :: proc(t: ^testing.T, source: string, label: string, limit := 65536) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	_, ok := wire.parse(source, limit, mem.dynamic_arena_allocator(&arena))
	testing.expectf(t, !ok, "%s: accepted a %d-byte frame", label, len(source))
}

@(test)
envelope_wire_rejects_invalid_frames :: proc(t: ^testing.T) {
	for row in ([?]struct {source, label: string}{
		{"", "empty"},
		{" \t\r\n", "whitespace only"},
		{`{"id":"A","id":"B"}`, "raw duplicate"},
		{`{"id":"A","\u0069d":"B"}`, "decoded duplicate"},
		{`{"outer":{"id":"A","\u0069d":"B"}}`, "nested decoded duplicate"},
		{`{"id":"\ud800"}`, "lone high"},
		{`{"id":"\udfff"}`, "lone low"},
		{`{"id":"\udc00\ud800"}`, "reversed pair"},
		{`{"id":"\ud800\u0041"}`, "non-low second unit"},
		{`{"id":"\ud800\ud800"}`, "two high units"},
		{`{"id":"\ud800\\udc00"}`, "escaped backslash before low unit"},
		{`{"id":"\u041"}`, "short hex escape"},
		{`{"id":"\u00x1"}`, "nonhex escape"},
		{`{"id":"\q"}`, "unknown escape"},
		{`{"id":"\'"}`, "escaped apostrophe"},
		{`{"id":"unfinished`, "unfinished quote"},
		{`{"id":"escaped close\"`, "escaped final quote"},
		{`{"id":"A",}`, "object trailing comma"},
		{`[1,]`, "array trailing comma"},
		{`{"id":"A"} null`, "trailing value"},
		{`{"id":"A" "next":"B"}`, "missing comma"},
		{`{"id" "A"}`, "missing colon"},
		{`{"id":/*comment*/"A"}`, "strict JSON comment"},
		{"{\"id\":\"a\rb\"}", "raw CR"},
		{"{\"id\":\"a\nb\"}", "raw LF"},
		{"{\"id\":\"a\\\rb\"}", "backslash CR"},
		{"{\"id\":\"a\\\r\nb\"}", "backslash CRLF"},
		{"{\"id\":\"a\\\nb\"}", "backslash LF"},
		{"\xef\xbb\xbf{}", "leading BOM"},
		{"{\"id\":\"\xff\"}", "invalid UTF-8"},
		{"{\"id\":\"\xc0\xaf\"}", "overlong UTF-8"},
		{"{\"id\":\"\xed\xa0\x80\"}", "encoded surrogate"},
		{"{\"id\":\"\xe2\x80\"}", "truncated UTF-8"},
		{"{}\x00", "trailing NUL"},
	}) {
		envelope_wire_refusal(t, row.source, row.label)
	}
	for code in 0..<32 {
		source := [9]u8{'{', '"', 'x', '"', ':', '"', u8(code), '"', '}'}
		envelope_wire_refusal(t, string(source[:]), "raw control in string")
	}
}

@(test)
envelope_wire_decodes_escapes_and_keys :: proc(t: ^testing.T) {
	for row in ([?]struct {source, want: string}{
		{`{"\u0069d":""}`, ""},
		{`{"\u0069d":"\"\\\/"}`, "\"\\/"},
		{`{"\u0069d":"\\ud800"}`, `\ud800`},
		{`{"\u0069d":"\u0000\r\n\t\b\f"}`, "\x00\r\n\t\b\f"},
		{`{"\u0069d":"\u0041\u0345\u2028é"}`, "A\xcd\x85\xe2\x80\xa8é"},
		{`{"\u0069d":"\uD800\uDC00"}`, "\xf0\x90\x80\x80"},
		{`{"\u0069d":"\uD800\uDC00tail"}`, "\xf0\x90\x80\x80tail"},
		{`{"\u0069d":"\udbff\udfff/é"}`, "\xf4\x8f\xbf\xbf/é"},
		{`{"\u0069d":"�A"}`, "\xef\xbf\xbdA"},
		{`{"\u0069d":"\ufeff\ud7ff\ue000😀"}`, "\xef\xbb\xbf\xed\x9f\xbf\xee\x80\x80😀"},
	}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		value, parsed := wire.parse(row.source, 65536, mem.dynamic_arena_allocator(&arena))
		if !testing.expectf(t, parsed, "wire refused escape witness %q", row.source) do continue
		root, ok := envelope_object(t, value, "escaped-key object", 1)
		if ok do envelope_string(t, root, "id", row.want)
	}
}

@(test)
envelope_wire_byte_key_and_member_limits :: proc(t: ^testing.T) {
	padded: [65537]u8
	for &b in padded do b = ' '
	copy(padded[:], `{"id":"A"`)
	key_source: [519]u8
	key_source[0], key_source[1] = '{', '"'
	keys: [129][3]u8
	members: [1 + 129*8]u8
	members[0] = '{'
	at := 1
	for &key, index in keys {
		key = {'0' + u8(index/100), '0' + u8(index/10%10), '0' + u8(index%10)}
		at += copy(members[at:], `"`)
		at += copy(members[at:], key[:])
		at += copy(members[at:], `":0,`)
	}
	for delta in -1..=1 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		length := 65536 + delta
		padded[length-1] = '}'
		value, ok := wire.parse(string(padded[:length]), 65536, a)
		testing.expectf(t, ok == (delta <= 0), "wire byte limit at %d", length)
		if ok {
			root, object := envelope_object(t, value, "padded object", 1)
			if object do envelope_string(t, root, "id", "A")
		}
		padded[length-1] = ' '

		length = 510 + delta
		for &b in key_source[2:2+length] do b = 'k'
		copy(key_source[2+length:], `":0}`)
		value, ok = wire.parse(string(key_source[:6+length]), 65536, a)
		testing.expectf(t, ok == (delta <= 0), "quoted key length %d", length+2)
		if ok {
			root, object := envelope_object(t, value, "long-key object", 1)
			if object do envelope_integer(t, root[string(key_source[2:2+length])], "long key", 0)
		}

		count := 128 + delta
		end := count*8
		members[end] = '}'
		value, ok = wire.parse(string(members[:end+1]), 65536, a)
		testing.expectf(t, ok == (delta <= 0), "object member limit at %d", count)
		if ok {
			root, object := envelope_object(t, value, "many-key object", count)
			if object {
				for &key in keys[:count] do envelope_integer(t, root[string(key[:])], string(key[:]), 0)
			}
		}
		members[end] = ','
	}
}

@(test)
envelope_wire_depth_and_value_limits :: proc(t: ^testing.T) {
	for depth in 31..=33 {
		source: [67]u8
		for &b in source[:depth] do b = '['
		source[depth] = '0'
		for &b in source[depth+1:2*depth+1] do b = ']'
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		current, parsed := wire.parse(string(source[:2*depth+1]), 65536, mem.dynamic_arena_allocator(&arena))
		testing.expectf(t, parsed == (depth <= 32), "container depth %d", depth)
		if !parsed do continue
		for _ in 0..<depth {
			items, tagged := current.(json.Array)
			if !testing.expect(t, tagged && len(items) == 1, "single-child array at each accepted depth") do return
			current = items[0]
		}
		envelope_integer(t, current, "depth leaf", 0)
	}

	// One root plus 199999/200000 leaves. Give only this test a larger explicit byte limit.
	scratch_allocator := context.allocator
	source, alloc_err := make([]u8, 400001, scratch_allocator)
	if !testing.expectf(t, alloc_err == .None, "value-limit scratch allocation failed: %v", alloc_err) do return
	defer delete(source, scratch_allocator)
	source[0] = '['
	for i in 0..<200000 do source[2*i+1], source[2*i+2] = '0', ','
	for count in 199999..=200000 {
		end := 2*count
		source[end] = ']'
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		value, ok := wire.parse(string(source[:end+1]), len(source), mem.dynamic_arena_allocator(&arena))
		testing.expectf(t, ok == (count == 199999), "value limit including root at %d", count+1)
		if ok {
			items, tagged := value.(json.Array)
			if testing.expect(t, tagged && len(items) == count, "array holds each admitted leaf") {
				for item, i in items {
					number, integer := item.(json.Integer)
					if !testing.expectf(t, integer && number == 0, "leaf %d must be Integer 0", i) do break
				}
			}
		}
		source[end] = ','
	}
}

@(test)
envelope_wire_numbers :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for row in ([?]struct {text: string, value: i64}{
		{"-9223372036854775808", -9223372036854775808}, {"9223372036854775807", 9223372036854775807},
		{"-1", -1}, {"0", 0}, {"-0", 0}, {"1000", 1000},
	}) {
		value, parsed := wire.parse(row.text, 65536, a)
		if testing.expectf(t, parsed, "wire refused integer %s", row.text) do envelope_integer(t, value, row.text, row.value)
	}
	for row in ([?]struct {text: string, value: f64}{
		{"0.0", 0}, {"1000.0", 1000}, {"1e3", 1000}, {"-1.25e-1", -0.125},
		{"1.7976931348623157e308", 1.7976931348623157e308},
		{"2.2250738585072014e-308", 2.2250738585072014e-308},
	}) {
		value, parsed := wire.parse(row.text, 65536, a)
		if !testing.expectf(t, parsed, "%s: wire refused finite float", row.text) do continue
		actual, tagged := value.(json.Float)
		testing.expectf(t, tagged && actual == row.value, "%s: expected Float %v", row.text, row.value)
	}
	for bad in ([?]string{"-9223372036854775809", "9223372036854775808", "18446744073709551615",
		"1.7976931348623159e308", "-1e309", "NaN", "Infinity", "1e", "1.", "+1", "01", "1_0"}) {
		envelope_wire_refusal(t, bad, "invalid or out-of-range number")
	}
}

@(test)
envelope_wrapper_decision_is_separate :: proc(t: ^testing.T) {
	for row in ([?]struct {view: plan.Wrike_View, valid: bool}{
		{envelope_saved(.Tasks_Get, {.ID, "T"}), true},
		{envelope_saved(.Tasks_Get, {.ID, "T"}, {.Select, "id title"}), true},
		{envelope_saved(.Tasks_Get, {.ID, "T"}, {.Select, "noSuchField"}), false},
		{envelope_download("/a", "/a"), true},
	}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		selection, selected := plan.wrike_selection(row.view)
		if !testing.expect(t, selected) do continue
		request, formed := operands.direct_request(&selection)
		if !testing.expect(t, formed) do continue
		document, variables, built := reader.direct(request, selection.options[.Select], a)
		if !testing.expect(t, built) do continue
		query := reader.Query{document = document, variables = variables, grants = selection.grants, single = true}
		oracle := reader.validate(query, selection.options[.Sink_Grant], a)
		testing.expect_value(t, oracle, row.valid)
		testing.expect_value(t, plan.wrike_view_valid(row.view), oracle)
	}
}

@(test)
envelope_execute_requires_object_variables :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for source in ([?]string{"null", "[]", `{"id":"T"}`}) {
		value, parsed := wire.parse(source, 65536, a)
		if !testing.expect(t, parsed) do continue
		switch source {
		case "null":
			_, tagged := value.(json.Null)
			testing.expect(t, tagged)
		case "[]":
			items, tagged := value.(json.Array)
			testing.expect(t, tagged && len(items) == 0)
		case:
			root, tagged := envelope_object(t, value, "execute control variables", 1)
			if tagged do envelope_string(t, root, "id", "T")
		}
		calls := 0
		query := reader.Query{
			document = "query ($id: ID!) { task(id: $id) { id } }",
			variables = source, tenant = "tenant", single = true, ctx = &calls,
			authorize = proc(ctx: rawptr, request: reader.Request) -> bool {
				(^int)(ctx)^ += 1
				return request.op == .Tasks_Get && request.target.kind == .Task && request.target.id == "T"
			},
		}
		query.grants[.Tasks_Get] = true
		body, ok := reader.execute(&query, a)
		object_input := source == `{"id":"T"}`
		testing.expectf(t, ok == object_input && body == nil && calls == (1 if object_input else 0),
			"%s: dry execute returned ok=%v, body length=%d, authorizer calls=%d", source, ok, len(body), calls)
	}
}

@(private="file")
envelope_Allocator :: struct {
	arena: mem.Allocator,
	fail_at, count: int,
	string_storage: [256]bool,
	refused, overflow: bool,
}

@(private="file")
envelope_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                           old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	probe := (^envelope_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		at := probe.count
		if at >= len(probe.string_storage) {
			probe.overflow = true
		} else {
			// Core bytes_make requests alignment 1 for both plain and escaped strings.
			probe.string_storage[at] = alignment == 1
		}
		probe.count += 1
		if at == probe.fail_at {
			probe.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return probe.arena.procedure(probe.arena.data, mode, size, alignment, old, old_size, loc)
}

@(private="file")
envelope_tracked_wire :: proc(t: ^testing.T, source: string, fail_at: int, want: bool, writable: []u8 = nil) -> envelope_Allocator {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	backing := mem.tracking_allocator(&tracking)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer {
		mem.dynamic_arena_destroy(&arena)
		testing.expectf(t, len(tracking.allocation_map) == 0, "wire allocation %d: arena backing retained", fail_at)
	}
	probe := envelope_Allocator{arena = mem.dynamic_arena_allocator(&arena), fail_at = fail_at}
	value, parsed := wire.parse(source, 65536, {envelope_allocate, &probe})
	testing.expectf(t, !probe.overflow && parsed == want && probe.refused == (fail_at >= 0),
		"wire allocation %d: accepted=%v, refused allocation=%v, attempts=%d", fail_at, parsed, probe.refused, probe.count)
	if parsed && writable != nil {
		// This fixture is backed by the caller's writable array. The
		// decoded keys and values must outlive any reuse of that array.
		for &byte_value in writable do byte_value = ' '
		root, ok := envelope_object(t, value, "owned root", 12)
		if ok {
			scope, scope_ok := envelope_object(t, root["scope"], "owned scope", 1)
			if scope_ok do envelope_string(t, scope, "projectId", "P")
			page, page_ok := envelope_object(t, root["page"], "owned page", 2)
			if page_ok {
				envelope_string(t, page, "nextPageToken", "P")
				envelope_integer(t, page["pageSize"], "owned page size", 1000)
			}
			items, tagged := root["items"].(json.Array)
			if testing.expect(t, tagged && len(items) == 2) {
				item, item_ok := envelope_object(t, items[0], "owned array child", 1)
				if item_ok do envelope_string(t, item, "id", "\xf0\x90\x80\x80tail")
				empty, is_null := items[1].(json.Null)
				testing.expect(t, is_null && empty == nil)
			}
			for key in ([?]string{"a", "b", "c", "d", "e", "f", "g", "h", "i"}) {
				envelope_integer(t, root[key], key, 0)
			}
		}
	}
	probe.arena = {}
	return probe
}

@(test)
envelope_wire_nested_ownership_and_allocation :: proc(t: ^testing.T) {
	source :: `{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"P"},` +
		`"items":[{"\u0069d":"\uD800\uDC00tail"},null],"a":0,"b":0,"c":0,"d":0,"e":0,"f":0,"g":0,"h":0,"i":0}`
	writable: [len(source)]u8
	copy(writable[:], source)
	baseline := envelope_tracked_wire(t, string(writable[:]), -1, true, writable = writable[:])
	if !testing.expect(t, !baseline.overflow && baseline.count > 32) do return
	string_attempts := 0
	for at in 0..<baseline.count {
		if !baseline.string_storage[at] do continue
		string_attempts += 1
		hit := envelope_tracked_wire(t, source, at, false)
		testing.expectf(t, hit.count == at+1, "wire string allocation %d: acquisition continued after refusal", at)
	}
	// Sixteen decodable nonempty keys in each of the two passes, plus
	// both P strings and the escaped value. Container storage is separate.
	testing.expect_value(t, string_attempts, 35)
	testing.expect(t, baseline.count > string_attempts)
}

@(test)
envelope_wire_observes_decoded_duplicate_before_value :: proc(t: ^testing.T) {
	// Core also rejects duplicates. A trailing key gives an observable
	// allocation if wire preflight continues past the duplicate.
	for source in ([?]string{
		`{"id":"A","\u0069d":"B","after":"C"}`,
		`{"id":"A","id":"B","after":"C"}`,
	}) {
		trace := envelope_tracked_wire(t, source, -1, false)
		testing.expectf(t, trace.count == 2 && trace.string_storage[0] && trace.string_storage[1],
			"wire must stop after acquiring two key strings, saw %d acquisitions", trace.count)
	}
	for row in ([?]struct {source: string, count: int}{
		{"\xef\xbb\xbf{}", 0},
		{"{\"id\":\"\xff\"}", 0},
		{`{"\ud800":"A"}`, 0},
		{`{"id":"\ud800"}`, 1},
		{"{\"id\":\"a\\\rb\"}", 1},
		{`{"id":"A"} false`, 1},
	}) {
		trace := envelope_tracked_wire(t, row.source, -1, false)
		testing.expectf(t, trace.count == row.count, "%q: got %d explicit allocator acquisitions, want %d",
			row.source, trace.count, row.count)
	}
}

@(test)
envelope_wire_array_allocation_and_resize :: proc(t: ^testing.T) {
	source :: `["P","\u0041é","P",0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19]`
	baseline := envelope_tracked_wire(t, source, -1, true)
	if !testing.expect(t, !baseline.overflow && baseline.count > 4) do return
	// This source reaches checked string acquisition and array append.
	// A map's unchecked initialization is absent from this sweep.
	for at in 0..<baseline.count {
		hit := envelope_tracked_wire(t, source, at, false)
		testing.expectf(t, hit.count == at+1, "wire array allocation %d: acquisition continued after refusal", at)
	}
}

@(test)
envelope_wire_plain_spans_and_delimiters :: proc(t: ^testing.T) {
	plain := "abcdefghijklmnopq"
	tail := "ABCDEFGHIJKLMNOPQ"
	for padding in 0..<8 {
		for span in ([?]int{0, 1, 7, 8, 9, 15, 16, 17}) {
			// Move both the content start and the stop at an escape or a quote.
			for escaped in ([?]bool{false, true}) {
				source: [96]u8
				for &b in source[:padding] do b = ' '
				at := padding + copy(source[padding:], `{"id":"`)
				at += copy(source[at:], plain[:span])
				expected: [36]u8
				n := copy(expected[:], plain[:span])
				if escaped {
					at += copy(source[at:], `\"\n`)
					at += copy(source[at:], tail[:span])
					n += copy(expected[n:], "\"\n")
					n += copy(expected[n:], tail[:span])
				}
				at += copy(source[at:], `","next":1000}`)
				arena: mem.Dynamic_Arena
				mem.dynamic_arena_init(&arena)
				defer mem.dynamic_arena_destroy(&arena)
				value, parsed := wire.parse(string(source[:at]), 65536, mem.dynamic_arena_allocator(&arena))
				if !testing.expectf(t, parsed, "plain span %d, alignment offset %d, escaped=%v: wire refused",
					span, padding, escaped) {
					continue
				}
				root, object := envelope_object(t, value, "delimiter witness", 2)
				if object {
					envelope_string(t, root, "id", string(expected[:n]))
					envelope_integer(t, root["next"], "following member", 1000)
				}
			}
		}
	}
}

@(test)
envelope_public_direct_guard_and_unsaved_values :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for request in ([?]req.Request{
		{},
		{op = .Tasks_List, target = {.Task, "T"}},
		{op = .Folders_Get, target = {.Task, "T"}},
		{op = .Tasks_Get, target = {.Task, ""}},
		{op = .Tasks_List, target = {.Account, "X"}, page_size = -1},
		{op = .Tasks_List, target = {.Account, "X"}, page_size = 1001},
		{op = .Folders_List, target = {.Folder, "F"}, page_size = 1},
		{op = .Folders_List, target = {.Folder, "F"}, cursor = "x"},
		{op = .Tasks_List, target = {.Account, "X"}, cursor = "a\nb"},
		{op = .Attachments_Download, target = {.Attachment, "A"}},
		{op = .Attachments_Get, target = {.Attachment, "A"}, destination = "/a"},
		{op = .Tasks_List, target = {.Account, "X"}, filters = {status = "Wrong"}},
	}) {
		testing.expect(t, !req.valid(request))
		document, source, built := reader.direct(request, "", a)
		testing.expectf(t, !built && document == "" && source == "", "%v: wrong result for invalid typed request", request)
	}
	for row in ([?]struct {request, decoded: req.Request, scope_key, literal: string}{
		{
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/../a"},
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/../a"},
			"", `{"id":"A","destination":"/../a"}`,
		},
		{
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/\xff\n\x7f"},
			{op = .Attachments_Download, target = {.Attachment, "A"}, destination = "/�\n\x7f"},
			"", `{"id":"A","destination":"/�\n\u007f"}`,
		},
		{
			{op = .Tasks_List, target = {.Account, "X"}, filters = {status = "Active", title = "ignored", sub_tasks = false}},
			{op = .Tasks_List, target = {.Account, "X"}},
			"accountId", `{"scope":{"accountId":"X"}}`,
		},
	}) {
		testing.expect(t, req.valid(row.request))
		document, source, built := reader.direct(row.request, "", a)
		if !testing.expect(t, built && document != "") do continue
		testing.expect_value(t, source, row.literal)
		value, parsed := wire.parse(source, 65536, a)
		if testing.expect(t, parsed) do envelope_shape(t, value, row.decoded, row.scope_key)
	}
}

@(test)
envelope_direct_sticky_write_refusal :: proc(t: ^testing.T) {
	view := envelope_download("/a", "/a")
	selection, selected := plan.wrike_selection(view)
	if !testing.expect(t, selected) do return
	request, formed := operands.direct_request(&selection)
	if !testing.expect(t, formed && req.valid(request)) do return

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	backing := mem.tracking_allocator(&tracking)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer {
		mem.dynamic_arena_destroy(&arena)
		testing.expect(t, len(tracking.allocation_map) == 0, "direct fault arena retained backing")
	}
	for at in 1..=2 {
		// After the document, refuse either the opening brace allocation
		// or the ID marshal allocation. The destination marshal is still reached.
		probe := envelope_Allocator{arena = mem.dynamic_arena_allocator(&arena), fail_at = at}
		document, source, built := reader.direct(request, selection.options[.Select], {envelope_allocate, &probe})
		prefix := "{" if at == 2 else ""
		testing.expectf(t, probe.refused && !built && document != "" && probe.count == 4 && source == prefix,
			"fault %d: expected sticky refusal with prefix %q and four acquisitions", at, prefix)
	}
}
