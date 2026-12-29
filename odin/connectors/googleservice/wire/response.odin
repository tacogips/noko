// Provider text and arbitrary JSON stay inside the codec. Callers receive
// closed statuses, or independently validated resource identifiers.
package google_service_wire

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "../spec"

Response_Status :: enum u8 {Invalid, Ready, Disabled, Throttled, Denied, Provider_Failure}

classify :: proc(status: int, body: string) -> Response_Status {
	if status >= 200 && status < 300 {return .Ready}
	if status == 429 {return .Throttled}
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if ok {
		fault, has_fault := root["error"].(json.Object)
		if has_fault {
			code, _ := fault["status"].(json.String)
			switch code {
			case "RESOURCE_EXHAUSTED": return .Throttled
			case "UNAUTHENTICATED", "PERMISSION_DENIED":
				if status < 500 {return .Denied}
			}
		}
	}
	if status == 401 || status == 403 {return .Denied}
	return .Provider_Failure
}

service_state :: proc(status: int, body: string) -> Response_Status {
	class := classify(status, body)
	if class != .Ready {return class}
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_STATE_BYTES)
	defer object_close(&doc)
	if !ok {return .Invalid}
	state, _ := root["state"].(json.String)
	switch state {
	case "ENABLED": return .Ready
	case "DISABLED": return .Disabled
	}
	return .Invalid
}

Operation_Status :: enum u8 {Invalid, Pending, Failed, Succeeded}

// The caller has already pinned the full operation name and origin from the
// initial response. Even a successful terminal message must carry that name.
operation_status :: proc(body, expected_name: string) -> Operation_Status {
	if expected_name == "" {return .Invalid}
	doc: Document
	root, ok := object_open(&doc, body, spec.MAX_BODY_BYTES)
	defer object_close(&doc)
	if !ok {return .Invalid}
	name, named := root["name"].(json.String)
	if !named || name != expected_name {return .Invalid}
	done, has_done := root["done"]
	_, has_error := root["error"]
	_, has_response := root["response"]
	terminal := false
	if has_done {
		done_bool, bool_ok := done.(json.Boolean)
		if !bool_ok {return .Invalid}
		terminal = bool(done_bool)
	}
	if !terminal {return .Pending if !has_error && !has_response else .Invalid}
	if has_error == has_response {return .Invalid}
	if has_error {
		_, error_ok := root["error"].(json.Object)
		return .Failed if error_ok else .Invalid
	}
	_, response_ok := root["response"].(json.Object)
	return .Succeeded if response_ok else .Invalid
}

@(private)
Document :: struct {
	bytes: []u8,
	arena: mem.Arena,
}

// Bound parser storage independently of the wire size. Too many small JSON
// structures can exhaust the arena even when the input fits the wire limit.
@(private)
object_open :: proc(doc: ^Document, text: string, limit: int) -> (json.Object, bool) {
	if text == "" || len(text) > limit || !utf8.valid_string(text) ||
	   strings.has_prefix(text, "\ufeff") || !bounded_depth(text) {
		return nil, false
	}
	bytes, err := make([]u8, min(4 * spec.MAX_BODY_BYTES, max(4096, 16 * len(text))))
	if err != nil {return nil, false}
	doc.bytes = bytes
	mem.arena_init(&doc.arena, bytes)
	value, parsed := json.parse(text, .JSON, true, mem.arena_allocator(&doc.arena))
	if parsed != .None {return nil, false}
	return value.(json.Object)
}

@(private)
object_close :: proc(doc: ^Document) {
	if doc.bytes == nil {return}
	mem.zero_explicit(raw_data(doc.bytes), len(doc.bytes))
	delete(doc.bytes)
	doc^ = {}
}

@(private)
bounded_depth :: proc(text: string) -> bool {
	depth := 0
	quoted, escaped := false, false
	for index in 0..<len(text) {
		c := text[index]
		if quoted {
			if escaped {escaped = false; continue}
			if c == '\\' {escaped = true; continue}
			if c == '"' {quoted = false}
			continue
		}
		switch c {
		case '"': quoted = true
		case '{', '[':
			depth += 1
			if depth > spec.MAX_JSON_DEPTH {return false}
		case '}', ']':
			if depth == 0 {return false}
			depth -= 1
		}
	}
	return depth == 0 && !quoted
}
