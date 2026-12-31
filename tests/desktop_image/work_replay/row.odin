package main

import "core:mem"
import "core:strconv"
import dd "../../../odin/desktopdelivery"
import q "../../../vendor/raven/quint-odin"

Cursor :: struct {
	operation, prefix, phase: u8,
	stopped: bool,
}
Op :: enum u8 {
	Init, Bind, Pre, Poll, Start, Physical, Observe, Sync, Post,
	Cross, Freeze, Use, Mutate, Stop, Contain, Inspect, Foreign,
}
Input :: struct {
	op: Op,
	sample: u8,
}
Output :: struct {
	reply, change: u8,
}
Row :: struct {
	audit: Cursor,
	input: Input,
	state: Cursor,
	output: Output,
}

@(private = "file")
OP_NAMES :: [Op]string {
	.Init = "init", .Bind = "bind", .Pre = "pre", .Poll = "poll",
	.Start = "start", .Physical = "physical", .Observe = "observe",
	.Sync = "sync", .Post = "post", .Cross = "cross", .Freeze = "freeze",
	.Use = "use", .Mutate = "mutate", .Stop = "stop", .Contain = "contain",
	.Inspect = "inspect", .Foreign = "foreign",
}

// The one-row wire format nests at most state object, record, bigint object.
@(private = "file")
ROW_DEPTH :: 3

// Decode one complete ITF state. The result owns no input or parser storage.
// Successful decoding establishes wire validity only.
decode_work :: proc(source: []u8, expected_index: u64) -> (decoded: Row, err: dd.Error) {
	check_row_depth(source) or_return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)

	root, fault := q.json_parse(source, mem.dynamic_arena_allocator(&arena))
	if parsed, failed := fault.?; failed {
		#partial switch parsed.kind {
		case .Out_Of_Memory: return {}, .Allocation
		case .Depth, .Overflow: return {}, .Bounds
		case: return {}, .Invalid
		}
	}

	fields: [5]q.Json_Value
	read_row_fields(root, {"#meta", "audit", "input", "state", "output"}, fields[:]) or_return
	meta: [1]q.Json_Value
	read_row_fields(fields[0], {"index"}, meta[:]) or_return
	token, is_int := meta[0].(q.Json_Int)
	if !is_int do return {}, .Invalid
	index := row_natural(string(token), max(u64)) or_return
	if index != expected_index do return {}, .Invalid

	// Keep the named result empty until every field and row check succeeds.
	audit := decode_cursor(fields[1]) or_return
	input := decode_work_input(fields[2]) or_return
	state := decode_cursor(fields[3]) or_return
	output := decode_work_output(fields[4]) or_return
	row := Row{audit, input, state, output}

	if index == 0 {
		if row != (Row{input = {.Init, 0}}) do return {}, .Invalid
	} else {
		if row.output.reply == 0 || !legal_letter(row.audit, row.input) do return {}, .Invalid
		if row.audit.operation != 0 && row.audit.operation != row.state.operation do return {}, .Invalid
	}
	return row, .None
}

// Check the entering audit of a decoded noninitial row against the preceding
// decoded row. The caller supplies adjacency through checked wire indices.
check_work_audit_link :: proc(previous, current: Row) -> dd.Error {
	if current.input.op == .Init || current.audit != previous.state do return .Invalid
	return .None
}

// Bound nesting before entering the recursive parser. The parser checks the
// full JSON grammar, escape syntax, Unicode and duplicate decoded keys.
@(private = "file")
check_row_depth :: proc(source: []u8) -> dd.Error {
	depth := 0
	in_string, escaped := false, false
	for byte in source {
		if in_string {
			if escaped {
				escaped = false
			} else if byte == '\\' {
				escaped = true
			} else if byte == '"' {
				in_string = false
			}
			continue
		}
		switch byte {
		case '"': in_string = true
		case '{', '[':
			if depth == ROW_DEPTH do return .Bounds
			depth += 1
		case '}', ']':
			if depth == 0 do return .Invalid
			depth -= 1
		}
	}
	return .None
}

// The strict parser has already rejected duplicate decoded keys.
@(private = "file")
read_row_fields :: proc(value: q.Json_Value, names: []string, fields: []q.Json_Value) -> dd.Error {
	object, is_object := value.(q.Json_Object)
	if !is_object || len(object) != len(names) do return .Invalid
	for member in object {
		field := -1
		for name, i in names {
			if member.key == name {
				field = i
				break
			}
		}
		if field < 0 do return .Invalid
		fields[field] = member.value
	}
	return .None
}

@(private = "file")
row_natural :: proc(token: string, upper: u64) -> (u64, dd.Error) {
	if len(token) == 0 || (len(token) > 1 && token[0] == '0') do return 0, .Invalid
	for digit in token {
		if digit < '0' || digit > '9' do return 0, .Invalid
	}
	number, fits := strconv.parse_u64(token, 10)
	if !fits || number > upper do return 0, .Bounds
	return number, .None
}

@(private = "file")
row_bigint :: proc(value: q.Json_Value, upper: u8) -> (decoded: u8, err: dd.Error) {
	fields: [1]q.Json_Value
	read_row_fields(value, {"#bigint"}, fields[:]) or_return
	token, is_string := fields[0].(string)
	if !is_string do return 0, .Invalid
	number := row_natural(token, u64(upper)) or_return
	return u8(number), .None
}

@(private = "file")
decode_cursor :: proc(value: q.Json_Value) -> (decoded: Cursor, err: dd.Error) {
	fields: [4]q.Json_Value
	read_row_fields(value, {"operation", "prefix", "phase", "stopped"}, fields[:]) or_return
	stopped, is_bool := fields[3].(bool)
	if !is_bool do return {}, .Invalid
	operation := row_bigint(fields[0], 3) or_return
	prefix := row_bigint(fields[1], 4) or_return
	phase := row_bigint(fields[2], 8) or_return
	cursor := Cursor{operation, prefix, phase, stopped}
	if !legal_cursor(cursor) do return {}, .Invalid
	return cursor, .None
}

@(private = "file")
decode_work_input :: proc(value: q.Json_Value) -> (decoded: Input, err: dd.Error) {
	fields: [2]q.Json_Value
	read_row_fields(value, {"op", "sample"}, fields[:]) or_return
	name, is_string := fields[0].(string)
	if !is_string do return {}, .Invalid
	sample := row_bigint(fields[1], 5) or_return
	for spelling, op in OP_NAMES {
		if spelling == name do return {op, sample}, .None
	}
	return {}, .Invalid
}

@(private = "file")
decode_work_output :: proc(value: q.Json_Value) -> (decoded: Output, err: dd.Error) {
	fields: [2]q.Json_Value
	read_row_fields(value, {"reply", "change"}, fields[:]) or_return
	reply := row_bigint(fields[0], 7) or_return
	change := row_bigint(fields[1], 12) or_return
	return {reply, change}, .None
}

@(private = "file")
slot_count :: proc(operation: u8) -> u8 {
	counts := [4]u8{0, 3, 2, 4}
	return counts[operation]
}

// Work removal is the final Produce/Verify slot and the penultimate
// Handoff slot. Full and unbound cursors have no slot.
@(private = "file")
removal_slot :: proc(at: Cursor) -> bool {
	return (at.operation == 1 && at.prefix == 2) ||
	       (at.operation == 2 && at.prefix == 1) ||
	       (at.operation == 3 && at.prefix == 2)
}

@(private = "file")
legal_cursor :: proc(at: Cursor) -> bool {
	if at.operation == 0 do return at == Cursor{}
	limit := slot_count(at.operation) // operation already checked by decode_cursor
	if at.prefix > limit do return false
	if at.prefix == limit do return at.phase == 0 || at.phase == 8
	if at.phase == 8 || (at.stopped && at.phase == 1) do return false
	if at.phase == 6 && at.operation == 3 && at.prefix == 3 do return false
	return at.phase != 5 || !removal_slot(at)
}

// Applicability uses the independently validated audit, including stopped
// probes and sample-zero challenges in phases with no referent.
@(private = "file")
legal_letter :: proc(at: Cursor, input: Input) -> bool {
	sample := input.sample
	if at.operation == 0 do return input.op == .Bind && sample <= 5
	has_slot := at.prefix < slot_count(at.operation)
	phase := at.phase
	switch input.op {
	case .Init, .Bind: return false
	case .Pre:        return sample == 0 || (has_slot && sample <= 3)
	case .Poll:       return sample == 0 || (phase == 1 && sample == 1)
	case .Start:      return sample == 0 || (has_slot && sample <= 2)
	case .Physical:
		return sample == 0 || (phase == 2 && sample <= 5 &&
		       !(removal_slot(at) && (sample == 2 || sample == 5)))
	case .Observe:
		return sample == 0 || (3 <= phase && phase <= 5 && sample <= 4 &&
		       !(removal_slot(at) && sample == 2))
	case .Sync:    return sample == 0 || (phase == 6 && sample <= 2)
	case .Post:    return sample == 0 || (phase == 7 && sample <= 2)
	case .Cross:
		return sample == 0 || (sample == 1 && phase == 0 && has_slot) ||
		       (sample == 2 && 1 <= phase && phase <= 7)
	case .Freeze:  return sample <= 2
	case .Use:     return sample == 0 || (phase == 8 && sample == 1)
	case .Mutate:  return sample == 0 && !has_slot && (phase == 0 || phase == 8)
	case .Stop:    return sample <= 3
	case .Contain: return sample <= 1
	case .Inspect, .Foreign: return sample == 0
	}
	return false
}
