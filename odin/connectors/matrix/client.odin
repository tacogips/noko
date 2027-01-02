package connector_matrix

import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import http "../../../vendor/odin-http-client/odin/http"
import sp "../../specialist"
import secret "../secret"
import transport "../transport"

SERVICE :: "matrix"
TIMELINE_LIMIT :: 50
BODY_CHARACTERS :: 32768
LONG_POLL_MS :: 25_000
MAX_POSITION :: 4096

@(private)
SYNC_BODY_LIMIT :: 16 * 1024 * 1024
@(private)
SEND_BODY_LIMIT :: 1024 * 1024

// The exchange of poll_with and send_with. Tests pass a fake.
@(private)
Perform :: #type proc(c: ^transport.Client, r: transport.Request) -> (transport.Response, transport.Failure)

// Everything is borrowed.
Session :: struct {
	config: ^Config,
	client: ^transport.Client,
	token:  secret.Secret,
	cancel: ^transport.Cancel,
}

Event :: struct {
	id, sender, thread, body: string,
}

// Temporary allocator.
Page :: struct {
	next:    string,
	events:  []Event, // room order
	limited: bool, // the server left out older messages
}

Poll_End :: enum u8 {
	Page,
	Retry,
	Halt,
	Cancelled,
}

Poll_Report :: struct {
	end:           Poll_End,
	status:        int,
	code:          transport.Code,
	retry_after_s: i64, // -1 if none
}

Send_Report :: struct {
	outcome:       sp.Send_Outcome,
	receipt:       string, // temporary allocator
	status:        int,
	code:          transport.Code,
	retry_after_s: i64,
}

// Every URL and body is built in one temporary allocation of its full size, so
// no later write can grow it and be cut short by a failed allocation.

@(private)
text_builder :: proc(size: int) -> (strings.Builder, bool) {
	b, failed := strings.builder_make_len_cap(0, size, context.temp_allocator)
	return b, failed == nil
}

// One percent encoded path segment or query value: 1 to limit bytes without
// control characters.
@(private)
encodable :: proc(value: string, limit: int) -> bool {
	return len(value) > 0 && len(value) <= limit && no_control(value)
}

@(private)
unreserved :: proc(c: u8) -> bool {
	switch c {
	case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~':
		return true
	}
	return false
}

@(private)
encoded_size :: proc(value: string) -> int {
	size := len(value)
	for i in 0 ..< len(value) {
		if !unreserved(value[i]) {size += 2}
	}
	return size
}

// b has room for encoded_size(value).
@(private)
percent_write :: proc(b: ^strings.Builder, value: string) {
	digits := "0123456789ABCDEF"
	for i in 0 ..< len(value) {
		c := value[i]
		if unreserved(c) {
			strings.write_byte(b, c)
		} else {
			strings.write_byte(b, '%')
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 0xf])
		}
	}
}

@(private)
json_size :: proc(text: string) -> int {
	size := 2 // the quotes
	for i in 0 ..< len(text) {
		switch text[i] {
		case '"', '\\', '\n', '\r', '\t':
			size += 2
		case:
			size += 6 if text[i] < 0x20 else 1
		}
	}
	return size
}

// b has room for json_size(text).
@(private)
json_string :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"', '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, digits[c >> 4])
				strings.write_byte(b, digits[c & 0xf])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

// The most digits of an int.
@(private = "file")
INT_DIGITS :: 20

@(private = "file")
FILTER_HEAD :: `{"account_data":{"types":[]},"presence":{"types":[]},"room":{"account_data":{"types":[]},"ephemeral":{"types":[]},"rooms":[`
@(private = "file")
FILTER_MIDDLE :: `],"state":{"types":[]},"timeline":{"limit":`
@(private = "file")
FILTER_TAIL :: `,"types":["m.room.message"]}}}`

// The sync filter: this room and its messages only.
@(private)
filter :: proc(room: string) -> (string, bool) {
	b, made := text_builder(len(FILTER_HEAD) + json_size(room) + len(FILTER_MIDDLE) + INT_DIGITS + len(FILTER_TAIL))
	if !made {return "", false}
	strings.write_string(&b, FILTER_HEAD)
	json_string(&b, room)
	strings.write_string(&b, FILTER_MIDDLE)
	strings.write_int(&b, TIMELINE_LIMIT)
	strings.write_string(&b, FILTER_TAIL)
	return strings.to_string(b), true
}

// Percent encodes one path segment or query value of 1 to 512 bytes without
// control characters. Nothing is written for any other value, or when b cannot
// grow to hold the whole encoded value. value may borrow b.
encode :: proc(b: ^strings.Builder, value: string) -> bool {
	if !encodable(value, MAX_FIELD) {return false}
	added := encoded_size(value)
	if added > max(int) - len(b.buf) {return false}
	// Growth may move the buffer that value borrows, so a copy is read instead.
	// encodable bounds the length.
	stable: [MAX_FIELD]u8
	source := string(stable[:copy(stable[:], value)])
	if reserve(&b.buf, len(b.buf) + added) != nil {return false}
	percent_write(b, source)
	return true
}

// Temporary allocator. An empty since asks for the first page. False for a value
// that cannot be sent and when the URL could not be built.
sync_url :: proc(c: ^Config, since: string, wait_ms: int) -> (string, bool) {
	url, code := sync_url_checked(c, since, wait_ms)
	return url, code == .None
}

// The longest request target of a GET: the HTTP client bounds the whole line
// "GET <target> HTTP/1.1\r\n".
@(private)
TARGET_LIMIT :: http.MAX_LINE_BYTES - len("GET ") - len(" HTTP/1.1\r\n")

// sync_url, telling the two failures apart: Invalid_Request for a value that
// cannot be sent and Memory when the URL could not be built.
@(private)
sync_url_checked :: proc(c: ^Config, since: string, wait_ms: int) -> (string, transport.Code) {
	url, _, code := sync_url_sized(c, since, wait_ms)
	return url, code
}

@(private = "file")
decimal_digits :: proc(value: int) -> int {
	count := 1
	for rest := value; rest >= 10; rest /= 10 {count += 1}
	return count
}

// sync_url_checked, also giving position_room: the longest encoded position
// that a following request can carry, whether it waits or not. c.base is
// "https://", c.host and the base path.
@(private = "file")
sync_url_sized :: proc(c: ^Config, since: string, wait_ms: int) -> (url: string, position_room: int, code: transport.Code) {
	if wait_ms < 0 || (since != "" && !encodable(since, MAX_POSITION)) {return "", 0, .Invalid_Request}
	wanted, filtered := filter(c.room)
	if !filtered {return "", 0, .Memory}
	// The filter is longer than one field, and its length is bounded by the room.
	if !encodable(wanted, 4 * MAX_POSITION) {return "", 0, .Invalid_Request}
	PATH :: "/_matrix/client/v3/sync?timeout="
	FILTER_PARAMETER :: "&filter="
	SINCE_PARAMETER :: "&since="
	wanted_size := encoded_size(wanted)
	since_size := len(SINCE_PARAMETER) + encoded_size(since) if since != "" else 0
	// The target without the timeout and the position.
	fixed := len(c.base) - len("https://") - len(c.host) + len(PATH) + len(FILTER_PARAMETER) + wanted_size
	if fixed + decimal_digits(wait_ms) + since_size > TARGET_LIMIT {return "", 0, .Invalid_Request}
	position_room = TARGET_LIMIT - fixed - decimal_digits(max(wait_ms, LONG_POLL_MS)) - len(SINCE_PARAMETER)
	b, made := text_builder(len(c.base) + len(PATH) + INT_DIGITS + len(FILTER_PARAMETER) + wanted_size + since_size)
	if !made {return "", 0, .Memory}
	strings.write_string(&b, c.base)
	strings.write_string(&b, PATH)
	strings.write_int(&b, wait_ms)
	strings.write_string(&b, FILTER_PARAMETER)
	percent_write(&b, wanted)
	if since != "" {
		strings.write_string(&b, SINCE_PARAMETER)
		percent_write(&b, since)
	}
	return strings.to_string(b), position_room, .None
}

// Temporary allocator. False as for sync_url.
send_url :: proc(c: ^Config, txn: string) -> (string, bool) {
	url, code := send_url_checked(c, txn)
	return url, code == .None
}

// Codes as for sync_url_checked.
@(private)
send_url_checked :: proc(c: ^Config, txn: string) -> (string, transport.Code) {
	if !encodable(c.room, MAX_FIELD) || !encodable(txn, MAX_FIELD) {return "", .Invalid_Request}
	ROOMS :: "/_matrix/client/v3/rooms/"
	SEND :: "/send/m.room.message/"
	b, made := text_builder(len(c.base) + len(ROOMS) + encoded_size(c.room) + len(SEND) + encoded_size(txn))
	if !made {return "", .Memory}
	strings.write_string(&b, c.base)
	strings.write_string(&b, ROOMS)
	percent_write(&b, c.room)
	strings.write_string(&b, SEND)
	percent_write(&b, txn)
	return strings.to_string(b), .None
}

// Temporary allocator. A notice, so that another bot does not answer it. Empty,
// never cut short, when it could not be built.
send_body :: proc(thread, text: string) -> string {
	body, _ := send_body_checked(thread, text)
	return body
}

// send_body, telling a failed build apart.
@(private)
send_body_checked :: proc(thread, text: string) -> (string, bool) {
	HEAD :: `{"body":`
	NOTICE :: `,"msgtype":"m.notice"`
	RELATION :: `,"m.relates_to":{"event_id":`
	RELATION_END :: `,"rel_type":"m.thread"}`
	size := len(HEAD) + json_size(text) + len(NOTICE) + 1
	if thread != "" {size += len(RELATION) + json_size(thread) + len(RELATION_END)}
	b, made := text_builder(size)
	if !made {return "", false}
	strings.write_string(&b, HEAD)
	json_string(&b, text)
	strings.write_string(&b, NOTICE)
	if thread != "" {
		strings.write_string(&b, RELATION)
		json_string(&b, thread)
		strings.write_string(&b, RELATION_END)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b), true
}

// A text member of 1 to 512 bytes without control characters.
@(private = "file")
identifier :: proc(object: json.Object, key: string) -> (string, bool) {
	value, found := object[key].(json.String)
	text := string(value)
	if !found || len(text) == 0 || len(text) > MAX_FIELD || !no_control(text) {return "", false}
	return text, true
}

@(private = "file")
text_is :: proc(object: json.Object, key, want: string) -> bool {
	value, found := object[key].(json.String)
	return found && string(value) == want
}

// Cuts after limit characters of valid UTF-8. Borrowed.
@(private = "file")
first_characters :: proc(text: string, limit: int) -> string {
	count := 0
	for i in 0 ..< len(text) {
		if text[i] & 0xc0 == 0x80 {continue}
		if count == limit {return text[:i]}
		count += 1
	}
	return text
}

// The message of one timeline entry. False for everything that must not become
// a job: other types, own messages, notices, edits and empty or binary text.
@(private = "file")
event_of :: proc(value: json.Value, user: string) -> (out: Event, ok: bool) {
	entry := value.(json.Object) or_return
	if !text_is(entry, "type", "m.room.message") {return {}, false}
	out.id = identifier(entry, "event_id") or_return
	out.sender = identifier(entry, "sender") or_return
	if out.sender == user {return {}, false}
	content := entry["content"].(json.Object) or_return
	body := content["body"].(json.String) or_return
	text := string(body)
	if strings.trim_space(text) == "" || strings.index_byte(text, 0) >= 0 {return {}, false}
	if text_is(content, "msgtype", "m.notice") {return {}, false}
	if relation, related := content["m.relates_to"].(json.Object); related {
		if text_is(relation, "rel_type", "m.replace") {return {}, false}
		if text_is(relation, "rel_type", "m.thread") {
			if root, has_root := identifier(relation, "event_id"); has_root {out.thread = root}
		}
	}
	out.body = first_characters(text, BODY_CHARACTERS)
	return out, true
}

// A member that may be absent. One that is present with any other type, null
// included, is not ok: reading it as absent would pass over what it holds.
@(private = "file")
optional :: proc(object: json.Object, key: string, $T: typeid) -> (value: T, present, ok: bool) {
	raw, found := object[key]
	if !found {return value, false, true}
	value, ok = raw.(T)
	return value, ok, ok
}

// Reads one sync answer for room. user is the sender whose messages are
// ignored. Every text of the page is in the temporary allocator.
page_parse :: proc(body: []u8, room, user: string) -> (Page, bool) {
	text := string(body)
	if !utf8.valid_string(text) {return {}, false}
	value, parse_error := json.parse_string(text, .JSON, true, context.temp_allocator)
	if parse_error != .None {return {}, false}
	document, is_object := value.(json.Object)
	if !is_object {return {}, false}
	next, has_next := document["next_batch"].(json.String)
	if !has_next || len(next) == 0 || len(next) > MAX_POSITION || !no_control(string(next)) {return {}, false}
	page := Page{next = string(next)}
	rooms, has_rooms, rooms_ok := optional(document, "rooms", json.Object)
	if !has_rooms {
		if !rooms_ok {return {}, false}
		return page, true
	}
	joined, has_joined, joined_ok := optional(rooms, "join", json.Object)
	if !has_joined {
		if !joined_ok {return {}, false}
		return page, true
	}
	section, has_section, section_ok := optional(joined, room, json.Object)
	if !has_section {
		if !section_ok {return {}, false}
		return page, true
	}
	timeline, has_timeline, timeline_ok := optional(section, "timeline", json.Object)
	if !has_timeline {
		if !timeline_ok {return {}, false}
		return page, true
	}
	limited, _, limited_ok := optional(timeline, "limited", json.Boolean)
	if !limited_ok {return {}, false}
	page.limited = bool(limited)
	entries, has_entries, entries_ok := optional(timeline, "events", json.Array)
	if !has_entries {
		if !entries_ok {return {}, false}
		return page, true
	}
	events, failed := make([dynamic]Event, 0, len(entries), context.temp_allocator)
	if failed != nil {return {}, false}
	for entry in entries {
		if event, taken := event_of(entry, user); taken {append(&events, event)}
	}
	page.events = events[:]
	return page, true
}

// The event id of a send answer. Temporary allocator.
receipt_parse :: proc(body: []u8) -> (string, bool) {
	text := string(body)
	if !utf8.valid_string(text) {return "", false}
	value, parse_error := json.parse_string(text, .JSON, true, context.temp_allocator)
	if parse_error != .None {return "", false}
	document, is_object := value.(json.Object)
	if !is_object {return "", false}
	receipt, found := document["event_id"].(json.String)
	id := string(receipt)
	if !found || len(id) < 2 || len(id) > MAX_FIELD || id[0] != '$' {return "", false}
	for c in id {
		if c <= 0x20 || c == 0x7f || strings.is_space(c) {return "", false}
	}
	return id, true
}

// Retry-After of 1 to 9 digits in seconds, else -1.
@(private)
retry_after_seconds :: proc(value: string) -> i64 {
	if len(value) == 0 || len(value) > 9 {return -1}
	seconds: i64
	for i in 0 ..< len(value) {
		if value[i] < '0' || value[i] > '9' {return -1}
		seconds = seconds * 10 + i64(value[i] - '0')
	}
	return seconds
}

@(private)
retryable_status :: proc(status: int) -> bool {
	return status == 408 || status == 425 || status == 429 || (status >= 500 && status < 600)
}

@(private)
credential :: proc(s: ^Session) -> transport.Credential {
	return {host = s.config.host, header = "Authorization", prefix = "Bearer ", value = s.token}
}

// One sync request. since is empty for the first page.
poll :: proc(s: ^Session, since: string, wait_ms: int) -> (Page, Poll_Report) {
	return poll_with(s, since, wait_ms, transport.perform)
}

@(private)
poll_with :: proc(s: ^Session, since: string, wait_ms: int, exchange: Perform) -> (Page, Poll_Report) {
	report := Poll_Report{end = .Halt, retry_after_s = -1}
	url, position_room, built := sync_url_sized(s.config, since, wait_ms)
	if built != .None {
		report.code = built
		if built == .Memory {report.end = .Retry}
		return {}, report
	}
	limits := transport.default_limits()
	limits.body = SYNC_BODY_LIMIT
	limits.idle = 30 * time.Second
	limits.head = 40 * time.Second
	limits.total = 60 * time.Second
	if wait_ms == 0 {limits.head, limits.total = 30 * time.Second, 30 * time.Second}
	headers := [?]http.Field{{"Accept", "application/json"}}
	response, failure := exchange(s.client, transport.Request {
		method     = .GET,
		url        = url,
		headers    = headers[:],
		credential = credential(s),
		limits     = limits,
		cancel     = s.cancel,
	})
	defer transport.response_destroy(&response)
	if failure.code != .None {
		report.code, report.status = failure.code, failure.status
		#partial switch failure.code {
		case .Host_Refused, .Address_Refused, .Invalid_Request, .Unsupported:
			report.end = .Halt
		case .Cancelled:
			report.end = .Cancelled
		case:
			report.end = .Retry
		}
		return {}, report
	}
	report.status = response.status
	if response.status >= 200 && response.status < 300 {
		// The page copies what it keeps, so the response may be destroyed.
		page, good := page_parse(response.body, s.config.room, s.config.user)
		// A position that the next request could not carry is never saved: the
		// same one is asked again.
		if !good || encoded_size(page.next) > position_room {
			report.end = .Retry
			return {}, report
		}
		report.end = .Page
		return page, report
	}
	if retryable_status(response.status) {
		report.end = .Retry
		if after, found := transport.header(&response, "retry-after"); found {report.retry_after_s = retry_after_seconds(after)}
		return {}, report
	}
	report.end = .Halt
	return {}, report
}

// Posts one message under the transaction id txn. Every repeat of a send must
// use the same txn, thread and text.
send :: proc(s: ^Session, txn, thread, text: string) -> Send_Report {
	return send_with(s, txn, thread, text, transport.perform)
}

@(private)
send_with :: proc(s: ^Session, txn, thread, text: string, exchange: Perform) -> Send_Report {
	report := Send_Report{outcome = .Refused, retry_after_s = -1}
	// Nothing has left the machine while these are built, so a memory failure is
	// retried under the same transaction id with the same bytes.
	url, built := send_url_checked(s.config, txn)
	if built == .Invalid_Request {
		report.code = built
		return report
	}
	body, written := send_body_checked(thread, text)
	if built != .None || !written {
		report.outcome, report.code = .Retry, .Memory
		return report
	}
	limits := transport.default_limits()
	limits.body = SEND_BODY_LIMIT
	limits.total = 30 * time.Second
	headers := [?]http.Field{{"Content-Type", "application/json"}, {"Accept", "application/json"}}
	response, failure := exchange(s.client, transport.Request {
		method     = .PUT,
		url        = url,
		headers    = headers[:],
		body       = transmute([]u8)body,
		credential = credential(s),
		limits     = limits,
		cancel     = s.cancel,
	})
	defer transport.response_destroy(&response)
	if failure.code != .None {
		report.code, report.status = failure.code, failure.status
		switch {
		case failure.delivery == .Not_Sent && (failure.code == .Host_Refused || failure.code == .Address_Refused):
			report.outcome = .Halt
		case failure.delivery == .Not_Sent:
			report.outcome = .Retry
		case:
			report.outcome = .Unknown
		}
		return report
	}
	report.status = response.status
	switch {
	case response.status >= 200 && response.status < 300:
		receipt, found := receipt_parse(response.body)
		if !found {
			report.outcome = .Unknown
			return report
		}
		report.outcome, report.receipt = .Sent, receipt
	case response.status == 401:
		report.outcome = .Halt
	case retryable_status(response.status):
		report.outcome = .Retry
		if after, found := transport.header(&response, "retry-after"); found {report.retry_after_s = retry_after_seconds(after)}
	}
	return report
}
