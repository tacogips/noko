package main

import "core:mem"
import dd "../../../odin/desktopdelivery"
import q "../../../vendor/raven/quint-odin"

Cursor :: struct {
	pc, lane, number, carry, scope: u32,
}

Edge :: struct {
	offer, sample, disposition, output, effect, next: u32,
}

Row :: struct {
	audit, cursor: Cursor,
	edge: Edge,
}

@(private = "file")
INITIAL_CURSOR :: Cursor{1, 0, 0, 0, 0}

@(private = "file")
INITIAL_ROW :: Row{INITIAL_CURSOR, INITIAL_CURSOR, {0, 0, 0, 0, 0, 1}}

// Decode one complete ITF state into owned scalars. The trace reader owns
// the raw byte budget and supplies the consecutive zero-based index.
decode_row :: proc(source: []u8, expected_index: u64) -> (decoded: Row, err: dd.Error) {
	check_row_budget(source) or_return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)

	root, fault := q.json_parse(source, mem.dynamic_arena_allocator(&arena))
	if failure, failed := fault.?; failed {
		#partial switch failure.kind {
		case .Out_Of_Memory: return {}, .Allocation
		case .Depth, .Overflow: return {}, .Bounds
		case: return {}, .Invalid
		}
	}

	fields: [4]q.Json_Value
	read_row_fields(root, {"#meta", "audit", "cursor", "edge"}, fields[:]) or_return
	meta: [1]q.Json_Value
	read_row_fields(fields[0], {"index"}, meta[:]) or_return
	token, is_int := meta[0].(q.Json_Int)
	if !is_int do return {}, .Invalid
	index := row_unsigned(string(token), u64) or_return
	if index != expected_index do return {}, .Invalid

	audit := decode_cursor(fields[1]) or_return
	cursor := decode_cursor(fields[2]) or_return
	edge := decode_edge(fields[3]) or_return
	row := Row{audit, cursor, edge}
	if index == 0 {
		if row != INITIAL_ROW do return {}, .Invalid
	} else {
		if !row_offer(edge.offer) || !row_sample(edge.offer, edge.sample) ||
		   edge.disposition < 1 || edge.disposition > 8 ||
		   edge.next != cursor.pc + 318 * cursor.lane || !row_instructions(edge) {
			return {}, .Invalid
		}
	}
	return row, .None
}

// The caller establishes adjacency by decoding both rows at their indices.
check_link :: proc(previous, current: Row) -> dd.Error {
	if current.edge.offer == 0 || current.audit != previous.cursor do return .Invalid
	return .None
}

// Item 2 has 21 objects, 37 member names (at most 11 ASCII bytes each),
// 16 quoted u32 values and one unquoted u64 index. Allow every ASCII
// character to be escaped as \uXXXX. Bound allocating input independently
// of insignificant whitespace, which the strict parser only scans.
@(private = "file")
ROW_TOKEN_BYTES :: 6 * (37 * 11 + 16 * 10) + 2 * (37 + 16) + 20 + 2 * 21 + 37 + (37 - 21)

@(private = "file")
check_row_budget :: proc(source: []u8) -> dd.Error {
	depth, token_bytes := 0, 0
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
		} else {
			switch byte {
			case ' ', '\t', '\n', '\r': continue
			case '"': in_string = true
			case '{', '[':
				if depth == 3 do return .Bounds
				depth += 1
			case '}', ']':
				if depth == 0 do return .Invalid
				depth -= 1
			}
		}
		if token_bytes == ROW_TOKEN_BYTES do return .Bounds
		token_bytes += 1
	}
	return .None
}

// The strict parser rejects duplicate keys after unescaping them.
@(private = "file")
read_row_fields :: proc(value: q.Json_Value, names: []string, fields: []q.Json_Value) -> dd.Error {
	object, is_object := value.(q.Json_Object)
	if !is_object || len(object) != len(names) do return .Invalid
	for member in object {
		found := false
		for name, i in names {
			if member.key == name {
				fields[i] = member.value
				found = true
				break
			}
		}
		if !found do return .Invalid
	}
	return .None
}

@(private = "file")
row_unsigned :: proc(token: string, $T: typeid) -> (T, dd.Error) {
	integer, canonical := q.big_int_make(token)
	if !canonical || token[0] == '-' do return 0, .Invalid
	value, fits := q.big_to_int(integer, T)
	if !fits do return 0, .Bounds
	return value, .None
}

@(private = "file")
row_bigints :: proc(value: q.Json_Value, names: []string, numbers: []u32) -> dd.Error {
	fields: [6]q.Json_Value
	read_row_fields(value, names, fields[:len(names)]) or_return
	for field, i in fields[:len(names)] {
		payload: [1]q.Json_Value
		read_row_fields(field, {"#bigint"}, payload[:]) or_return
		token, is_string := payload[0].(string)
		if !is_string do return .Invalid
		number := row_unsigned(token, u32) or_return
		numbers[i] = number
	}
	return .None
}

@(private = "file")
decode_cursor :: proc(value: q.Json_Value) -> (decoded: Cursor, err: dd.Error) {
	numbers: [5]u32
	row_bigints(value, {"pc", "lane", "number", "carry", "scope"}, numbers[:]) or_return
	pc, lane, number, carry, scope := numbers[0], numbers[1], numbers[2], numbers[3], numbers[4]
	if pc < 1 || pc > 318 || lane > 39 || number > 9 || carry > 699 || scope > 4 {
		return {}, .Invalid
	}
	return {pc, lane, number, carry, scope}, .None
}

@(private = "file")
decode_edge :: proc(value: q.Json_Value) -> (decoded: Edge, err: dd.Error) {
	numbers: [6]u32
	row_bigints(value, {"offer", "sample", "disposition", "output", "effect", "next"}, numbers[:]) or_return
	return {numbers[0], numbers[1], numbers[2], numbers[3], numbers[4], numbers[5]}, .None
}

@(private = "file")
row_offer :: proc(offer: u32) -> bool {
	return (1 <= offer && offer <= 28) || (101 <= offer && offer <= 175) ||
	       (256 <= offer && offer <= 347)
}

// Q declares primitives clean..cancelledAndRevoked, plus site operands.
// The only nonzero high outcomes combine ranked fresh proposals with scope,
// or cleanupUnknown with a physical image. This check is independent of cursor state.
@(private = "file")
row_sample :: proc(offer, sample: u32) -> bool {
	if sample < 1 || sample > 65535 do return false
	primitive, outcome := sample % 256, sample / 256
	switch outcome {
	case 0:
		if 1 <= primitive && primitive <= 63 do return true
		if sample != offer do return false
		// siteKey pairs a site with siteOperand. These are the sites in
		// competingIssueCommit..repeatDecisionCompare that use "else operation".
		switch offer {
		case 108, 109, 113, 114, 118, 119, 126, 129, 130, 131, 132, 133, 134, 135, 136,
		     143, 150, 151, 152, 153, 154, 157, 159, 160, 162, 164, 170, 172, 173:
			return true
		}
	case 2..=4: return 25 <= primitive && primitive <= 27
	case 15..=17: return primitive == 22
	}
	return false
}

// Q's output and delta kinds are multiples of eight. The low three bits
// carry the declared copy selector, including emptySource. Scalar keep,
// reset and the five mismatch markers have no selector. Retain declared
// diagnostic kinds so they can be compared independently of wire validity.
@(private = "file")
row_instructions :: proc(edge: Edge) -> bool {
	if edge.output != 0 && (edge.output < 8 || edge.output > 208 + 7) do return false
	if edge.disposition == 8 || edge.effect >= 4096 {
		// Q's symbolic encoding binds the primitive (not the packed sample)
		// and offer to the effect with the presented selector.
		symbolic_offer := (6 <= edge.offer && edge.offer <= 8) || (256 <= edge.offer && edge.offer <= 347)
		return symbolic_offer && edge.disposition == 8 && edge.output == 0 &&
		       edge.effect == 4096 + 8 * (256 * edge.offer + edge.sample % 256) + 6
	}
	if edge.effect == 0 || edge.effect == 96 do return true
	if 2048 <= edge.effect && edge.effect <= 2080 do return edge.effect % 8 == 0
	return 8 <= edge.effect && edge.effect <= 184 + 7 && edge.effect / 8 != 96 / 8
}
