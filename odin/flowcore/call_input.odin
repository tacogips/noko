package flowcore

// The input object of a workflow call step: one JSON object whose members bind
// the callee's parameters by name (docs/migration/noko-workflow-calls.md
// section 4). A string binds its decoded text, any other value its compact
// JSON, the rule of fan-out items. Pure code: nothing is allocated.

import flowgraph "../flowgraph"

MAX_CALL_PARAMETERS :: 64

@(private)
MAX_CALL_NAME :: 128

Call_Refusal :: enum u8 {None, Json, Object, Count, Name, Value}

// Both spans are into the pool given to call_object.
Call_Row :: struct {
	name, value: Span,
}

// Decodes one JSON object into names and text values. pool needs len(text)
// bytes: a decoded text is never longer than its JSON form. text is not
// changed. A refusal returns no row.
call_object :: proc(text: []u8, rows: ^[MAX_CALL_PARAMETERS]Call_Row, pool: []u8) -> (n: int, why: Call_Refusal) {
	if len(pool) < len(text) || flowgraph.scan_json(text) != .None {return 0, .Json}
	at := value_space(text, 0)
	if text[at] != '{' {return 0, .Object}
	count, used := 0, 0
	i := value_space(text, at + 1)
	for i < len(text) && text[i] != '}' {
		if count == MAX_CALL_PARAMETERS {return 0, .Count}
		key_end := string_end(text, i)
		size, fits := item_text(text[i:key_end], pool[used:])
		if !fits || size < 1 || size > MAX_CALL_NAME {return 0, .Name}
		name := pool[used:used + size]
		for row in rows[:count] {
			if string(pool[row.name.off:row.name.off + row.name.len]) == string(name) {return 0, .Name}
		}
		rows[count].name = {u32(used), u32(size)}
		used += size
		start := value_space(text, value_space(text, key_end) + 1) // past ':'
		end := value_end(text, start)
		size, fits = item_text(text[start:end], pool[used:])
		if !fits || !text_valid(pool[used:used + size]) {return 0, .Value}
		rows[count].value = {u32(used), u32(size)}
		used += size
		count += 1
		i = value_space(text, end)
		if i < len(text) && text[i] == ',' {i = value_space(text, i + 1)}
	}
	return count, .None
}
