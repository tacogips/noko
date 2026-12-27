// Pure: the table of writes, and the arguments of one of them as one request or
// a composite plan. Nothing is opened. Every refusal happens here.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strings"

@(private)
MAX_PATH_TITLES :: 10
@(private)
MAX_NAME :: 200 // bytes of a file name or content type
@(private)
MAX_TITLE_UNITS :: 2000

Write_Kind :: enum u8 {
	Direct,
	Page_Path,
	Upload,
	Publish,
}

Write_Operation :: struct {
	name:  string,
	kind:  Write_Kind,
	http:  Http,
	id:    string, // argument that fills the star of path, "" if none
	path:  string,
	fixed: string, // the whole body; "" when the other arguments are the body
}

@(rodata)
WRITES := [13]Write_Operation {
	{"createPage", .Direct, .Post, "", "pages", ""},
	{"updatePage", .Direct, .Patch, "pageId", "pages/*", ""},
	{"archivePage", .Direct, .Patch, "pageId", "pages/*", `{"in_trash":true}`},
	{"restorePage", .Direct, .Patch, "pageId", "pages/*", `{"in_trash":false}`},
	{"appendBlocks", .Direct, .Patch, "blockId", "blocks/*/children", ""},
	{"updateBlock", .Direct, .Patch, "blockId", "blocks/*", ""},
	{"deleteBlock", .Direct, .Delete, "blockId", "blocks/*", ""},
	{"updateMarkdown", .Direct, .Patch, "pageId", "pages/*/markdown", ""},
	{"createFileUpload", .Direct, .Post, "", "file_uploads", ""},
	{"createAttachmentUpload", .Direct, .Post, "", "file_uploads", ""},
	{"ensurePagePath", .Page_Path, .Post, "", "", ""},
	{"uploadLocalFile", .Upload, .Post, "", "", ""},
	{"publishPage", .Publish, .Post, "", "", ""},
}

write_find :: proc(name: string) -> (Write_Operation, bool) {
	for i in 0 ..< len(WRITES) {
		if WRITES[i].name == name {return WRITES[i], true}
	}
	return {}, false
}

// Every string lives in the arena. Do not copy or move a Write_Plan.
Write_Plan :: struct {
	arena:    mem.Dynamic_Arena,
	open:     bool,
	op:       Write_Operation,
	path:     string, // Direct
	body:     string, // Direct
	parent:   string, // id, "" when absent
	page:     string, // id, "" when absent
	titles:   []string, // the path; for Publish the page title is the last one
	file:     Upload_Options,
	children: string, // Publish: compact array
	tree:     Tree,
	checkpoint: Checkpoint_Input,
}

// Safe twice.
write_close :: proc(p: ^Write_Plan) {
	if p.open {mem.dynamic_arena_destroy(&p.arena)}
	p^ = {}
}

// Fills p in place. On a failure p is already closed.
write_open :: proc(p: ^Write_Plan, op: Write_Operation, input: string, allocator := context.allocator) -> Fault {
	p^ = {}
	if len(input) > (op.kind == .Publish ? MAX_PUBLISH : MAX_INPUT) {return bad_argument("input")}
	mem.dynamic_arena_init(&p.arena, allocator, allocator)
	p.open = true
	p.op = op
	f := write_fill(p, input)
	if f.status != .Ok {write_close(p)}
	return f
}

// The listed arguments of a compact object. A null is absent. .Argument for a
// name that is not listed, .input for one that occurs twice.
@(private)
listed :: proc(arguments: string, names: []string, raw: []string) -> Fault {
	seen: [8]bool
	at := 1
	for {
		name, value, more := members_next(arguments, &at)
		if !more {break}
		index := -1
		for listed_name, i in names {
			if listed_name == name {index = i}
		}
		if index < 0 {return bad_argument("argument")}
		if seen[index] {return bad_argument("input")}
		seen[index] = true
		if value != "null" {raw[index] = value}
	}
	return fault_of(.Ok)
}

// The decoded text of a JSON string, or a refusal named name.
@(private)
string_of :: proc(raw, name: string, allocator: mem.Allocator) -> (string, Fault) {
	if len(raw) < 2 || raw[0] != '"' {return "", bad_argument(name)}
	value, err := json.parse(mem.byte_slice(raw_data(raw), len(raw)), .JSON, true, allocator)
	if err == .Out_Of_Memory || err == .Invalid_Allocator {return "", fault_of(.Memory)}
	text, is_string := value.(json.String)
	if err != .None || !is_string {return "", bad_argument(name)}
	return text, fault_of(.Ok)
}

@(private)
id_of :: proc(raw, name: string) -> (string, Fault) {
	// An id has printable ASCII only, which compact never escapes.
	if len(raw) < 2 || raw[0] != '"' || !uuid_ok(raw[1:len(raw) - 1]) {return "", bad_argument(name)}
	return raw[1:len(raw) - 1], fault_of(.Ok)
}

// A title is one Notion text: 1 to 2,000 UTF-16 units.
@(private)
title_of :: proc(raw, name: string, allocator: mem.Allocator) -> (string, Fault) {
	text, f := string_of(raw, name, allocator)
	if f.status != .Ok {return "", f}
	units := 0
	for r in text {units += r >= 0x10000 ? 2 : 1}
	if units < 1 || units > MAX_TITLE_UNITS {return "", bad_argument(name)}
	return text, fault_of(.Ok)
}

// The titles of a path array, then last when it is not empty.
@(private)
titles_of :: proc(raw: string, at_least, at_most: int, last: string, allocator: mem.Allocator) -> ([]string, Fault) {
	list := make([dynamic]string, allocator)
	count := 0
	if raw != "" {
		if raw[0] != '[' {return nil, bad_argument("path")}
		at := 1
		for {
			element, more := elements_next(raw, &at)
			if !more {break}
			count += 1
			if count > at_most {return nil, bad_argument("path")}
			title, f := title_of(element, "path", allocator)
			if f.status != .Ok {return nil, f}
			if _, err := append(&list, title); err != nil {return nil, fault_of(.Memory)}
		}
	}
	if count < at_least {return nil, bad_argument("path")}
	if last != "" {
		if _, err := append(&list, last); err != nil {return nil, fault_of(.Memory)}
	}
	// safety: arena memory, never deleted one by one
	return list[:], fault_of(.Ok)
}

// 1 to 200 bytes without a path separator, quote or control character.
safe_filename :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_NAME {return false}
	for i in 0 ..< len(name) {
		c := name[i]
		if c < 0x20 || c == 0x7f || c == '/' || c == '\\' || c == '"' {return false}
	}
	return true
}

@(private)
content_type_ok :: proc(text: string) -> bool {
	if len(text) < 1 || len(text) > MAX_NAME {return false}
	for i in 0 ..< len(text) {
		if !alphanumeric(text[i]) && strings.index_byte("!#$&^_.+-/", text[i]) < 0 {return false}
	}
	return true
}

// The part of a path after its last slash.
@(private)
last_part :: proc(path: string) -> string {
	return path[strings.last_index_byte(path, '/') + 1:]
}

@(private)
write_fill :: proc(p: ^Write_Plan, input: string) -> Fault {
	allocator := mem.dynamic_arena_allocator(&p.arena)
	text: Sink
	text.b.buf.allocator = allocator
	if !compact(&text, input == "" ? "{}" : input) {return bad_argument("input")}
	if text.failed {return fault_of(.Memory)}
	arguments := sink_text(&text)
	if !strings.has_prefix(arguments, "{") {return bad_argument("input")}
	switch p.op.kind {
	case .Direct:    return fill_direct(p, arguments, allocator)
	case .Page_Path: return fill_path(p, arguments, allocator)
	case .Upload:    return fill_upload(p, arguments, allocator)
	case .Publish:   return fill_publish(p, arguments, allocator)
	}
	return fault_of(.Usage)
}

@(private)
fill_direct :: proc(p: ^Write_Plan, arguments: string, allocator: mem.Allocator) -> Fault {
	only_id := p.op.fixed != "" || p.op.http == .Delete
	body: Sink
	body.b.buf.allocator = allocator
	put(&body, "{")
	id_raw: string
	id_seen := false
	written := false
	at := 1
	for {
		name, value, more := members_next(arguments, &at)
		if !more {break}
		if p.op.id != "" && name == p.op.id {
			if id_seen {return bad_argument("input")}
			id_seen = true
			id_raw = value
			continue
		}
		if only_id {return bad_argument("argument")}
		if written {put(&body, ",")}
		put(&body, `"`, name, `":`, value)
		written = true
	}
	put(&body, "}")
	id: string
	if p.op.id != "" {
		f: Fault
		id, f = id_of(id_raw, p.op.id)
		if f.status != .Ok {return f}
	}
	path: Sink
	path.b.buf.allocator = allocator
	for i in 0 ..< len(p.op.path) {
		if p.op.path[i] == '*' {
			put(&path, id)
		} else {
			put(&path, p.op.path[i:i + 1])
		}
	}
	if path.failed || body.failed {return fault_of(.Memory)}
	p.path = sink_text(&path)
	switch {
	case p.op.http == .Delete: p.body = ""
	case p.op.fixed != "":     p.body = p.op.fixed
	case:                      p.body = sink_text(&body)
	}
	if len(p.body) > MAX_INPUT {return bad_argument("input")}
	return fault_of(.Ok)
}

@(private)
fill_path :: proc(p: ^Write_Plan, arguments: string, allocator: mem.Allocator) -> Fault {
	raw: [2]string
	if f := listed(arguments, {"parentId", "path"}, raw[:]); f.status != .Ok {return f}
	parent, f := id_of(raw[0], "parentId")
	if f.status != .Ok {return f}
	p.parent = parent
	p.titles, f = titles_of(raw[1], 1, MAX_PATH_TITLES, "", allocator)
	return f
}

@(private)
fill_upload :: proc(p: ^Write_Plan, arguments: string, allocator: mem.Allocator) -> Fault {
	raw: [4]string
	if f := listed(arguments, {"path", "filename", "contentType", "kind"}, raw[:]); f.status != .Ok {return f}
	path, f := string_of(raw[0], "path", allocator)
	if f.status != .Ok {return f}
	if path == "" {return bad_argument("path")}
	p.file.path = path
	p.file.filename = last_part(path)
	if raw[1] != "" {
		p.file.filename, f = string_of(raw[1], "filename", allocator)
		if f.status != .Ok {return f}
	}
	if !safe_filename(p.file.filename) {return bad_argument("filename")}
	if raw[2] != "" {
		p.file.content, f = string_of(raw[2], "contentType", allocator)
		if f.status != .Ok {return f}
		if !content_type_ok(p.file.content) {return bad_argument("contentType")}
	}
	if raw[3] != "" {
		p.file.kind, f = string_of(raw[3], "kind", allocator)
		if f.status != .Ok {return f}
		if p.file.kind != "image" && p.file.kind != "file" {return bad_argument("kind")}
	}
	return fault_of(.Ok)
}

@(private)
fill_publish :: proc(p: ^Write_Plan, arguments: string, allocator: mem.Allocator) -> Fault {
	if f := checkpoint_input(p, arguments, allocator); f.status != .Ok || p.checkpoint.present {return f}
	raw: [5]string
	if f := listed(arguments, {"children", "pageId", "parentId", "title", "path"}, raw[:]); f.status != .Ok {return f}
	// An empty string means absent, as in the Rust version.
	for &value in raw[1:4] {
		if value == `""` {value = ""}
	}
	if !strings.has_prefix(raw[0], "[") {return bad_argument("children")}
	p.children = raw[0]
	f: Fault
	if raw[1] != "" {
		if raw[2] != "" || raw[3] != "" || raw[4] != "" {return bad_argument("argument")}
		p.page, f = id_of(raw[1], "pageId")
		if f.status != .Ok {return f}
	} else {
		p.parent, f = id_of(raw[2], "parentId")
		if f.status != .Ok {return f}
		title: string
		title, f = title_of(raw[3], "title", allocator)
		if f.status != .Ok {return f}
		p.titles, f = titles_of(raw[4], 0, MAX_PATH_TITLES - 1, title, allocator)
		if f.status != .Ok {return f}
	}
	return tree_build(&p.tree, p.children, false, allocator)
}
