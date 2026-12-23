package gmail

// Pure targets and projections for the profile, labels, thread get, threads
// list and attachment get reads. Every target carries a field mask so the
// provider sends only what a route projects. Every response is untrusted. It is
// checked for duplicate keys and depth before it is decoded, then reduced to
// the selected fields. Nothing here does I/O.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private)
mask_target :: proc(b: ^strings.Builder, mask: string) {
	strings.write_string(b, "fields=")
	encode_query_value(b, mask)
}

profile_target :: proc(allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, "profile?")
	mask_target(&b, "messagesTotal,threadsTotal")
	return strings.to_string(b)
}

labels_target :: proc(allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, "labels?")
	mask_target(&b, "labels(id,name)")
	return strings.to_string(b)
}

thread_target :: proc(id: string, allocator: mem.Allocator) -> (target: string, ok: bool) {
	if !valid_id(id) {return "", false}
	b := strings.builder_make(allocator)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, "threads/")
	strings.write_string(&b, id)
	strings.write_string(&b, "?format=minimal&")
	mask_target(&b, "id,messages(id,threadId)")
	return strings.to_string(b), true
}

threads_target :: proc(first: int, after, q: string, has_q: bool, allocator: mem.Allocator) -> (target: string, ok: bool) {
	if first < 1 || first > MAX_FIRST || len(after) > MAX_TEXT || len(q) > MAX_TEXT {return "", false}
	b := strings.builder_make(allocator)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, "threads?maxResults=")
	strings.write_int(&b, first)
	if len(after) > 0 {
		strings.write_string(&b, "&pageToken=")
		encode_query_value(&b, after)
	}
	if has_q {
		strings.write_string(&b, "&q=")
		encode_query_value(&b, q)
	}
	strings.write_byte(&b, '&')
	mask_target(&b, "threads(id),nextPageToken")
	return strings.to_string(b), true
}

attachment_target :: proc(message, id: string, allocator: mem.Allocator) -> (target: string, ok: bool) {
	if !valid_id(message) || !valid_id(id) {return "", false}
	b := strings.builder_make(allocator)
	strings.write_string(&b, API_PREFIX)
	strings.write_string(&b, "messages/")
	strings.write_string(&b, message)
	strings.write_string(&b, "/attachments/")
	strings.write_string(&b, id)
	strings.write_byte(&b, '?')
	mask_target(&b, "size,data")
	return strings.to_string(b), true
}

// keys_unique rejects any object that repeats a key. The scan is bounded by the
// body and the nesting limit. A key with an escape is refused because two
// spellings could name one key. Strings are skipped with escapes honored.
@(private)
keys_unique :: proc(body: []u8) -> bool {
	Frame :: struct {
		is_obj:   bool,
		want_key: bool,
	}
	frames: [MAX_JSON_DEPTH]Frame
	seen: [MAX_JSON_DEPTH]map[string]struct {}
	n := 0
	i := 0
	for i < len(body) {
		switch body[i] {
		case '"':
			start := i + 1
			i += 1
			for i < len(body) && body[i] != '"' {
				if body[i] == '\\' {i += 1}
				i += 1
			}
			if i >= len(body) {return false}
			if n > 0 && frames[n - 1].is_obj && frames[n - 1].want_key {
				key := body[start:i]
				for c in key {
					if c == '\\' {return false}
				}
				k := transmute(string)key
				if seen[n - 1] == nil {seen[n - 1] = make(map[string]struct {}, context.temp_allocator)}
				if k in seen[n - 1] {return false}
				seen[n - 1][k] = {}
				frames[n - 1].want_key = false
			}
		case '{', '[':
			if n >= MAX_JSON_DEPTH {return false}
			obj := body[i] == '{'
			frames[n] = Frame{obj, obj}
			if obj && seen[n] != nil {clear(&seen[n])}
			n += 1
		case '}', ']':
			if n == 0 {return false}
			n -= 1
		case ',':
			if n > 0 && frames[n - 1].is_obj {frames[n - 1].want_key = true}
		}
		i += 1
	}
	return n == 0
}

@(private)
int_field :: proc(o: json.Object, name: string, max: int) -> (n: int, ok: bool) {
	v, found := o[name]
	if !found {return 0, false}
	i, is_int := v.(json.Integer)
	if !is_int || i < 0 || i > i64(max) {return 0, false}
	return int(i), true
}

// next_token reads an optional continuation. It borrows from the parsed value.
// A present but empty or oversized token is invalid.
@(private)
next_token :: proc(o: json.Object) -> (next: string, ok: bool) {
	token, has := o["nextPageToken"]
	if !has {return "", true}
	t, is_str := token.(json.String)
	if !is_str || len(t) == 0 || len(t) > MAX_TEXT {return "", false}
	return string(t), true
}

@(private)
write_next :: proc(out: ^strings.Builder, next: string) {
	if len(next) == 0 {return}
	strings.write_string(out, ",\"nextPageToken\":")
	write_json_string(out, next)
}

@(private)
write_count_pair :: proc(out: ^strings.Builder, name: string, n: int) {
	strings.write_byte(out, '"')
	strings.write_string(out, name)
	strings.write_string(out, "\":")
	strings.write_int(out, n)
}

// project_profile keeps the two counts and nothing else.
project_profile :: proc(body: []u8, out: ^strings.Builder) -> Status {
	if len(body) > MAX_LIST_BODY {return .Limit}
	value, o, ok := parse_object(body, MAX_LIST_BODY, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	messages, ok_m := int_field(o, "messagesTotal", MAX_COUNT)
	threads, ok_t := int_field(o, "threadsTotal", MAX_COUNT)
	if !ok_m || !ok_t {return .Bad_Response}
	strings.write_byte(out, '{')
	write_count_pair(out, "messagesTotal", messages)
	strings.write_byte(out, ',')
	write_count_pair(out, "threadsTotal", threads)
	strings.write_byte(out, '}')
	return .Ok
}

// project_labels keeps label ids and names. An absent list means no labels.
// Ids must be unique.
project_labels :: proc(body: []u8, out: ^strings.Builder) -> Status {
	if len(body) > MAX_LIST_BODY {return .Limit}
	value, o, ok := parse_object(body, MAX_LIST_BODY, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	arr: json.Array
	if list, has := o["labels"]; has {
		a, is_arr := list.(json.Array)
		if !is_arr {return .Bad_Response}
		if len(a) > MAX_LABELS {return .Limit}
		arr = a
	}
	seen := make(map[string]struct {}, context.temp_allocator)
	for item in arr {
		lo, is_obj := item.(json.Object)
		if !is_obj {return .Bad_Response}
		id, ok_id := string_field(lo, "id")
		name, ok_name := string_field(lo, "name")
		if !ok_id || !ok_name || !valid_id(id) {return .Bad_Response}
		if len(name) == 0 || len(name) > MAX_LABEL_NAME || !utf8.valid_string(name) {return .Bad_Response}
		if id in seen {return .Bad_Response}
		seen[id] = {}
	}
	strings.write_string(out, "{\"labels\":[")
	for item, i in arr {
		lo := item.(json.Object)
		id, _ := string_field(lo, "id")
		name, _ := string_field(lo, "name")
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, "{\"id\":")
		write_json_string(out, id)
		strings.write_string(out, ",\"name\":")
		write_json_string(out, name)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]}")
	return .Ok
}

// project_thread checks the thread identity and that every member message
// names this thread. Message ids must be unique.
project_thread :: proc(body: []u8, want_id: string, out: ^strings.Builder) -> Status {
	if len(body) > MAX_LIST_BODY {return .Limit}
	value, o, ok := parse_object(body, MAX_LIST_BODY, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	id, ok_id := string_field(o, "id")
	if !ok_id || id != want_id || !valid_id(id) {return .Bad_Response}
	list, has := o["messages"]
	arr, is_arr := list.(json.Array)
	if !has || !is_arr || len(arr) == 0 {return .Bad_Response}
	if len(arr) > MAX_THREAD_MESSAGES {return .Limit}
	seen := make(map[string]struct {}, context.temp_allocator)
	for item in arr {
		mo, is_obj := item.(json.Object)
		if !is_obj {return .Bad_Response}
		mid, ok_mid := string_field(mo, "id")
		parent, ok_parent := string_field(mo, "threadId")
		if !ok_mid || !ok_parent || !valid_id(mid) || parent != id {return .Bad_Response}
		if mid in seen {return .Bad_Response}
		seen[mid] = {}
	}
	strings.write_string(out, "{\"id\":")
	write_json_string(out, id)
	strings.write_string(out, ",\"messages\":[")
	for item, i in arr {
		mid, _ := string_field(item.(json.Object), "id")
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, "{\"id\":")
		write_json_string(out, mid)
		strings.write_string(out, ",\"threadId\":")
		write_json_string(out, id)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]}")
	return .Ok
}

// project_threads reads one page of thread references.
project_threads :: proc(body: []u8, max_items: int, out: ^strings.Builder) -> Status {
	if len(body) > MAX_LIST_BODY {return .Limit}
	value, o, ok := parse_object(body, MAX_LIST_BODY, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	next, tok_ok := next_token(o)
	if !tok_ok {return .Bad_Response}
	arr: json.Array
	if list, has := o["threads"]; has {
		a, is_arr := list.(json.Array)
		if !is_arr || len(a) > max_items {return .Bad_Response}
		arr = a
	}
	seen := make(map[string]struct {}, context.temp_allocator)
	for item in arr {
		to, is_obj := item.(json.Object)
		if !is_obj {return .Bad_Response}
		id, ok_id := string_field(to, "id")
		if !ok_id || !valid_id(id) || id in seen {return .Bad_Response}
		seen[id] = {}
	}
	strings.write_string(out, "{\"threads\":[")
	for item, i in arr {
		id, _ := string_field(item.(json.Object), "id")
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, "{\"id\":")
		write_json_string(out, id)
		strings.write_byte(out, '}')
	}
	strings.write_byte(out, ']')
	write_next(out, next)
	strings.write_byte(out, '}')
	return .Ok
}

// base64url_decoded_len checks the alphabet, the optional padding and the
// length without decoding. It returns the size the data would decode to.
@(private)
base64url_decoded_len :: proc(s: string) -> (n: int, ok: bool) {
	l := len(s)
	pad := 0
	for l > 0 && s[l - 1] == '=' && pad < 2 {
		l -= 1
		pad += 1
	}
	if pad > 0 && (l + pad) % 4 != 0 {return 0, false}
	for c in transmute([]u8)s[:l] {
		ok_c := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
		if !ok_c {return 0, false}
	}
	// A single trailing sextet cannot encode a whole byte.
	tail := [4]int{0, -1, 1, 2}
	extra := tail[l % 4]
	if extra < 0 {return 0, false}
	return l / 4 * 3 + extra, true
}

// project_attachment checks the envelope of one message-bound attachment. The
// data must be base64url and decode to exactly the stated size, which may not
// exceed the inspection cap. The bytes are never exported. Only the identity
// and the size are returned.
project_attachment :: proc(body: []u8, message, id: string, out: ^strings.Builder) -> Status {
	if len(body) > MAX_ENVELOPE {return .Limit}
	value, o, ok := parse_object(body, MAX_ENVELOPE, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	size, ok_size := int_field(o, "size", MAX_COUNT)
	data, ok_data := string_field(o, "data")
	if !ok_size || !ok_data {return .Bad_Response}
	if size > MAX_ATTACHMENT {return .Limit}
	decoded, ok_b64 := base64url_decoded_len(data)
	if !ok_b64 || decoded != size {return .Bad_Response}
	strings.write_string(out, "{\"messageId\":")
	write_json_string(out, message)
	strings.write_string(out, ",\"id\":")
	write_json_string(out, id)
	strings.write_byte(out, ',')
	write_count_pair(out, "size", size)
	strings.write_byte(out, '}')
	return .Ok
}
