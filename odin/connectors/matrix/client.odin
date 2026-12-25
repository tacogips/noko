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

@(private)
encode_bounded :: proc(b: ^strings.Builder, value: string, limit: int) -> bool {
	if len(value) == 0 || len(value) > limit || !no_control(value) {return false}
	digits := "0123456789ABCDEF"
	for i in 0 ..< len(value) {
		c := value[i]
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~':
			strings.write_byte(b, c)
		case:
			strings.write_byte(b, '%')
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 0xf])
		}
	}
	return true
}

// Percent encodes one path segment or query value of 1 to 512 bytes without
// control characters. Nothing is written for any other value.
encode :: proc(b: ^strings.Builder, value: string) -> bool {
	return encode_bounded(b, value, MAX_FIELD)
}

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

// The sync filter: this room and its messages only.
@(private)
filter :: proc(room: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"account_data":{"types":[]},"presence":{"types":[]},"room":{"account_data":{"types":[]},"ephemeral":{"types":[]},"rooms":[`)
	json_string(&b, room)
	strings.write_string(&b, `],"state":{"types":[]},"timeline":{"limit":`)
	strings.write_int(&b, TIMELINE_LIMIT)
	strings.write_string(&b, `,"types":["m.room.message"]}}}`)
	return strings.to_string(b)
}

// Temporary allocator. An empty since asks for the first page.
sync_url :: proc(c: ^Config, since: string, wait_ms: int) -> (string, bool) {
	if wait_ms < 0 {return "", false}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, c.base)
	strings.write_string(&b, "/_matrix/client/v3/sync?timeout=")
	strings.write_int(&b, wait_ms)
	strings.write_string(&b, "&filter=")
	// The filter is longer than one field, and its length is bounded by the room.
	if !encode_bounded(&b, filter(c.room), 4 * MAX_POSITION) {return "", false}
	if since != "" {
		strings.write_string(&b, "&since=")
		if !encode_bounded(&b, since, MAX_POSITION) {return "", false}
	}
	return strings.to_string(b), true
}

// Temporary allocator.
send_url :: proc(c: ^Config, txn: string) -> (string, bool) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, c.base)
	strings.write_string(&b, "/_matrix/client/v3/rooms/")
	if !encode(&b, c.room) {return "", false}
	strings.write_string(&b, "/send/m.room.message/")
	if !encode(&b, txn) {return "", false}
	return strings.to_string(b), true
}

// Temporary allocator. A notice, so that another bot does not answer it.
send_body :: proc(thread, text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"body":`)
	json_string(&b, text)
	strings.write_string(&b, `,"msgtype":"m.notice"`)
	if thread != "" {
		strings.write_string(&b, `,"m.relates_to":{"event_id":`)
		json_string(&b, thread)
		strings.write_string(&b, `,"rel_type":"m.thread"}`)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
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
	rooms, has_rooms := document["rooms"].(json.Object)
	if !has_rooms {return page, true}
	joined, has_joined := rooms["join"].(json.Object)
	if !has_joined {return page, true}
	section, has_section := joined[room].(json.Object)
	if !has_section {return page, true}
	timeline, has_timeline := section["timeline"].(json.Object)
	if !has_timeline {return page, true}
	if limited, found := timeline["limited"].(json.Boolean); found {page.limited = bool(limited)}
	entries, has_entries := timeline["events"].(json.Array)
	if !has_entries {return page, true}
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
	report := Poll_Report{end = .Halt, retry_after_s = -1}
	url, valid := sync_url(s.config, since, wait_ms)
	if !valid {
		report.code = .Invalid_Request
		return {}, report
	}
	limits := transport.default_limits()
	limits.body = SYNC_BODY_LIMIT
	limits.idle = 30 * time.Second
	limits.head = 40 * time.Second
	limits.total = 60 * time.Second
	if wait_ms == 0 {limits.head, limits.total = 30 * time.Second, 30 * time.Second}
	headers := [?]http.Field{{"Accept", "application/json"}}
	response, failure := transport.perform(s.client, transport.Request {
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
		if !good {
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
	report := Send_Report{outcome = .Refused, retry_after_s = -1}
	url, valid := send_url(s.config, txn)
	if !valid {
		report.code = .Invalid_Request
		return report
	}
	body := send_body(thread, text)
	limits := transport.default_limits()
	limits.body = SEND_BODY_LIMIT
	limits.total = 30 * time.Second
	headers := [?]http.Field{{"Content-Type", "application/json"}, {"Accept", "application/json"}}
	response, failure := transport.perform(s.client, transport.Request {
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
