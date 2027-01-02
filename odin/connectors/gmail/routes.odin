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

// The targets are written out with their field masks already encoded, so a
// target without an id needs no memory and one with an id is one checked
// allocation: it is whole or absent. Fields are printed in mask order.
PROFILE_TARGET :: API_PREFIX + "profile?fields=emailAddress%2CmessagesTotal%2CthreadsTotal%2ChistoryId"
LABELS_TARGET :: API_PREFIX + "labels?fields=labels%28id%2Cname%2Ctype%2CmessageListVisibility%2ClabelListVisibility%2Ccolor%28textColor%2CbackgroundColor%29%29"
@(private)
THREAD_QUERY :: "?format=minimal&fields=id%2ChistoryId%2Csnippet%2Cmessages%28id%2CthreadId%2Csnippet%29"
@(private)
ATTACHMENT_QUERY :: "?fields=size%2Cdata"
@(private)
THREADS_MASK :: "threads(id,snippet,historyId),nextPageToken,resultSizeEstimate"

// The parts as one target. Storage, with no target, without memory.
@(private)
join_target :: proc(parts: []string, allocator: mem.Allocator) -> (target: string, st: Status) {
	made, err := strings.concatenate(parts, allocator)
	if err != nil {return "", .Storage}
	return made, .Ok
}

// Invalid for an id that may not enter a path.
thread_target :: proc(id: string, allocator: mem.Allocator) -> (target: string, st: Status) {
	if !valid_id(id) {return "", .Invalid}
	return join_target({API_PREFIX, "threads/", id, THREAD_QUERY}, allocator)
}

threads_target :: proc(first: int, after, q: string, has_q: bool, allocator: mem.Allocator) -> (target: string, st: Status) {
	return list_page_target("threads", first, after, q, has_q, THREADS_MASK, allocator)
}

attachment_target :: proc(message, id: string, allocator: mem.Allocator) -> (target: string, st: Status) {
	// id is a provider attachment id, or "p." and a part id in a collection.
	if !valid_id(message) || !valid_attachment_id(id) {return "", .Invalid}
	return join_target({API_PREFIX, "messages/", message, "/attachments/", id, ATTACHMENT_QUERY}, allocator)
}

// Preflight runs made by this thread. Tests read it.
@(private, thread_local)
preflights: int

// keys_unique is the one preflight of parse_object. It rejects nesting beyond
// MAX_JSON_DEPTH, a delimiter that does not close its own opener and any object
// that repeats a key. The scan is bounded by the body and the nesting limit. A
// key with an escape is refused because two spellings could name one key.
// Strings are skipped with escapes honored. A key that cannot be recorded for
// lack of memory refuses the body.
@(private)
keys_unique :: proc(body: []u8) -> bool {
	when ODIN_TEST {preflights += 1}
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
				if _, err := map_insert(&seen[n - 1], k, struct {}{}); err != nil {return false}
				frames[n - 1].want_key = false
			}
		case '{', '[':
			if n >= MAX_JSON_DEPTH {return false}
			obj := body[i] == '{'
			frames[n] = Frame{obj, obj}
			if obj && seen[n] != nil {clear(&seen[n])}
			n += 1
		case '}', ']':
			if n == 0 || frames[n - 1].is_obj != (body[i] == '}') {return false}
			n -= 1
		case ',':
			if n > 0 && frames[n - 1].is_obj {frames[n - 1].want_key = true}
		}
		i += 1
	}
	return n == 0
}

int_field :: proc(o: json.Object, name: string, max: int) -> (n: int, ok: bool) {
	v, found := o[name]
	if !found {return 0, false}
	i, is_int := v.(json.Integer)
	if !is_int || i < 0 || i > i64(max) {return 0, false}
	return int(i), true
}

// next_token reads an optional continuation. It borrows from the parsed value.
// Absent is the end. A present value must be one that --after accepts, so that
// a published or stored token can always be given back.
next_token :: proc(o: json.Object) -> (next: string, ok: bool) {
	token, has := o["nextPageToken"]
	if !has {return "", true}
	t, is_str := token.(json.String)
	if !is_str || !valid_text(string(t)) {return "", false}
	return string(t), true
}

write_next :: proc(out: ^strings.Builder, next: string) {
	if len(next) == 0 {return}
	strings.write_string(out, ",\"nextPageToken\":")
	write_json_string(out, next)
}

write_count_pair :: proc(out: ^strings.Builder, name: string, n: int) {
	strings.write_byte(out, '"')
	strings.write_string(out, name)
	strings.write_string(out, "\":")
	strings.write_int(out, n)
}

// The profile fields that the reads and the mailbox check use. The strings
// borrow from the parsed value.
Profile :: struct {
	address:     string,
	messages:    int,
	threads:     int,
	history:     string,
	has_address: bool,
	has_history: bool,
}

// 1 to 20 decimal digits, the text of an unsigned 64 bit history id.
@(private)
valid_history :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 20 {return false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return false}
	}
	return true
}

// 3 to 254 printable ASCII bytes with exactly one @.
@(private)
valid_address :: proc(s: string) -> bool {
	if len(s) < 3 || len(s) > 254 {return false}
	at := 0
	for c in transmute([]u8)s {
		if c < 0x21 || c > 0x7e {return false}
		if c == '@' {at += 1}
	}
	return at == 1
}

// A label type or visibility word.
@(private)
valid_word :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 64 {return false}
	for c in transmute([]u8)s {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_') {return false}
	}
	return true
}

// "#" and six hexadecimal digits.
@(private)
valid_colour :: proc(s: string) -> bool {
	if len(s) != 7 || s[0] != '#' {return false}
	for c in transmute([]u8)s[1:] {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {return false}
	}
	return true
}

@(private)
valid_snippet :: proc(s: string) -> bool {
	return len(s) <= MAX_LIST_BODY && utf8.valid_string(s)
}

// The two counts are required. The address and the history id may be absent
// and are refused when they are present and malformed.
profile_fields :: proc(o: json.Object) -> (p: Profile, st: Status) {
	messages, ok_m := int_field(o, "messagesTotal", MAX_COUNT)
	threads, ok_t := int_field(o, "threadsTotal", MAX_COUNT)
	address, has_address, ok_a := optional_string(o, "emailAddress")
	history, has_history, ok_h := optional_string(o, "historyId")
	if !ok_m || !ok_t || !ok_a || !ok_h {return {}, .Bad_Response}
	if has_address && !valid_address(address) {return {}, .Bad_Response}
	if has_history && !valid_history(history) {return {}, .Bad_Response}
	return Profile{address = address, messages = messages, threads = threads, history = history, has_address = has_address, has_history = has_history}, .Ok
}

// ,"name":"value" for a field that is present. The object is not empty here.
@(private)
write_optional :: proc(out: ^strings.Builder, name, value: string, present: bool) {
	if !present {return}
	strings.write_string(out, ",\"")
	strings.write_string(out, name)
	strings.write_string(out, "\":")
	write_json_string(out, value)
}

// project_profile keeps the four selected fields.
project_profile :: proc(body: []u8, out: ^strings.Builder) -> Status {
	if len(body) > MAX_LIST_BODY {return .Limit}
	value, o, ok := parse_object(body, MAX_LIST_BODY, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	p, st := profile_fields(o)
	if st != .Ok {return st}
	strings.write_byte(out, '{')
	if p.has_address {
		strings.write_string(out, "\"emailAddress\":")
		write_json_string(out, p.address)
		strings.write_byte(out, ',')
	}
	write_count_pair(out, "messagesTotal", p.messages)
	strings.write_byte(out, ',')
	write_count_pair(out, "threadsTotal", p.threads)
	write_optional(out, "historyId", p.history, p.has_history)
	strings.write_byte(out, '}')
	return .Ok
}

@(private)
Label :: struct {
	id, name:                      string,
	kind, message_list, label_list: string,
	text, background:              string,
	has_kind, has_message_list:    bool,
	has_label_list, has_color:     bool,
	has_text, has_background:      bool,
}

// One label, borrowed from the parsed value. Present optional values must be
// valid. A color without either value is no color.
@(private)
label_fields :: proc(o: json.Object) -> (l: Label, ok: bool) {
	id, ok_id := string_field(o, "id")
	name, ok_name := string_field(o, "name")
	if !ok_id || !ok_name || !valid_id(id) {return {}, false}
	if len(name) == 0 || len(name) > MAX_LABEL_NAME || !utf8.valid_string(name) {return {}, false}
	l.id, l.name = id, name
	ok_kind, ok_message, ok_list: bool
	l.kind, l.has_kind, ok_kind = optional_string(o, "type")
	l.message_list, l.has_message_list, ok_message = optional_string(o, "messageListVisibility")
	l.label_list, l.has_label_list, ok_list = optional_string(o, "labelListVisibility")
	if !ok_kind || !ok_message || !ok_list {return {}, false}
	if l.has_kind && !valid_word(l.kind) {return {}, false}
	if l.has_message_list && !valid_word(l.message_list) {return {}, false}
	if l.has_label_list && !valid_word(l.label_list) {return {}, false}
	if v, has := o["color"]; has {
		co, is_obj := v.(json.Object)
		if !is_obj {return {}, false}
		ok_text, ok_back: bool
		l.text, l.has_text, ok_text = optional_string(co, "textColor")
		l.background, l.has_background, ok_back = optional_string(co, "backgroundColor")
		if !ok_text || !ok_back {return {}, false}
		if l.has_text && !valid_colour(l.text) {return {}, false}
		if l.has_background && !valid_colour(l.background) {return {}, false}
		l.has_color = l.has_text || l.has_background
	}
	return l, true
}

@(private)
write_label :: proc(out: ^strings.Builder, l: Label) {
	strings.write_string(out, "{\"id\":")
	write_json_string(out, l.id)
	strings.write_string(out, ",\"name\":")
	write_json_string(out, l.name)
	write_optional(out, "type", l.kind, l.has_kind)
	write_optional(out, "messageListVisibility", l.message_list, l.has_message_list)
	write_optional(out, "labelListVisibility", l.label_list, l.has_label_list)
	if l.has_color {
		strings.write_string(out, ",\"color\":{")
		if l.has_text {
			strings.write_string(out, "\"textColor\":")
			write_json_string(out, l.text)
			if l.has_background {strings.write_byte(out, ',')}
		}
		if l.has_background {
			strings.write_string(out, "\"backgroundColor\":")
			write_json_string(out, l.background)
		}
		strings.write_byte(out, '}')
	}
	strings.write_byte(out, '}')
}

// Records one id of an answer in its set of ids. Bad_Response when it is there
// already, Storage when the set cannot keep it: a forgotten id would let a
// repeat through.
add_id :: proc(seen: ^map[string]struct {}, id: string) -> Status {
	if id in seen^ {return .Bad_Response}
	if _, err := map_insert(seen, id, struct {}{}); err != nil {return .Storage}
	return .Ok
}

// project_labels keeps the selected label fields. An absent list means no
// labels. Ids must be unique. The whole list is checked before any is written.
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
		l, valid := label_fields(lo)
		if !valid {return .Bad_Response}
		if st := add_id(&seen, l.id); st != .Ok {return st}
	}
	strings.write_string(out, "{\"labels\":[")
	for item, i in arr {
		l, _ := label_fields(item.(json.Object))
		if i > 0 {strings.write_byte(out, ',')}
		write_label(out, l)
	}
	strings.write_string(out, "]}")
	return .Ok
}

// The history id and snippet of a thread or message. Both may be absent.
@(private)
Extras :: struct {
	history, snippet:         string,
	has_history, has_snippet: bool,
}

@(private)
extra_fields :: proc(o: json.Object, with_history: bool) -> (e: Extras, ok: bool) {
	ok_s: bool
	e.snippet, e.has_snippet, ok_s = optional_string(o, "snippet")
	if !ok_s || (e.has_snippet && !valid_snippet(e.snippet)) {return {}, false}
	if with_history {
		ok_h: bool
		e.history, e.has_history, ok_h = optional_string(o, "historyId")
		if !ok_h || (e.has_history && !valid_history(e.history)) {return {}, false}
	}
	return e, true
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
	head, head_ok := extra_fields(o, true)
	if !head_ok {return .Bad_Response}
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
		if _, fine := extra_fields(mo, false); !fine {return .Bad_Response}
		if st := add_id(&seen, mid); st != .Ok {return st}
	}
	strings.write_string(out, "{\"id\":")
	write_json_string(out, id)
	write_optional(out, "historyId", head.history, head.has_history)
	write_optional(out, "snippet", head.snippet, head.has_snippet)
	strings.write_string(out, ",\"messages\":[")
	for item, i in arr {
		mo := item.(json.Object)
		mid, _ := string_field(mo, "id")
		e, _ := extra_fields(mo, false)
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, "{\"id\":")
		write_json_string(out, mid)
		strings.write_string(out, ",\"threadId\":")
		write_json_string(out, id)
		write_optional(out, "snippet", e.snippet, e.has_snippet)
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
	estimate := 0
	has_estimate := "resultSizeEstimate" in o
	if has_estimate {
		n, fine := int_field(o, "resultSizeEstimate", MAX_COUNT)
		if !fine {return .Bad_Response}
		estimate = n
	}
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
		if !ok_id || !valid_id(id) {return .Bad_Response}
		if _, fine := extra_fields(to, true); !fine {return .Bad_Response}
		if st := add_id(&seen, id); st != .Ok {return st}
	}
	strings.write_string(out, "{\"threads\":[")
	for item, i in arr {
		to := item.(json.Object)
		id, _ := string_field(to, "id")
		e, _ := extra_fields(to, true)
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, "{\"id\":")
		write_json_string(out, id)
		write_optional(out, "snippet", e.snippet, e.has_snippet)
		write_optional(out, "historyId", e.history, e.has_history)
		strings.write_byte(out, '}')
	}
	strings.write_byte(out, ']')
	write_next(out, next)
	if has_estimate {
		strings.write_byte(out, ',')
		write_count_pair(out, "resultSizeEstimate", estimate)
	}
	strings.write_byte(out, '}')
	return .Ok
}

// reason_of_body names why the provider refused. Only the exact reason words of
// error.errors[] and error.details[] count, so prose that quotes a word does
// not. A body that is over the cap or not sound JSON names no reason. The body
// is never printed or kept.
reason_of_body :: proc(status: int, body: []u8) -> Reason {
	if status == 429 {return .Rate}
	value, o, ok := parse_object(body, MAX_ERROR_BODY, context.temp_allocator)
	if !ok {return .None}
	defer json.destroy_value(value, context.temp_allocator)
	error, is_obj := o["error"].(json.Object)
	if !is_obj {return .None}
	found: bit_set[Reason]
	for name in ([]string{"errors", "details"}) {
		list, _ := error[name].(json.Array)
		for item in list {
			entry, _ := item.(json.Object)
			word, _ := string_field(entry, "reason")
			switch word {
			case "rateLimitExceeded", "userRateLimitExceeded", "dailyLimitExceeded", "quotaExceeded":
				found += {.Rate}
			case "accessNotConfigured", "SERVICE_DISABLED":
				found += {.Api_Disabled}
			case "insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT":
				found += {.Scope}
			}
		}
	}
	// A limit is named before a disabled API, and that before a missing scope.
	for reason in ([]Reason{.Rate, .Api_Disabled, .Scope}) {
		if reason in found {return reason}
	}
	return .None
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
	return base64url_length(s[:l], pad)
}

// The one length rule of base64url: text followed by pad "=" signs. Padding is
// optional; where there is any it completes the last group of four.
@(private)
base64url_length :: proc(text: string, pad: int) -> (n: int, ok: bool) {
	l := len(text)
	if pad < 0 || pad > 2 || (pad > 0 && (l + pad) % 4 != 0) {return 0, false}
	for c in transmute([]u8)text {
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
