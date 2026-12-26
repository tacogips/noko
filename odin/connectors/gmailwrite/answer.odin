// What an answer of Gmail means, and the selected fields that are printed.
// Answers are untrusted data: each is checked as a whole before anything is
// written. Nothing here does I/O.
package connector_gmailwrite

import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"
import gmail "../gmail"
import transport "../transport"

Outcome :: enum u8 {
	Refused,
	Accepted,
	Unknown,
}

// What a write did. code and delivery are those of the transport; a successful
// exchange has code None and then only the status counts.
outcome_of :: proc(code: transport.Code, status: int, d: transport.Delivery) -> Outcome {
	if code != .None {
		switch d {
		case .Not_Sent: return .Refused
		case .Unknown:  return .Unknown
		case .Answered:
		}
	}
	if status >= 200 && status < 300 {return .Accepted}
	if status >= 500 {return .Unknown}
	return .Refused
}

@(private)
MAX_LABEL_IDS :: 5000

@(private)
valid_value_text :: proc(s: string) -> bool {
	return len(s) <= MAX_ANSWER && utf8.valid_string(s)
}

// The fields of a message object. The strings borrow from the parsed value.
@(private)
Message_Fields :: struct {
	id, thread, snippet:              string,
	labels:                           json.Array,
	payload:                          json.Object,
	has_thread, has_snippet:          bool,
	has_labels, has_payload:          bool,
}

@(private)
message_fields :: proc(o: json.Object) -> (m: Message_Fields, ok: bool) {
	id, has_id := gmail.string_field(o, "id")
	if !has_id || !gmail.valid_id(id) {return {}, false}
	m.id = id
	thread, has_thread, thread_ok := gmail.optional_string(o, "threadId")
	snippet, has_snippet, snippet_ok := gmail.optional_string(o, "snippet")
	if !thread_ok || !snippet_ok || (has_thread && !gmail.valid_id(thread)) || !valid_value_text(snippet) {return {}, false}
	m.thread, m.has_thread = thread, has_thread
	m.snippet, m.has_snippet = snippet, has_snippet
	if value, has := o["labelIds"]; has {
		labels, is_array := value.(json.Array)
		if !is_array || len(labels) > MAX_LABEL_IDS {return {}, false}
		for label in labels {
			text, is_string := label.(json.String)
			if !is_string || !gmail.valid_id(string(text)) {return {}, false}
		}
		m.labels, m.has_labels = labels, true
	}
	if value, has := o["payload"]; has {
		payload, is_object := value.(json.Object)
		if !is_object {return {}, false}
		if list, has_headers := payload["headers"]; has_headers {
			headers, is_array := list.(json.Array)
			if !is_array {return {}, false}
			for item in headers {
				h, is_header := item.(json.Object)
				if !is_header {return {}, false}
				name, has_name := gmail.string_field(h, "name")
				text, has_value := gmail.string_field(h, "value")
				if !has_name || !has_value || !valid_value_text(name) || !valid_value_text(text) {return {}, false}
			}
		}
		m.payload, m.has_payload = payload, true
	}
	return m, true
}

@(private)
write_member :: proc(out: ^strings.Builder, name, value: string, comma: bool) {
	if comma {strings.write_byte(out, ',')}
	strings.write_byte(out, '"')
	strings.write_string(out, name)
	strings.write_string(out, "\":")
	gmail.write_json_string(out, value)
}

@(private)
write_labels :: proc(out: ^strings.Builder, m: Message_Fields) {
	if !m.has_labels {return}
	strings.write_string(out, ",\"labelIds\":[")
	for label, i in m.labels {
		if i > 0 {strings.write_byte(out, ',')}
		gmail.write_json_string(out, string(label.(json.String)))
	}
	strings.write_byte(out, ']')
}

@(private)
PRINTED_HEADERS := [?]string{"From", "To", "Cc", "Bcc", "Subject", "Date", "In-Reply-To", "References"}

@(private)
printed_header :: proc(name: string) -> bool {
	for wanted in PRINTED_HEADERS {
		if strings.equal_fold(name, wanted) {return true}
	}
	return false
}

// {"id","threadId","labelIds",("snippet","payload")} of a checked message.
@(private)
write_message :: proc(out: ^strings.Builder, m: Message_Fields, full: bool) {
	strings.write_byte(out, '{')
	write_member(out, "id", m.id, false)
	if m.has_thread {write_member(out, "threadId", m.thread, true)}
	write_labels(out, m)
	if full && m.has_snippet {write_member(out, "snippet", m.snippet, true)}
	if full && m.has_payload {
		strings.write_string(out, ",\"payload\":{\"headers\":[")
		written := 0
		if list, has := m.payload["headers"]; has {
			for item in list.(json.Array) {
				h := item.(json.Object)
				name, _ := gmail.string_field(h, "name")
				if !printed_header(name) {continue}
				value, _ := gmail.string_field(h, "value")
				if written > 0 {strings.write_byte(out, ',')}
				written += 1
				strings.write_byte(out, '{')
				write_member(out, "name", name, false)
				write_member(out, "value", value, true)
				strings.write_byte(out, '}')
			}
		}
		strings.write_string(out, "]}")
	}
	strings.write_byte(out, '}')
}

// A draft object with a checked message, when it has one.
@(private)
draft_fields :: proc(o: json.Object) -> (id: string, m: Message_Fields, has_message, ok: bool) {
	text, has_id := gmail.string_field(o, "id")
	if !has_id || !gmail.valid_id(text) {return "", {}, false, false}
	if value, has := o["message"]; has {
		inner, is_object := value.(json.Object)
		if !is_object {return "", {}, false, false}
		fields, fine := message_fields(inner)
		if !fine {return "", {}, false, false}
		return text, fields, true, true
	}
	return text, {}, false, true
}

// {"drafts":[{"id","message":{"id","threadId"}}],"nextPageToken",
// "resultSizeEstimate"}
project_drafts :: proc(body: []u8, max_items: int, out: ^strings.Builder) -> gmail.Status {
	if len(body) > MAX_ANSWER {return .Limit}
	value, o, ok := gmail.parse_object(body, MAX_ANSWER, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	next, token_ok := gmail.next_token(o)
	if !token_ok {return .Bad_Response}
	estimate := 0
	has_estimate := "resultSizeEstimate" in o
	if has_estimate {
		n, fine := gmail.int_field(o, "resultSizeEstimate", gmail.MAX_COUNT)
		if !fine {return .Bad_Response}
		estimate = n
	}
	items: json.Array
	if list, has := o["drafts"]; has {
		array, is_array := list.(json.Array)
		if !is_array || len(array) > max_items {return .Bad_Response}
		items = array
	}
	seen := make(map[string]struct {}, context.temp_allocator)
	for item in items {
		draft, is_object := item.(json.Object)
		if !is_object {return .Bad_Response}
		id, _, _, fine := draft_fields(draft)
		if !fine {return .Bad_Response}
		if st := gmail.add_id(&seen, id); st != .Ok {return st}
	}
	strings.write_string(out, "{\"drafts\":[")
	for item, i in items {
		id, m, has_message, _ := draft_fields(item.(json.Object))
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_byte(out, '{')
		write_member(out, "id", id, false)
		if has_message {
			strings.write_string(out, ",\"message\":{")
			write_member(out, "id", m.id, false)
			if m.has_thread {write_member(out, "threadId", m.thread, true)}
			strings.write_byte(out, '}')
		}
		strings.write_byte(out, '}')
	}
	strings.write_byte(out, ']')
	gmail.write_next(out, next)
	if has_estimate {
		strings.write_byte(out, ',')
		gmail.write_count_pair(out, "resultSizeEstimate", estimate)
	}
	strings.write_byte(out, '}')
	return .Ok
}

// {"id","message":{"id","threadId","labelIds","snippet","payload":{"headers"}}}
project_draft :: proc(body: []u8, want_id: string, out: ^strings.Builder) -> gmail.Status {
	if len(body) > MAX_ANSWER {return .Limit}
	value, o, ok := gmail.parse_object(body, MAX_ANSWER, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	id, m, has_message, fine := draft_fields(o)
	if !fine || id != want_id {return .Bad_Response}
	strings.write_byte(out, '{')
	write_member(out, "id", id, false)
	if has_message {
		strings.write_string(out, ",\"message\":")
		write_message(out, m, true)
	}
	strings.write_byte(out, '}')
	return .Ok
}

// The answer of an accepted write: a draft, or the sent message. want_id, when
// set, is the draft that was changed: a receipt for another one is refused.
project_change :: proc(body: []u8, draft: bool, out: ^strings.Builder, want_id := "") -> gmail.Status {
	if len(body) > MAX_ANSWER {return .Limit}
	value, o, ok := gmail.parse_object(body, MAX_ANSWER, context.temp_allocator)
	if !ok {return .Bad_Response}
	defer json.destroy_value(value, context.temp_allocator)
	if !draft {
		m, fine := message_fields(o)
		if !fine {return .Bad_Response}
		write_message(out, m, false)
		return .Ok
	}
	id, m, has_message, fine := draft_fields(o)
	if !fine || (want_id != "" && id != want_id) {return .Bad_Response}
	strings.write_byte(out, '{')
	write_member(out, "id", id, false)
	if has_message {
		strings.write_string(out, ",\"message\":")
		write_message(out, m, false)
	}
	strings.write_byte(out, '}')
	return .Ok
}
