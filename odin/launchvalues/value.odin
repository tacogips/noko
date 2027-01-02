package launchvalues

import "core:mem"

MAX_BYTES :: 270336
MAX_MEMBERS :: 64
MAX_TOKENS :: 4096
MAX_DEPTH :: 32

Error :: enum u8 { None, Invalid, Limit, Duplicate, Number, Out_Of_Memory }
Kind :: enum u8 { Absent, Null, Bool, Integer, Text, Array, Object }

// Borrows the exact source, tape and decoded strings until their owner ends.
Value :: struct {
	source, decoded: []u8,
	tape: []Token,
	index: u32,
}

Document :: struct {
	allocator: mem.Allocator,
	bytes, decoded: []u8,
	tokens: []Token,
	count: int,
}

release :: proc(doc: ^Document) {
	if doc == nil {return}
	mem.zero_slice(doc.bytes)
	mem.zero_slice(doc.decoded)
	delete(doc.bytes, doc.allocator)
	delete(doc.decoded, doc.allocator)
	delete(doc.tokens, doc.allocator)
	doc^ = {}
}

// The owner retains its own source. Nothing is published on failure.
parse :: proc(input: []u8, a: mem.Allocator) -> (Document, Error) {
	if len(input) > MAX_BYTES {return {}, .Limit}
	if len(input) == 0 {return {}, .Invalid}
	doc := Document{allocator = a}
	published := false
	defer if !published {release(&doc)}
	err: mem.Allocator_Error
	doc.bytes, err = make([]u8, len(input), a)
	if err != nil {return {}, .Out_Of_Memory}
	doc.decoded, err = make([]u8, len(input), a)
	if err != nil {return {}, .Out_Of_Memory}
	doc.tokens, err = make([]Token, min(MAX_TOKENS, len(input)), a)
	if err != nil {return {}, .Out_Of_Memory}
	copy(doc.bytes, input)
	s := scan(doc.bytes, doc.decoded, doc.tokens)
	switch s.code {
	case .Limit: return {}, .Limit
	case .Invalid_Json: return {}, .Invalid
	case .None:
	}
	doc.count = s.count
	if problem := validate(root(&doc)); problem != .None {return {}, problem}
	published = true
	return doc, .None
}

root :: proc(doc: ^Document) -> Value {
	return {source = doc.bytes, decoded = doc.decoded, tape = doc.tokens[:doc.count]}
}

kind :: proc(v: Value) -> Kind {
	if len(v.tape) == 0 {return .Absent}
	switch v.tape[v.index].kind {
	case .Null: return .Null
	case .True, .False: return .Bool
	case .Number: return .Integer
	case .Text, .Key: return .Text
	case .Array: return .Array
	case .Object: return .Object
	}
	return .Absent
}

text :: proc(v: Value) -> string {
	if kind(v) != .Text {return ""}
	t := v.tape[v.index]
	return string(v.decoded[t.offset:][:t.size])
}

boolean :: proc(v: Value) -> bool {
	return kind(v) == .Bool && v.tape[v.index].kind == .True
}

// The scanner checked the grammar. Accumulate the magnitude before converting
// so the most negative signed value can be represented exactly.
integer :: proc(v: Value) -> (i64, bool) {
	if kind(v) != .Integer {return 0, false}
	t := v.tape[v.index]
	bytes := v.source[t.start:t.end]
	negative := bytes[0] == '-'
	bound := u64(max(i64))
	if negative {
		bytes = bytes[1:]
		bound += 1
	}
	magnitude: u64
	for c in bytes {
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if magnitude > (bound - digit) / 10 {return 0, false}
		magnitude = 10 * magnitude + digit
	}
	if negative {
		if magnitude == bound {return min(i64), true}
		return -i64(magnitude), true
	}
	return i64(magnitude), true
}

@(private)
at :: proc(v: Value, index: u32) -> Value {
	return {v.source, v.decoded, v.tape, index}
}

// Iterates members or items. Both the returned key and the value borrow v's
// owner. Start with cursor zero and leave it untouched between calls.
next :: proc(v: Value, cursor: ^u32) -> (string, Value, bool) {
	k := kind(v)
	if k != .Object && k != .Array {return "", {}, false}
	i := cursor^ if cursor^ != 0 else v.index + 1
	if i >= v.tape[v.index].next {return "", {}, false}
	key := ""
	if k == .Object {
		key = text(at(v, i))
		i += 1
	}
	cursor^ = v.tape[i].next
	return key, at(v, i), true
}

member :: proc(v: Value, name: string) -> Value {
	cursor: u32
	for {
		key, child, ok := next(v, &cursor)
		if !ok {return {}}
		if key == name {return child}
	}
}

validate :: proc(v: Value) -> Error {
	budget := MAX_TOKENS
	return validate_value(v, 0, &budget)
}

@(private)
validate_value :: proc(v: Value, depth: int, budget: ^int) -> Error {
	if depth >= MAX_DEPTH || budget^ == 0 {return .Limit}
	budget^ -= 1
	k := kind(v)
	if k == .Absent {return .Invalid}
	if k == .Integer {
		if _, ok := integer(v); !ok {return .Number}
	}
	if k != .Object && k != .Array {return .None}
	keys: [MAX_MEMBERS]string
	count := 0
	cursor: u32
	for {
		key, child, ok := next(v, &cursor)
		if !ok {return .None}
		if k == .Object {
			if count == len(keys) {return .Limit}
			for prior in keys[:count] {
				if key == prior {return .Duplicate}
			}
			keys[count] = key
			count += 1
		}
		if err := validate_value(child, depth + 1, budget); err != .None {return err}
	}
}
