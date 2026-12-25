package gmail

// Pure request shaping and response projection. Responses are untrusted data.
// Only the selected fields survive. Every size is checked before it is used.

import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

API_PREFIX :: "/gmail/v1/users/me/"
MAX_METADATA :: 65536
MAX_LIST_BODY :: 1 << 20
MAX_JSON_DEPTH :: 32
MAX_PAGES :: 100
MAX_REFS :: 1000
MAX_REQUESTS :: 4096
MAX_TEXT_PREFIX :: 256000
MAX_SUMMARY_SCALARS :: 2000
MAX_ATTACHMENT :: 15000000
MAX_ENVELOPE :: 21 * 1024 * 1024
MAX_RESPONSE_TOTAL :: 64 * 1024 * 1024
MAX_OUTPUT :: 1 << 20
MAX_LABELS :: 5000
MAX_THREAD_MESSAGES :: 1000
MAX_LABEL_NAME :: 1024
MAX_COUNT :: (1 << 31) - 1

Message :: struct {
	id:      string,
	thread:  string,
	snippet: string,
}

Ref :: struct {
	id:     string,
	thread: string,
}

@(private)
hex_digit := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'}

@(private)
unreserved_byte :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' || c == '~'
}

// Percent-encode once. Only unreserved bytes pass through.
encode_query_value :: proc(b: ^strings.Builder, s: string) {
	for c in transmute([]u8)s {
		if unreserved_byte(c) {
			strings.write_byte(b, c)
		} else {
			strings.write_byte(b, '%')
			strings.write_byte(b, hex_digit[c >> 4])
			strings.write_byte(b, hex_digit[c & 15])
		}
	}
}

// The bytes that encode_query_value writes for s.
@(private)
encoded_size :: proc "contextless" (s: string) -> (n: int) {
	for i in 0 ..< len(s) {
		n += 1 if unreserved_byte(s[i]) else 3
	}
	return
}

// Exact target for one metadata read. The id has been validated.
message_target :: proc(id: string, allocator: mem.Allocator) -> (target: string, ok: bool) {
	if !valid_id(id) {return "", false}
	b := strings.builder_make(allocator)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, "messages/")
	strings.write_string(&b, id)
	strings.write_string(&b, "?format=metadata&fields=")
	encode_query_value(&b, "id,threadId,snippet")
	return strings.to_string(b), true
}

// The target of one list page: maxResults, pageToken, q and the field mask of
// the route, each encoded once. Absent values are omitted. The exact size is
// allocated before anything is written, so a target is whole or absent: a
// shorter query could otherwise be sent for the collection of the longer one.
list_page_target :: proc(resource: string, first: int, after, q: string, has_q: bool, mask: string, allocator: mem.Allocator) -> (target: string, st: Status) {
	if first < 1 || first > MAX_FIRST || len(after) > MAX_TEXT || len(q) > MAX_TEXT {return "", .Invalid}
	digits: [8]u8
	number := strconv.write_int(digits[:], i64(first), 10)
	size := len(API_PREFIX) + len(resource) + len("?maxResults=") + len(number) + len("&fields=") + encoded_size(mask)
	if len(after) > 0 {size += len("&pageToken=") + encoded_size(after)}
	if has_q {size += len("&q=") + encoded_size(q)}
	made, err := make([]u8, size, allocator)
	if err != nil {return "", .Storage}
	// The builder cannot grow, so a wrong size shows in its length.
	b := strings.builder_from_bytes(made)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, resource)
	strings.write_string(&b, "?maxResults=")
	strings.write_string(&b, number)
	if len(after) > 0 {
		strings.write_string(&b, "&pageToken=")
		encode_query_value(&b, after)
	}
	if has_q {
		strings.write_string(&b, "&q=")
		encode_query_value(&b, q)
	}
	strings.write_string(&b, "&fields=")
	encode_query_value(&b, mask)
	if strings.builder_len(b) != size {
		delete(made, allocator)
		return "", .Storage
	}
	return string(made), .Ok
}

// Exact target for one list page of messages. first, after and q map to
// maxResults, pageToken and q.
list_target :: proc(first: int, after, q: string, has_q: bool, allocator: mem.Allocator) -> (target: string, st: Status) {
	return list_page_target("messages", first, after, q, has_q, "messages(id,threadId),nextPageToken", allocator)
}

@(private)
depth_ok :: proc(body: []u8) -> bool {
	depth, max_depth := 0, 0
	in_string, escaped := false, false
	for c in body {
		if in_string {
			if escaped {escaped = false} else if c == '\\' {escaped = true} else if c == '"' {in_string = false}
			continue
		}
		switch c {
		case '"':
			in_string = true
		case '{', '[':
			depth += 1
			max_depth = max(max_depth, depth)
		case '}', ']':
			depth -= 1
		}
	}
	return max_depth <= MAX_JSON_DEPTH && depth == 0
}

parse_object :: proc(body: []u8, cap: int, allocator: mem.Allocator) -> (v: json.Value, obj: json.Object, ok: bool) {
	if len(body) == 0 || len(body) > cap || !depth_ok(body) || !keys_unique(body) {return nil, nil, false}
	value, err := json.parse(body, .JSON, true, allocator)
	if err != .None {
		json.destroy_value(value, allocator)
		return nil, nil, false
	}
	o, is_obj := value.(json.Object)
	if !is_obj {
		json.destroy_value(value, allocator)
		return nil, nil, false
	}
	return value, o, true
}

string_field :: proc(o: json.Object, name: string) -> (s: string, ok: bool) {
	v, found := o[name]
	if !found {return "", false}
	str, is_str := v.(json.String)
	if !is_str {return "", false}
	return string(str), true
}

// An absent field reads as "" with found false. A present value that is not a
// string is refused.
optional_string :: proc(o: json.Object, name: string) -> (s: string, found, ok: bool) {
	v, has := o[name]
	if !has {return "", false, true}
	str, is_str := v.(json.String)
	if !is_str {return "", true, false}
	return string(str), true, true
}

// project_message accepts one metadata response for the requested id. It drops
// every unselected field and returns copies owned by the allocator.
project_message :: proc(body: []u8, want_id: string, allocator: mem.Allocator) -> (m: Message, st: Status) {
	if len(body) > MAX_METADATA {return {}, .Limit}
	tmp := context.temp_allocator
	value, o, ok := parse_object(body, MAX_METADATA, tmp)
	if !ok {return {}, .Bad_Response}
	defer json.destroy_value(value, tmp)
	return message_fields(o, want_id, allocator)
}

// message_fields reads the three selected fields of a parsed message object.
@(private)
message_fields :: proc(o: json.Object, want_id: string, allocator: mem.Allocator) -> (m: Message, st: Status) {
	id, ok_id := string_field(o, "id")
	thread, ok_thread := string_field(o, "threadId")
	// The provider may leave out an empty snippet.
	snippet, _, ok_snippet := optional_string(o, "snippet")
	if !ok_id || !ok_thread || !ok_snippet {return {}, .Bad_Response}
	if id != want_id || !valid_id(thread) || len(snippet) > MAX_METADATA || !utf8.valid_string(snippet) {return {}, .Bad_Response}
	ok: bool
	if m.id, ok = clone_checked(id, allocator); !ok {return {}, .Storage}
	if m.thread, ok = clone_checked(thread, allocator); !ok {
		message_destroy(&m, allocator)
		return {}, .Storage
	}
	if m.snippet, ok = clone_checked(snippet, allocator); !ok {
		message_destroy(&m, allocator)
		return {}, .Storage
	}
	return m, .Ok
}

message_destroy :: proc(m: ^Message, allocator: mem.Allocator) {
	delete(m.id, allocator)
	delete(m.thread, allocator)
	delete(m.snippet, allocator)
	m^ = {}
}

// project_refs reads one list page. next is empty when the scan ends. A
// token that next_token refuses is invalid. Duplicate ids inside one page are kept
// out by the caller through page_commit.
project_refs :: proc(body: []u8, max_items: int, allocator: mem.Allocator) -> (refs: [dynamic]Ref, next: string, st: Status) {
	tmp := context.temp_allocator
	value, o, ok := parse_object(body, MAX_LIST_BODY, tmp)
	if !ok {return nil, "", .Bad_Response}
	defer json.destroy_value(value, tmp)
	made, merr := make([dynamic]Ref, 0, 0, allocator)
	if merr != nil {return nil, "", .Storage}
	refs = made
	token, token_ok := next_token(o)
	if !token_ok {
		delete(refs)
		return nil, "", .Bad_Response
	}
	// The token borrows from the parsed value, which ends with this procedure.
	cloned: bool
	if next, cloned = clone_checked(token, allocator); !cloned {
		delete(refs)
		return nil, "", .Storage
	}
	fail :: proc(refs: ^[dynamic]Ref, next: string, allocator: mem.Allocator) {
		for r in refs {
			delete(r.id, allocator)
			delete(r.thread, allocator)
		}
		delete(refs^)
		delete(next, allocator)
	}
	if list, has := o["messages"]; has {
		arr, is_arr := list.(json.Array)
		if !is_arr || len(arr) > max_items {
			fail(&refs, next, allocator)
			return nil, "", .Bad_Response
		}
		for item in arr {
			ro, is_obj := item.(json.Object)
			if !is_obj {
				fail(&refs, next, allocator)
				return nil, "", .Bad_Response
			}
			id, ok_id := string_field(ro, "id")
			thread, ok_thread := string_field(ro, "threadId")
			if !ok_id || !ok_thread || !valid_id(id) || !valid_id(thread) {
				fail(&refs, next, allocator)
				return nil, "", .Bad_Response
			}
			rid, rid_ok := clone_checked(id, allocator)
			rth, rth_ok := clone_checked(thread, allocator)
			if !rid_ok || !rth_ok {
				delete(rid, allocator)
				delete(rth, allocator)
				fail(&refs, next, allocator)
				return nil, "", .Storage
			}
			if _, aerr := append(&refs, Ref{rid, rth}); aerr != nil {
				delete(rid, allocator)
				delete(rth, allocator)
				fail(&refs, next, allocator)
				return nil, "", .Storage
			}
		}
	}
	return refs, next, .Ok
}

refs_destroy :: proc(refs: ^[dynamic]Ref, next: string, allocator: mem.Allocator) {
	for r in refs {
		delete(r.id, allocator)
		delete(r.thread, allocator)
	}
	delete(refs^)
	delete(next, allocator)
	refs^ = nil
}

// Stable JSON string escape. Output is ASCII safe for control bytes only.
write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, hex_digit[c >> 4])
				strings.write_byte(b, hex_digit[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

message_json :: proc(b: ^strings.Builder, m: Message) {
	strings.write_string(b, "{\"id\":")
	write_json_string(b, m.id)
	strings.write_string(b, ",\"threadId\":")
	write_json_string(b, m.thread)
	strings.write_string(b, ",\"snippet\":")
	write_json_string(b, m.snippet)
	strings.write_byte(b, '}')
}

// Length of the prefix without an incomplete trailing code point.
@(private)
trim_incomplete :: proc(p: []u8) -> int {
	n := len(p)
	back := 0
	for back < 3 && n - back > 0 && (p[n - back - 1] & 0xC0) == 0x80 {back += 1}
	if n - back == 0 {return n}
	lead := p[n - back - 1]
	need := 1
	if lead >= 0xF0 {need = 4} else if lead >= 0xE0 {need = 3} else if lead >= 0xC0 {need = 2}
	if need > back + 1 {return n - back - 1}
	return n
}

// Text attachment summary. Take the first 256000 bytes, drop an incomplete
// trailing code point, replace invalid interior bytes, collapse whitespace and
// cap the result at 2000 Unicode scalars.
text_summary :: proc(data: []u8, allocator: mem.Allocator) -> string {
	s, _ := text_normalize(data, MAX_SUMMARY_SCALARS, allocator)
	return s
}

// text_normalize is the shared pass behind the preview and the category. The
// preview stops at 2000 scalars. The category reads the whole bounded prefix.
// ok is false when the result could not grow.
text_normalize :: proc(data: []u8, max_scalars: int, allocator: mem.Allocator) -> (text: string, ok: bool) #optional_ok {
	n := min(len(data), MAX_TEXT_PREFIX)
	prefix := data[:n]
	prefix = prefix[:trim_incomplete(prefix)]
	b, err := strings.builder_make(allocator)
	if err != nil {return "", false}
	scalars := 0
	pending_space := false
	i := 0
	for i < len(prefix) && scalars < max_scalars {
		r, size := utf8.decode_rune(prefix[i:])
		i += size
		if r == utf8.RUNE_ERROR && size == 1 {r = '�'}
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' || r == '\v' || r == '\f' {
			pending_space = strings.builder_len(b) > 0
			continue
		}
		if pending_space {
			if strings.write_byte(&b, ' ') != 1 {return "", false}
			scalars += 1
			pending_space = false
			if scalars >= max_scalars {break}
		}
		encoded, width := utf8.encode_rune(r)
		if strings.write_bytes(&b, encoded[:width]) != width {return "", false}
		scalars += 1
	}
	return strings.to_string(b), true
}

// Category by precedence: invoice or billing, contract, incident, report.
// Case insensitive. Anything else is text_attachment.
classify_text :: proc(text: string, allocator := context.temp_allocator) -> (category: string, ok: bool) #optional_ok {
	lower, err := strings.to_lower(text, allocator)
	if err != nil {return "", false}
	if strings.contains(lower, "invoice") || strings.contains(lower, "billing") {return "billing", true}
	if strings.contains(lower, "contract") {return "contract", true}
	if strings.contains(lower, "incident") {return "incident_report", true}
	if strings.contains(lower, "report") {return "report", true}
	return "text_attachment", true
}
