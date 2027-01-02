package main

import "core:mem"
import dd "../../../odin/desktopdelivery"
import q "../../../vendor/raven/quint-odin"

// Independently measured original limits in wfreeze74.log and wdepth75.log.
@(private = "file")
TRACE_DEPTH :: 5
@(private = "file")
DIRECTED_TRACE_BYTES :: 12095
@(private = "file")
DIRECTED_TRACE_ROWS :: 35
@(private = "file")
SEEDED_TRACE_BYTES :: 346681

@(private = "file")
Trace_Member :: struct {
	key, value: []u8,
	array_items: int, // -1 for a non-array value.
}

@(private = "file")
Trace_Field :: enum { Meta, Vars, States }

// Source borrows independently held, unchanged bytes through the call. Entry
// supplies the byte count, row count and digest from the reviewed inventory.
// Success establishes complete wire validity for this one trace.
validate_trace :: proc(source: []u8, entry: Entry, corpus: Corpus) -> (err: dd.Error) {
	byte_limit, row_limit: int
	switch corpus {
	case .Directed: byte_limit, row_limit = DIRECTED_TRACE_BYTES, DIRECTED_TRACE_ROWS
	case .Seeded: byte_limit, row_limit = SEEDED_TRACE_BYTES, SEEDED_ROWS_PER_ENTRY
	case .Invalid: return .Invalid
	}
	if len(source) > byte_limit || entry.bytes > u64(byte_limit) || entry.rows > u64(row_limit) {
		return .Bounds
	}
	if entry.rows == 0 || entry.bytes == 0 || u64(len(source)) != entry.bytes do return .Invalid
	if dd.digest_bytes(source) != entry.sha256 do return .Pin

	members := frame_trace(source, row_limit) or_return
	states := validate_trace_envelope(members, entry.rows) or_return

	// The array has already been framed and counted. Decode each original
	// row span with the approved row decoder and retain only its typed value.
	trace_take(&states, '[') or_return
	previous: Row
	for index in 0 ..< entry.rows {
		if index > 0 do trace_take(&states, ',') or_return
		row_bytes := frame_trace_value(&states, 2) or_return
		current := decode_work(row_bytes, index) or_return
		if index > 0 do check_work_audit_link(previous, current) or_return
		previous = current
	}
	trace_take(&states, ']') or_return
	if len(trace_skip_space(states)) != 0 do return .Invalid
	return .None
}

// Frame the complete envelope without allocating or recursing. Count each
// direct array before parsing any JSON so states cannot drive allocation or
// row decoding past the corpus limit, regardless of member order or escapes.
@(private = "file")
frame_trace :: proc(source: []u8, row_limit: int) -> (framed: [Trace_Field]Trace_Member, err: dd.Error) {
	members: [Trace_Field]Trace_Member
	remaining := source
	trace_take(&remaining, '{') or_return
	for &member, index in members {
		if index != .Meta do trace_take(&remaining, ',') or_return
		remaining = trace_skip_space(remaining)
		if len(remaining) == 0 || remaining[0] != '"' do return {}, .Invalid
		member.key = frame_trace_value(&remaining, 1) or_return
		trace_take(&remaining, ':') or_return
		remaining = trace_skip_space(remaining)
		if len(remaining) == 0 do return {}, .Invalid
		member.array_items = -1
		if remaining[0] == '[' {
			start := remaining
			member.array_items = frame_trace_array(&remaining, row_limit) or_return
			member.value = start[:len(start) - len(remaining)]
		} else {
			member.value = frame_trace_value(&remaining, 1) or_return
		}
	}
	trace_take(&remaining, '}') or_return
	if len(trace_skip_space(remaining)) != 0 do return {}, .Invalid
	return members, .None
}

@(private = "file")
frame_trace_array :: proc(source: ^[]u8, limit: int) -> (count: int, err: dd.Error) {
	trace_take(source, '[') or_return
	source^ = trace_skip_space(source^)
	if len(source^) > 0 && source^[0] == ']' {
		source^ = source^[1:]
		return 0, .None
	}
	for {
		if count == limit do return 0, .Bounds
		frame_trace_value(source, 2) or_return
		count += 1
		source^ = trace_skip_space(source^)
		if len(source^) == 0 do return 0, .Invalid
		if source^[0] == ']' {
			source^ = source^[1:]
			return count, .None
		}
		trace_take(source, ',') or_return
	}
}

// Locate one value without decoding it. The strict parser or decode_work
// checks its full grammar, including escapes, decoded keys and UTF-8.
@(private = "file")
frame_trace_value :: proc(source: ^[]u8, enclosing: int) -> (value: []u8, err: dd.Error) {
	data := trace_skip_space(source^)
	if len(data) == 0 do return nil, .Invalid
	end := 0
	switch data[0] {
	case '"':
		end = frame_trace_string(data, 0) or_return
	case '{', '[':
		closures: [TRACE_DEPTH]u8
		depth := enclosing
		for end < len(data) {
			switch data[end] {
			case '"':
				end = frame_trace_string(data, end) or_return
				continue
			case '{', '[':
				if depth == TRACE_DEPTH do return nil, .Bounds
				closures[depth] = '}' if data[end] == '{' else ']'
				depth += 1
			case '}', ']':
				if data[end] != closures[depth - 1] do return nil, .Invalid
				depth -= 1
			}
			end += 1
			if depth == enclosing do break
		}
		if depth != enclosing do return nil, .Invalid
	case:
		scalar: for byte in data {
			switch byte {
			case ' ', '\t', '\r', '\n', ',', '}', ']', '{', '[', '"', ':': break scalar
			}
			end += 1
		}
		if end == 0 do return nil, .Invalid
	}
	source^ = data[end:]
	return data[:end], .None
}

@(private = "file")
frame_trace_string :: proc(data: []u8, quote: int) -> (int, dd.Error) {
	escaped := false
	for byte, index in data[quote + 1:] {
		if escaped {
			escaped = false
		} else if byte == '\\' {
			escaped = true
		} else if byte == '"' {
			return quote + index + 2, .None
		}
	}
	return 0, .Invalid
}

@(private = "file")
trace_skip_space :: proc(data: []u8) -> []u8 {
	for byte, index in data {
		if byte != ' ' && byte != '\t' && byte != '\r' && byte != '\n' do return data[index:]
	}
	return data[len(data):]
}

@(private = "file")
trace_take :: proc(source: ^[]u8, expected: u8) -> dd.Error {
	data := trace_skip_space(source^)
	if len(data) == 0 || data[0] != expected do return .Invalid
	source^ = data[1:]
	return .None
}

@(private = "file")
validate_trace_envelope :: proc(members: [Trace_Field]Trace_Member, rows: u64) -> (states: []u8, err: dd.Error) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	seen: bit_set[Trace_Field]
	array: Trace_Member
	for member in members {
		key_value := parse_trace_value(member.key, allocator) or_return
		key, is_string := key_value.(string)
		if !is_string do return nil, .Invalid
		field: Trace_Field
		switch key {
		case "#meta": field = .Meta
		case "vars": field = .Vars
		case "states": field = .States
		case: return nil, .Invalid
		}
		if field in seen do return nil, .Invalid
		seen += {field}

		if field == .States {
			array = member
			continue
		}
		value := parse_trace_value(member.value, allocator) or_return
		switch field {
		case .Meta: validate_trace_meta(value) or_return
		case .Vars: validate_trace_vars(value) or_return
		case .States: // Validated by decode_work over the original spans.
		}
	}
	if array.array_items < 0 do return nil, .Invalid
	if array.array_items == 0 || u64(array.array_items) != rows do return nil, .Membership
	return array.value, .None
}

// Decoded values borrow the envelope arena and stay inside its lifetime.
@(private = "file")
parse_trace_value :: proc(source: []u8, allocator: mem.Allocator) -> (q.Json_Value, dd.Error) {
	value, fault := q.json_parse(source, allocator)
	if failure, failed := fault.?; failed {
		#partial switch failure.kind {
		case .Out_Of_Memory: return nil, .Allocation
		case .Depth, .Overflow: return nil, .Bounds
		case: return nil, .Invalid
		}
	}
	return value, .None
}

@(private = "file")
validate_trace_vars :: proc(value: q.Json_Value) -> dd.Error {
	expected := [?]string{"audit", "input", "output", "state"}
	vars, is_array := value.(q.Json_Array)
	if !is_array || len(vars) != len(expected) do return .Invalid
	for name, index in expected {
		decoded, is_string := vars[index].(string)
		if !is_string || decoded != name do return .Invalid
	}
	return .None
}

@(private = "file")
validate_trace_meta :: proc(value: q.Json_Value) -> dd.Error {
	meta, is_object := value.(q.Json_Object)
	if !is_object || len(meta) != 6 do return .Invalid
	// The strict parser rejects decoded duplicates, so six allowed keys
	// imply that all six measured fields are present.
	for member in meta {
		if member.key == "timestamp" {
			timestamp, is_int := member.value.(q.Json_Int)
			if !is_int || timestamp[0] == '-' do return .Invalid
			if len(timestamp) > 13 do return .Bounds
			continue
		}
		decoded, is_string := member.value.(string)
		if !is_string do return .Invalid
		switch member.key {
		case "format":
			if decoded != "ITF" do return .Invalid
		case "status":
			if decoded != "ok" do return .Invalid
		case "source":
			if decoded != "specs/desktopimagework.qnt" do return .Invalid
		case "format-description":
			if len(decoded) > 50 do return .Bounds
		case "description":
			if len(decoded) > 75 do return .Bounds
		case:
			return .Invalid
		}
	}
	return .None
}
