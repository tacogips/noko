package homeassistant

import "core:encoding/json"
import "core:io"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode"
import fp "../../flowplan"

MAX_RESULT_BYTES :: 65_536

@(private)
Json_Output :: struct {
	bytes: []u8,
	used: int,
}

@(private)
json_write :: proc(ctx: rawptr, mode: io.Stream_Mode, data: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
	if mode != .Write {return 0, .Unsupported}
	buffer := (^Json_Output)(ctx)
	if len(data) > len(buffer.bytes)-buffer.used {return 0, .Short_Write}
	buffer.used += copy(buffer.bytes[buffer.used:], data)
	return i64(len(data)), .None
}

@(private)
encode_json :: proc(value: json.Value, dst: []u8, a: mem.Allocator) -> (int, bool) {
	context.allocator, context.temp_allocator = a, a
	buffer := Json_Output{bytes = dst}
	err := json.marshal_to_writer({json_write, &buffer}, value, {sort_maps_by_key = true})
	if err != nil || buffer.used == 0 {return 0, false}
	return buffer.used, true
}

@(private)
redact_text :: proc(text, token: string, a: mem.Allocator) -> (string, bool) {
	if !strings.contains(text, token) {return text, true}
	safe, allocated := strings.replace_all(text, token, "[REDACTED]", a)
	if !allocated || strings.contains(safe, token) {return "", false}
	return safe, true
}

// Before changing object keys, build a fresh map so a collision can never
// discard another field. All input and rebuilt containers live in the arena.
@(private)
redact :: proc(value: json.Value, token: string, a: mem.Allocator) -> (json.Value, bool) {
	#partial switch x in value {
	case string:
		text, ok := redact_text(x, token, a)
		return text, ok
	case json.Object:
		clean := make(json.Object, allocator = a)
		for key, child in x {
			safe_key, valid_key := redact_text(key, token, a)
			if !valid_key {return nil, false}
			safe_child, valid_child := redact(child, token, a)
			if !valid_child {return nil, false}
			if !insert(&clean, safe_key, safe_child) {return nil, false}
		}
		return clean, true
	case json.Array:
		for &child in x {
			safe, ok := redact(child, token, a)
			if !ok {return nil, false}
			child = safe
		}
	}
	return value, true
}

@(private)
insert :: proc(obj: ^json.Object, key: string, value: json.Value) -> bool {
	_, dst, added, err := map_entry(obj, key)
	if err != nil || !added {return false}
	dst^ = value
	return true
}

@(private)
entity_of :: proc(row: json.Value) -> string {
	obj, ok := row.(json.Object)
	if !ok {return ""}
	id, _ := obj["entity_id"].(string)
	return id
}

@(private)
filtered_states :: proc(
	value: json.Value, view: fp.Home_View, req: ^Prepared, grant: ^Grant,
	rows: ^[MAX_STATES]json.Value,
) -> (matched, count: int, ok: bool) {
	states, array := value.(json.Array)
	if !array {return 0, 0, false}
	limit := int(view.limit) if view.operation == .States else MAX_STATES
	for row in states {
		id := entity_of(row)
		if id == "" || !slice.contains(grant.entities[:grant.entity_count], id) {continue}
		if req.ids.specified && view.operation == .States &&
		   !slice.contains(req.ids.items[:req.ids.count], id) {continue}
		if view.operation == .States && view.domain != "" &&
		   !(len(id) > len(view.domain) && id[len(view.domain)] == '.' && strings.has_prefix(id, view.domain)) {
			continue
		}
		matched += 1
		if count < limit {
			rows[count] = row
			count += 1
		}
	}
	return matched, count, true
}

@(private)
result_json :: proc(
	answer: json.Value, view: fp.Home_View, req: ^Prepared, grant: ^Grant, token: string,
	out: []u8, a: mem.Allocator,
) -> (int, bool) {
	value, clean := redact(answer, token, a)
	if !clean {return 0, false}
	names := fp.HOME_OPERATION_NAMES
	flags := make(json.Object, allocator = a)
	result := make(json.Object, allocator = a)
	if !insert(&flags, "always", true) ||
	   !insert(&result, "operation", names[view.operation]) {return 0, false}
	label: [70]u8
	copy(label[:], "state_")
	rows: [MAX_STATES]json.Value
	kept := make(json.Array, allocator = a)
	switch view.operation {
	case .Invalid: return 0, false
	case .State:
		if entity_of(value) != view.entity_id ||
		   !insert(&result, "entityId", view.entity_id) ||
		   !insert(&result, "state", value) {return 0, false}
		obj := value.(json.Object)
		state, text := obj["state"].(string)
		if text && state != "" {
			n := len("state_")
			for c in state {
				if n == len(label) {break}
				if c == 'İ' {
					label[n] = 'i'
					n += 1
					if n < len(label) {label[n] = '_'; n += 1}
					continue
				}
				lower := unicode.to_lower(c)
				label[n] = u8(lower) if lower >= 'a' && lower <= 'z' ||
				                        lower >= '0' && lower <= '9' || lower == '_' else '_'
				n += 1
			}
			if !insert(&flags, string(label[:n]), true) {return 0, false}
		}
	case .States, .Service:
		matched, count, ok := filtered_states(value, view, req, grant, &rows)
		if !ok {return 0, false}
		n, err := append(&kept, ..rows[:count])
		if err != nil || n != count {return 0, false}
		if view.operation == .States {
			if !insert(&result, "matched", json.Integer(matched)) ||
			   !insert(&result, "count", json.Integer(count)) ||
			   !insert(&result, "truncated", matched > count) ||
			   !insert(&result, "states", kept) {return 0, false}
		} else {
			request := make(json.Object, allocator = a)
			if !insert(&request, "domain", view.domain) ||
			   !insert(&request, "service", view.service) ||
			   !insert(&request, "body", req.body) ||
			   !insert(&result, "request", request) ||
			   !insert(&result, "changedCount", json.Integer(matched)) ||
			   !insert(&result, "changedStates", kept) {return 0, false}
		}
	case .Config:
		if !insert(&result, "config", value) {return 0, false}
	}
	payload := make(json.Object, allocator = a)
	envelope := make(json.Object, allocator = a)
	if !insert(&payload, "homeAssistant", result) ||
	   view.context_json != "" && !insert(&payload, "context", req.context_value) ||
	   !insert(&envelope, "when", flags) ||
	   !insert(&envelope, "payload", payload) {return 0, false}
	safe, valid := redact(envelope, token, a)
	if !valid {return 0, false}
	n, encoded := encode_json(safe, out[:min(len(out), MAX_RESULT_BYTES)], a)
	if !encoded || strings.contains(string(out[:n]), token) {return 0, false}
	return n, true
}

