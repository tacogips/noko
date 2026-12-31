package main

import "core:fmt"
import "core:mem"
import "core:time"
import dd "../../../odin/desktopdelivery"
import q "../../../vendor/raven/quint-odin"

// Q's reviewed pin freeze measured a depth of five in each original corpus.
// The compact metadata is 264 bytes. With the same keys and values, escaping
// ASCII can expand a byte to at most six wire bytes, excluding whitespace.
@(private = "file")
TRACE_DEPTH :: 5
@(private = "file")
TRACE_META_TOKEN_BYTES :: 6 * 264

@(private = "file")
Trace_Member :: struct {
	key, value: []u8,
	array_items: int, // -1 for a non-array value.
}

@(private = "file")
Trace_Field :: enum { Meta, Vars, States }

// The input borrows immutable bytes throughout this call. The checked
// manifest supplies Entry. The reviewed corpus limits select the timestamp
// window. The caller supplies storage disjoint from source and sets the
// manifest entry index in any reported Issue. On success only rows[:count]
// is published. Failure returns zero and clears any rows written by the call.
decode_trace :: proc(source: []u8, entry: Entry, limits: Limits, rows: []Row) -> (int, Issue) {
	first, last := trace_timestamp_window(limits)
	if first == 0 {
		return 0, trace_issue(.Authority, "Trace_Pin", "limits")
	}
	if u64(len(source)) > limits.trace_bytes || entry.bytes > limits.trace_bytes {
		return 0, trace_issue(.Bounds, "Trace_Pin", "trace_bytes")
	}
	if entry.rows > limits.trace_rows {
		return 0, trace_issue(.Bounds, "Trace_Pin", "trace_rows")
	}
	if entry.rows == 0 {
		return 0, trace_issue(.Invalid, "Trace_Pin", "rows")
	}
	if entry.bytes == 0 || u64(len(source)) != entry.bytes {
		return 0, trace_issue(.Pin, "Trace_Pin", "bytes")
	}
	if dd.digest_bytes(source) != entry.sha256 {
		return 0, trace_issue(.Pin, "Trace_Pin", "sha256")
	}

	members, err := frame_trace(source, int(limits.trace_rows))
	if err != .None do return 0, trace_issue(err, "Trace_Frame", "")
	states, issue := validate_trace_envelope(members, entry.rows, first, last)
	if issue.err != .None do return 0, issue
	if u64(len(rows)) < entry.rows {
		return 0, trace_issue(.Allocation, "Trace_Output", "rows")
	}

	written := 0
	complete := false
	defer if !complete {
		for &row in rows[:written] do row = {}
	}
	if err = trace_take(&states, '['); err != .None {
		return 0, trace_issue(err, "Trace_Frame", "states")
	}
	for index in 0 ..< int(entry.rows) {
		if index > 0 {
			if err = trace_take(&states, ','); err != .None {
				return 0, trace_issue(err, "Trace_Frame", "states", index)
			}
		}
		raw, frame_err := frame_trace_value(&states, 2)
		if frame_err != .None do return 0, trace_issue(frame_err, "Trace_Frame", "states", index)
		row, row_err := decode_row(raw, u64(index))
		if row_err != .None do return 0, trace_issue(row_err, "Trace_Row", "states", index)
		if index > 0 {
			if link_err := check_link(rows[index - 1], row); link_err != .None {
				return 0, trace_issue(link_err, "Trace_Link", "audit", index)
			}
		}
		rows[index] = row
		written += 1
	}
	if err = trace_take(&states, ']'); err != .None {
		return 0, trace_issue(err, "Trace_Frame", "states")
	}
	complete = true
	return written, {}
}

@(private = "file")
trace_issue :: proc(err: dd.Error, stage, field: string, row: int = -1) -> Issue {
	return {err, stage, field, -1, row}
}

// Limits carries no Corpus. Use the exact, distinct reviewed trace maxima
// and depth to select a window. Manifest totals and order belong to its reader.
// Source: reviewed approval Q pin freeze, per-corpus evidence and receipts.
@(private = "file")
trace_timestamp_window :: proc(limits: Limits) -> (i64, i64) {
	if limits.depth != TRACE_DEPTH do return 0, 0
	switch limits.trace_bytes {
	case 316587:
		if limits.trace_rows == 708 do return 1798753689994, 1798754329844 // Directed.
	case 136657:
		if limits.trace_rows == 305 do return 1798754343440, 1798754377467 // Continuation.
	case 459550:
		if limits.trace_rows == 1025 do return 1798755070477, 1798755085288 // Seeded.
	}
	return 0, 0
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

// Locate one value without decoding it. The strict parser or decode_row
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
validate_trace_envelope :: proc(
	members: [Trace_Field]Trace_Member, rows: u64, first, last: i64,
) -> ([]u8, Issue) {
	stage :: "Trace_Envelope"
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	seen: bit_set[Trace_Field]
	states: []u8
	for member in members {
		if len(member.key) > 6 * len("states") + 2 {
			return nil, trace_issue(.Bounds, stage, "key")
		}
		key_value, err := parse_trace_value(member.key, allocator)
		if err != .None do return nil, trace_issue(err, stage, "key")
		key, is_string := key_value.(string)
		if !is_string do return nil, trace_issue(.Invalid, stage, "key")
		field: Trace_Field
		switch key {
		case "#meta": field = .Meta
		case "vars": field = .Vars
		case "states": field = .States
		case: return nil, trace_issue(.Invalid, stage, "key")
		}
		if field in seen do return nil, trace_issue(.Invalid, stage, "key")
		seen += {field}
		switch field {
		case .Meta:
			if member.value[0] != '{' do return nil, trace_issue(.Invalid, stage, "#meta")
			if !trace_fits_tokens(member.value, TRACE_META_TOKEN_BYTES) {
				return nil, trace_issue(.Bounds, stage, "#meta")
			}
			value, parse_err := parse_trace_value(member.value, allocator)
			if parse_err != .None do return nil, trace_issue(parse_err, stage, "#meta")
			meta_err, name := validate_trace_meta(value, first, last)
			if meta_err != .None do return nil, trace_issue(meta_err, stage, name)
		case .Vars:
			if member.array_items != 3 do return nil, trace_issue(.Invalid, stage, "vars")
			if !trace_fits_tokens(member.value, 6 * len("auditcursoredge") + len(`["","",""]`)) {
				return nil, trace_issue(.Bounds, stage, "vars")
			}
			value, parse_err := parse_trace_value(member.value, allocator)
			if parse_err != .None do return nil, trace_issue(parse_err, stage, "vars")
			if !valid_trace_vars(value) do return nil, trace_issue(.Invalid, stage, "vars")
		case .States:
			if member.array_items < 0 do return nil, trace_issue(.Invalid, stage, "states")
			if u64(member.array_items) != rows do return nil, trace_issue(.Membership, stage, "rows")
			states = member.value
		}
	}
	return states, {}
}

// Ignore JSON whitespace outside strings. Each caller has already framed
// the value, so quotes and escaped quotes unambiguously delimit strings.
@(private = "file")
trace_fits_tokens :: proc(source: []u8, limit: int) -> bool {
	in_string, escaped := false, false
	count := 0
	for byte in source {
		if in_string {
			if escaped {
				escaped = false
			} else if byte == '\\' {
				escaped = true
			} else if byte == '"' {
				in_string = false
			}
		} else {
			switch byte {
			case ' ', '\t', '\n', '\r': continue
			case '"': in_string = true
			}
		}
		count += 1
		if count > limit do return false
	}
	return true
}

// Decoded values borrow the envelope arena.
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
valid_trace_vars :: proc(value: q.Json_Value) -> bool {
	expected := [?]string{"audit", "cursor", "edge"}
	vars, is_array := value.(q.Json_Array)
	if !is_array || len(vars) != len(expected) do return false
	for name, index in expected {
		decoded, is_string := vars[index].(string)
		if !is_string || decoded != name do return false
	}
	return true
}

@(private = "file")
validate_trace_meta :: proc(value: q.Json_Value, first, last: i64) -> (dd.Error, string) {
	meta, is_object := value.(q.Json_Object)
	if !is_object || len(meta) != 6 do return .Invalid, "#meta"
	// Six different allowed keys imply that all are present, since the
	// pinned parser rejects duplicates after decoding their escapes.
	timestamp: i64
	description: string
	for member in meta {
		if member.key == "timestamp" {
			token, is_int := member.value.(q.Json_Int)
			if !is_int || token[0] == '-' do return .Invalid, "#meta.timestamp"
			if len(token) != 13 do return .Bounds, "#meta.timestamp"
			integer, err := manifest_decimal(string(token))
			if err != .None do return err, "#meta.timestamp"
			timestamp = i64(integer) // At most 13 decimal digits.
			if timestamp < first || timestamp > last do return .Bounds, "#meta.timestamp"
			continue
		}
		decoded, is_string := member.value.(string)
		if !is_string do return .Invalid, "#meta"
		switch member.key {
		case "format":
			if decoded != "ITF" do return .Invalid, "#meta.format"
		case "status":
			if decoded != "ok" do return .Invalid, "#meta.status"
		case "source":
			if decoded != "specs/desktopimageapproval.qnt" do return .Invalid, "#meta.source"
		case "format-description":
			if decoded != "https://apalache-mc.org/docs/adr/015adr-trace.html" {
				return .Invalid, "#meta.format-description"
			}
		case "description":
			if len(decoded) != 75 do return .Bounds, "#meta.description"
			description = decoded
		case:
			return .Invalid, "#meta"
		}
	}
	if !valid_trace_description(description, timestamp) do return .Invalid, "#meta.description"
	return .None, ""
}

@(private = "file")
valid_trace_description :: proc(description: string, timestamp: i64) -> bool {
	// The pin freeze checked the description against timestamp (milliseconds
	// since the epoch) in fixed JST, including the weekday and whole seconds.
	local := time.unix(timestamp / 1000 + 9 * 60 * 60, 0)
	year, month, day := time.date(local)
	hour, minute, second := time.clock(local)
	weekday := time.weekday(local)
	days := [?]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
	months := [?]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	buffer: [96]u8
	expected := fmt.bprintf(
		buffer[:], "Created by Quint on %s %s %02d %04d %02d:%02d:%02d GMT+0900 (Japan Standard Time)",
		days[weekday], months[int(month) - 1], day, year, hour, minute, second,
	)
	return description == expected
}
