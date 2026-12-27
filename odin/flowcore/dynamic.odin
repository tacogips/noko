package flowcore

// Items produced during the run (docs/migration/noko-dynamic-fanout.md section
// 5): the rules that turn the successful result of a step into the item texts of
// a dynamic fan-out, and the accessors of the lowered plan. Pure code: no IO, no
// allocation and no state.

import flowgraph "../flowgraph"

MAX_DYNAMIC_ITEMS :: 254 // source + items + join == MAX_BUDGET
MAX_ITEMS_SOURCE  :: MAX_RESULT_BYTES
#assert(MAX_DYNAMIC_ITEMS + 2 == MAX_BUDGET)

// The longest pointer a plan may carry (flowplan MAX_ITEMS_POINTER).
@(private)
MAX_POINTER_BYTES :: 1024

// Why a fan-out cannot continue. Tags are not stored; the text below is.
Items_Refusal :: enum u8 {None, Source_Size, Json, Missing, Type, Count, Text, Join_Size, Dependency_Id, Dependency_Parents, Dependency_Cycle}

// The one text a failed step stores for a refusal. Constant storage, "" for
// None. It never holds a part of any result.
items_failure :: proc(why: Items_Refusal) -> string {
	switch why {
	case .None:        return ""
	case .Source_Size: return `{"status":"failed","op":"fanout","reason":"source_size"}`
	case .Json:        return `{"status":"failed","op":"fanout","reason":"items_json"}`
	case .Missing:     return `{"status":"failed","op":"fanout","reason":"items_missing"}`
	case .Type:        return `{"status":"failed","op":"fanout","reason":"items_type"}`
	case .Count:       return `{"status":"failed","op":"fanout","reason":"items_count"}`
	case .Text:        return `{"status":"failed","op":"fanout","reason":"item_text"}`
	case .Dependency_Id:      return `{"status":"failed","op":"fanout","reason":"branch_id"}`
	case .Dependency_Parents: return `{"status":"failed","op":"fanout","reason":"branch_parents"}`
	case .Dependency_Cycle:   return `{"status":"failed","op":"fanout","reason":"branch_cycle"}`
	case .Join_Size:   return `{"status":"failed","op":"fanout","reason":"join_size"}`
	}
	return ""
}

// True for exactly one of those constants, compared whole.
items_failure_known :: proc(text: []u8) -> bool {
	for why in Items_Refusal {
		if why > .None && why <= .Join_Size && string(text) == items_failure(why) {return true}
	}
	return false
}

dependency_failure_known :: proc(text: []u8) -> bool {
	for why in Items_Refusal {
		if why > .Join_Size && string(text) == items_failure(why) {return true}
	}
	return false
}

// The bytes between the quotes of the join form of text: the escapes of
// runstate.join_items.
escaped_size :: proc "contextless" (text: []u8) -> int {
	n := 0
	for b in text {
		switch {
		case b == '"' || b == '\\': n += 2
		case b < 32: n += 6
		case: n += 1
		}
	}
	return n
}

// Finds the items without changing text. spans[k] is the raw JSON value of item
// k. A refusal returns no item.
items_find :: proc(text: []u8, pointer: string, spans: ^[MAX_DYNAMIC_ITEMS]Span) -> (n: u32, why: Items_Refusal) {
	if len(text) > MAX_ITEMS_SOURCE {return 0, .Source_Size}
	if flowgraph.scan_json(text) != .None {return 0, .Json}
	at, found := pointer_find(text, pointer)
	if !found {return 0, .Missing}
	if text[at] != '[' {return 0, .Type}
	count: u32
	i := value_space(text, at + 1)
	for i < len(text) && text[i] != ']' {
		if count == MAX_DYNAMIC_ITEMS {return 0, .Count}
		end := value_end(text, i)
		spans[count] = {u32(i), u32(end - i)}
		count += 1
		i = value_space(text, end)
		if i < len(text) && text[i] == ',' {i = value_space(text, i + 1)}
	}
	buf: [MAX_TEXT_BYTES]u8
	for k in 0 ..< count {
		size, fits := item_text(text[spans[k].off:][:spans[k].len], buf[:])
		if !fits || !text_valid(buf[:size]) {return 0, .Text}
	}
	return count, .None
}

// Turns the raw values into item texts in place. Only after items_find returned
// None for these bytes. Each element writes inside its own span, and the spans
// were found before, so no changed byte is ever scanned again.
items_decode :: proc(text: []u8, spans: ^[MAX_DYNAMIC_ITEMS]Span, n: u32) {
	for k in 0 ..< min(n, MAX_DYNAMIC_ITEMS) {
		raw := text[spans[k].off:][:spans[k].len]
		size, _ := item_text(raw, raw)
		spans[k].len = u32(size)
	}
}

@(private)
value_space :: proc "contextless" (d: []u8, at: int) -> int {
	i := at
	for i < len(d) && (d[i] == ' ' || d[i] == '\t' || d[i] == '\n' || d[i] == '\r') {i += 1}
	return i
}

// d[at] is the opening quote of an accepted string. The index after the closing
// quote.
@(private)
string_end :: proc "contextless" (d: []u8, at: int) -> int {
	i := at + 1
	for i < len(d) && d[i] != '"' {
		if d[i] == '\\' {i += 1}
		i += 1
	}
	return min(i + 1, len(d))
}

// d[at] starts an accepted value. The index after it.
@(private)
value_end :: proc "contextless" (d: []u8, at: int) -> int {
	switch d[at] {
	case '"':
		return string_end(d, at)
	case '{', '[':
		depth := 0
		i := at
		for i < len(d) {
			switch d[i] {
			case '"':
				i = string_end(d, i)
				continue
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
				if depth == 0 {return i + 1}
			}
			i += 1
		}
		return len(d)
	}
	i := at
	for i < len(d) {
		switch d[i] {
		case ',', ']', '}', ' ', '\t', '\n', '\r': return i
		}
		i += 1
	}
	return i
}

// The value of one hexadecimal digit the caller has already checked.
hex_digit :: proc "contextless" (c: u8) -> u32 {
	switch {
	case c >= '0' && c <= '9': return u32(c - '0')
	case c >= 'a' && c <= 'f': return u32(c - 'a') + 10
	case c >= 'A' && c <= 'F': return u32(c - 'A') + 10
	}
	return 0
}

@(private)
hex_unit :: proc "contextless" (d: []u8, at: int) -> (v: u32) {
	for k in 0 ..< 4 {v = v << 4 | hex_digit(d[at + k])}
	return
}

// Writes the text of the validated JSON value raw into out. A string gives its
// decoded text, any other value its bytes without white space outside strings.
// The write index never passes the read index, so out may be raw itself: every
// escape is longer than what it stands for, and its bytes are read whole before
// the first of its bytes is written. fits is false when out is short.
@(private)
item_text :: proc "contextless" (raw: []u8, out: []u8) -> (n: int, fits: bool) {
	if len(raw) == 0 {return 0, true}
	if raw[0] != '"' {
		quoted, escaped := false, false
		for i in 0 ..< len(raw) {
			b := raw[i]
			if quoted {
				switch {
				case escaped: escaped = false
				case b == '\\': escaped = true
				case b == '"': quoted = false
				}
			} else {
				if b == ' ' || b == '\t' || b == '\n' || b == '\r' {continue}
				quoted = b == '"'
			}
			if n >= len(out) {return n, false}
			out[n] = b
			n += 1
		}
		return n, true
	}
	i := 1
	for i < len(raw) - 1 {
		c := raw[i]
		unit: [4]u8
		size := 1
		if c != '\\' {
			unit[0] = c
			i += 1
		} else {
			e := raw[i + 1]
			i += 2
			switch e {
			case 'b': unit[0] = 8
			case 'f': unit[0] = 12
			case 'n': unit[0] = 10
			case 'r': unit[0] = 13
			case 't': unit[0] = 9
			case 'u':
				v := hex_unit(raw, i)
				i += 4
				if v >= 0xD800 && v <= 0xDBFF {
					low := hex_unit(raw, i + 2)
					i += 6
					v = 0x10000 + ((v - 0xD800) << 10) + (low - 0xDC00)
				}
				switch {
				case v < 0x80:
					unit[0] = u8(v)
				case v < 0x800:
					unit[0], unit[1], size = u8(0xC0 | v >> 6), u8(0x80 | v & 0x3F), 2
				case v < 0x10000:
					unit[0], unit[1], unit[2], size = u8(0xE0 | v >> 12), u8(0x80 | (v >> 6) & 0x3F), u8(0x80 | v & 0x3F), 3
				case:
					unit[0], unit[1], unit[2], unit[3], size = u8(0xF0 | v >> 18), u8(0x80 | (v >> 12) & 0x3F), u8(0x80 | (v >> 6) & 0x3F), u8(0x80 | v & 0x3F), 4
				}
			case:
				unit[0] = e // " \ /
			}
		}
		if size > len(out) - n {return n, false}
		for k in 0 ..< size {out[n + k] = unit[k]}
		n += size
	}
	return n, true
}

// The RFC 6901 pointer against accepted JSON: the index of the target value. In
// an object the last member with the name wins. The plan compiler checked the
// pointer's shape.
@(private)
pointer_find :: proc "contextless" (d: []u8, pointer: string) -> (at: int, ok: bool) {
	at = value_space(d, 0)
	if len(pointer) > MAX_POINTER_BYTES || len(pointer) > 0 && pointer[0] != '/' {return 0, false}
	rest := pointer
	for len(rest) > 0 {
		end := 1
		for end < len(rest) && rest[end] != '/' {end += 1}
		raw := rest[1:end]
		rest = rest[end:]
		segment: [MAX_POINTER_BYTES]u8
		size := 0
		for k := 0; k < len(raw); k += 1 {
			b := raw[k]
			if b == '~' && k + 1 < len(raw) {
				k += 1
				b = '~' if raw[k] == '0' else '/'
			}
			segment[size] = b
			size += 1
		}
		name := string(segment[:size])
		switch d[at] {
		case '{':
			found := -1
			i := value_space(d, at + 1)
			for i < len(d) && d[i] != '}' {
				key_end := string_end(d, i)
				key: [MAX_POINTER_BYTES]u8
				key_size, fits := item_text(d[i:key_end], key[:])
				value := value_space(d, value_space(d, key_end) + 1) // past ':'
				if fits && string(key[:key_size]) == name {found = value}
				i = value_space(d, value_end(d, value))
				if i < len(d) && d[i] == ',' {i = value_space(d, i + 1)}
			}
			if found < 0 {return 0, false}
			at = found
		case '[':
			// "0" or digits without a leading zero, below the length.
			if size == 0 || size > 6 || size > 1 && name[0] == '0' {return 0, false}
			index := 0
			for k in 0 ..< size {
				if name[k] < '0' || name[k] > '9' {return 0, false}
				index = index * 10 + int(name[k] - '0')
			}
			i := value_space(d, at + 1)
			for n := 0; n < index && i < len(d) && d[i] != ']'; n += 1 {
				i = value_space(d, value_end(d, i))
				if i < len(d) && d[i] == ',' {i = value_space(d, i + 1)}
			}
			if i >= len(d) || d[i] == ']' {return 0, false}
			at = i
		case:
			return 0, false
		}
	}
	return at, true
}

plan_dynamic :: proc(p: ^Plan) -> bool {
	return p != nil && p.dynamics > 0
}

plan_dynamic_source :: proc(p: ^Plan, step: u32) -> bool {
	return p.steps[step].dynamic_source
}

plan_dynamic_worker :: proc(p: ^Plan, step: u32) -> bool {
	return p.steps[step].dynamic_worker
}

// The items pointer of a dynamic source. Borrows the plan.
plan_items_from :: proc(p: ^Plan, step: u32) -> string {
	return plan_text(p, p.steps[step].items_from)
}
