package flowplan

import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

Home_Operation :: enum u8 {Invalid, State, States, Config, Service}
HOME_OPERATION_NAMES :: [5]string{"", "state", "states", "config", "service"}
HOME_JSON_LIMIT :: 128 * 1024
HOME_JSON_DEPTH :: 32
HOME_JSON_MEMBERS :: 1024

// Literal operands borrow the plan. Trusted binding fields are zero at compile
// time and are supplied only by the stored-run host.
Home_View :: struct {
	operation: Home_Operation,
	entity_id, domain, service: string,
	entity_ids, target, data, context_json: string, // raw JSON, empty means absent
	timeout_seconds, limit: u32,
	authority: [16]u8,
	workflow_id: string,
	sequence: i64,
	revision, instance, grant_digest: [32]u8,
}

@(private)
Home_Record :: struct {
	operation: Home_Operation,
	entity_id, domain, service: Span,
	entity_ids, target, data, context_json: Span,
	timeout_seconds, limit: u32,
}

home_component :: proc(text: string, limit: int) -> bool {
	if len(text) == 0 || len(text) > limit {return false}
	for i in 0..<len(text) {
		c := text[i]
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') {return false}
	}
	return true
}

home_pair :: proc(text: string, suffix_limit: int) -> bool {
	for i in 0..<len(text) {
		if text[i] == '.' {return home_component(text[:i], 64) && home_component(text[i+1:], suffix_limit)}
	}
	return false
}

@(private)
home_operation :: proc(name: string) -> Home_Operation {
	switch name {
	case "homeassistant.state": return .State
	case "homeassistant.states": return .States
	case "homeassistant.config": return .Config
	case "homeassistant.service": return .Service
	}
	return .Invalid
}

@(private)
home_json_tree :: proc(s: ^Schema, value_token: u32, depth: int) -> bool {
	t := s.tape[value_token]
	if depth > HOME_JSON_DEPTH {return reject(s, value_token, .Count_Limit)}
	switch t.kind {
	case .Object:
		keys: [HOME_JSON_MEMBERS]u32 = ---
		count := 0
		for k := value_token+1; k < t.next; k = s.tape[k+1].next {
			if count == len(keys) {return reject(s, k, .Count_Limit)}
			keys[count] = k
			count += 1
			if !home_json_tree(s, k+1, depth+1) {return false}
		}
		slice.sort_by_with_data(keys[:count], proc(a, b: u32, user_data: rawptr) -> bool {
			s := (^Schema)(user_data)
			return decoded(s, a) < decoded(s, b)
		}, s)
		for i in 1..<count {
			if decoded(s, keys[i-1]) == decoded(s, keys[i]) {
				return reject(s, max(keys[i-1], keys[i]), .Duplicate_Key, min(keys[i-1], keys[i]))
			}
		}
	case .Array:
		for i := value_token+1; i < t.next; i = s.tape[i].next {
			if !home_json_tree(s, i, depth+1) {return false}
		}
	case .Number:
		num := string(s.source[t.start:t.end])
		if strings.contains_any(num, ".eE") {
			value, ok := strconv.parse_f64(num)
			if !ok || math.is_inf(value) || math.is_nan(value) {return reject(s, value_token, .Invalid_Value)}
		} else if _, ok := strconv.parse_i64(num, 10); !ok {
			return reject(s, value_token, .Invalid_Value)
		}
	case .Key, .Text, .True, .False, .Null:
	}
	return true
}

@(private)
home_structured_schema :: proc(s: ^Schema, value: u32) -> bool {
	if value == 0 {return true}
	t := s.tape[value]
	if t.end-t.start > HOME_JSON_LIMIT {return reject(s, value, .Count_Limit)}
	return home_json_tree(s, value, 0)
}

@(private)
home_list_id_syntax :: proc(text: string) -> bool {
	rest := text
	for _ in 0..<500 {
		comma := strings.index_byte(rest, ',')
		if comma < 0 {return home_pair(strings.trim_space(rest), 255)}
		if !home_pair(strings.trim_space(rest[:comma]), 255) {return false}
		rest = rest[comma+1:]
	}
	return false
}

@(private)
schema_home :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	op := home_operation(decoded(s, lookup_member(s, obj, "op")))
	switch op {
	case .Invalid: return reject(s, obj, .Unsupported)
	case .State:
		if !fields(s, obj, {"op", "entityId", "context", "timeoutSeconds"}, 2, &f) {return false}
		id := f.values[1]
		if s.tape[id].kind != .Text {return reject(s, id, .Wrong_Type)}
		if !home_pair(decoded(s, id), 255) {return reject(s, id, .Invalid_Value)}
	case .States:
		if !fields(s, obj, {"op", "context", "timeoutSeconds", "entityIds", "domain", "limit"}, 1, &f) {return false}
		ids, domain, limit := f.values[3], f.values[4], f.values[5]
		if ids != 0 {
			#partial switch s.tape[ids].kind {
			case .Text:
				if !home_list_id_syntax(decoded(s, ids)) {return reject(s, ids, .Invalid_Value)}
			case .Array:
				count := 0
				for i := ids+1; i < s.tape[ids].next; i = s.tape[i].next {
					if s.tape[i].kind != .Text {return reject(s, i, .Wrong_Type)}
					if !home_pair(strings.trim_space(decoded(s, i)), 255) {return reject(s, i, .Invalid_Value)}
					if count == 500 {return reject(s, i, .Count_Limit)}
					count += 1
				}
			case: return reject(s, ids, .Wrong_Type)
			}
			if !home_structured_schema(s, ids) {return false}
		}
		if domain != 0 && !home_component(decoded(s, domain), 64) {
			return reject(s, domain, .Invalid_Value)
		}
		if limit != 0 && !positive(s, limit, 500) {return false}
	case .Config:
		if !fields(s, obj, {"op", "context", "timeoutSeconds"}, 1, &f) {return false}
	case .Service:
		if !fields(s, obj, {"op", "domain", "service", "context", "timeoutSeconds", "target", "data"}, 3, &f) {return false}
		for i in f.values[1:3] {
			if s.tape[i].kind != .Text {return reject(s, i, .Wrong_Type)}
			if !home_component(decoded(s, i), 64) {return reject(s, i, .Invalid_Value)}
		}
		for i in f.values[5:7] {
			if i != 0 && s.tape[i].kind != .Object && s.tape[i].kind != .Null {
				return reject(s, i, .Wrong_Type)
			}
			if !home_structured_schema(s, i) {return false}
		}
	}
	timeout := lookup_member(s, obj, "timeoutSeconds")
	return (timeout == 0 || positive(s, timeout, 120)) &&
		home_structured_schema(s, lookup_member(s, obj, "context"))
}

@(private)
home_raw_span :: proc(s: ^Schema, obj: u32, name: string) -> Span {
	i := lookup_member(s, obj, name)
	if i == 0 {return {}}
	t := s.tape[i]
	return {t.start, t.end-t.start}
}

@(private)
lower_home_record :: proc(s: ^Schema, obj: u32) -> Home_Record {
	r := Home_Record{
		operation = home_operation(decoded(s, lookup_member(s, obj, "op"))),
		entity_id = token_span(s.tape[lookup_member(s, obj, "entityId")]),
		domain = token_span(s.tape[lookup_member(s, obj, "domain")]),
		service = token_span(s.tape[lookup_member(s, obj, "service")]),
		entity_ids = home_raw_span(s, obj, "entityIds"),
		target = home_raw_span(s, obj, "target"),
		data = home_raw_span(s, obj, "data"),
		context_json = home_raw_span(s, obj, "context"),
		timeout_seconds = public_uint(s, obj, "timeoutSeconds", 10),
	}
	if r.operation == .States {r.limit = public_uint(s, obj, "limit", 500)}
	return r
}

@(private)
home_record_view :: proc(pool, source: []u8, r: ^Home_Record) -> Home_View {
	return {
		operation = r.operation,
		entity_id = material(pool, r.entity_id), domain = material(pool, r.domain), service = material(pool, r.service),
		entity_ids = material(source, r.entity_ids), target = material(source, r.target),
		data = material(source, r.data), context_json = material(source, r.context_json),
		timeout_seconds = r.timeout_seconds, limit = r.limit,
	}
}
