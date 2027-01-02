package callstep

// Bounded conversion of `--variables` and the message into declared text
// bindings plus the incoming text of the selected step.

import ci "../callinputs"
import "core:crypto/sha2"
import "core:mem"

MAX_RAW_BYTES :: 1 << 20
MAX_BINDINGS :: 64
MAX_INCOMING :: 4096

Message_Kind :: enum u8 {Absent, Null, Bool, Number, String, Array, Object}

Pair :: struct {
	name, value: string,
}

// Owns every decoded byte. Pair strings and incoming borrow this value, which
// must stay alive until the workers are joined.
Inputs :: struct {
	allocator:    mem.Allocator,
	pool:         []u8,
	nodes:        []ci.Node,
	pairs:        [MAX_BINDINGS]Pair,
	n_pairs:      int,
	message:      [MAX_INCOMING]u8,
	message_len:  int,
	message_kind: Message_Kind,
}

Input_Error :: enum u8 {
	None,
	Too_Large,
	Invalid_Json,
	Duplicate_Key,
	Depth,
	Count,
	Number,
	Not_Object,
	Non_Text_Binding,
	Binding_Count,
	Incoming_Limit,
	Out_Of_Memory,
}

incoming :: proc(in_: ^Inputs) -> string {
	return string(in_.message[:in_.message_len])
}

release_inputs :: proc(in_: ^Inputs) {
	if in_ == nil {return}
	a := in_.allocator
	if in_.pool != nil {
		mem.zero_explicit(raw_data(in_.pool), len(in_.pool))
		delete(in_.pool, a)
	}
	if in_.nodes != nil {
		mem.zero_explicit(raw_data(in_.nodes), len(in_.nodes) * size_of(ci.Node))
		delete(in_.nodes, a)
	}
	mem.zero_explicit(in_, size_of(Inputs))
	free(in_, a)
}

@(private)
input_error :: proc(e: ci.Json_Error) -> Input_Error {
	switch e {
	case .None: return .None
	case .Invalid: return .Invalid_Json
	case .Duplicate_Key: return .Duplicate_Key
	case .Depth: return .Depth
	case .Count: return .Count
	case .Number: return .Number
	}
	return .Invalid_Json
}

@(private)
set_message :: proc(in_: ^Inputs, index: u32) -> Input_Error {
	node := in_.nodes[index]
	switch node.kind {
	case .Null: in_.message_kind = .Null
	case .Bool: in_.message_kind = .Bool
	case .Number: in_.message_kind = .Number
	case .String: in_.message_kind = .String
	case .Array: in_.message_kind = .Array
	case .Object: in_.message_kind = .Object
	}
	w := ci.Writer{out = in_.message[:]}
	// A string is decoded once. Every other value keeps its canonical JSON.
	ok := ci.write(&w, node.text) if node.kind == .String else ci.write_value(&w, in_.nodes, index)
	if !ok {return .Incoming_Limit}
	in_.message_len = w.used
	return .None
}

// An explicit message replaces the variables member named message.
prepare_inputs :: proc(variables: []u8, has_variables: bool, message: []u8, has_message: bool, a: mem.Allocator) -> (^Inputs, Input_Error) {
	v := variables if has_variables else nil
	m := message if has_message else nil
	if len(v) > MAX_RAW_BYTES || len(m) > MAX_RAW_BYTES - len(v) {return nil, .Too_Large}
	in_, err := new(Inputs, a)
	if err != nil {return nil, .Out_Of_Memory}
	in_.allocator = a
	ok := false
	defer if !ok {release_inputs(in_)}
	in_.pool, err = make([]u8, len(v) + len(m) + 1, a)
	if err != nil {return nil, .Out_Of_Memory}
	in_.nodes, err = make([]ci.Node, ci.MAX_NODES, a)
	if err != nil {return nil, .Out_Of_Memory}
	r := ci.Reader{nodes = in_.nodes, pool = in_.pool, count = 1}
	root, explicit: u32
	if has_variables {
		parsed: bool
		root, parsed = ci.read_document(&r, v)
		if !parsed {return nil, input_error(ci.json_error(&r))}
		if in_.nodes[root].kind != .Object {return nil, .Not_Object}
	}
	if has_message {
		parsed: bool
		explicit, parsed = ci.read_document(&r, m)
		if !parsed {return nil, input_error(ci.json_error(&r))}
	}
	member: u32
	if root != 0 {
		for at := in_.nodes[root].first; at != 0; at = in_.nodes[at].next {
			node := in_.nodes[at]
			if node.key == "message" {
				member = at
				continue
			}
			if node.kind != .String {return nil, .Non_Text_Binding}
			if in_.n_pairs >= MAX_BINDINGS {return nil, .Binding_Count}
			in_.pairs[in_.n_pairs] = {node.key, node.text}
			in_.n_pairs += 1
		}
	}
	chosen := explicit if explicit != 0 else member
	if chosen != 0 {
		if e := set_message(in_, chosen); e != .None {return nil, e}
	}
	ok = true
	return in_, .None
}

@(private)
frame :: proc(h: ^sha2.Context_256, s: string) {
	n := u64(len(s))
	length: [8]u8
	for i in 0 ..< 8 {length[i] = u8(n >> u64(56 - 8 * i))}
	sha2.update(h, length[:])
	sha2.update(h, transmute([]u8)s)
}

// Visit names in byte order without reordering the borrowed storage.
@(private)
next_name :: proc(names: []string, previous: int) -> int {
	best := -1
	for name, i in names {
		if previous >= 0 && name <= names[previous] {continue}
		if best < 0 || name < names[best] {best = i}
	}
	return best
}

// Length framed and independent of member or option order. The message type is
// part of the identity, so a string and equal JSON text stay different.
fingerprint :: proc(in_: ^Inputs, dependencies: []string) -> (out: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	kind := [1]u8{u8(in_.message_kind)}
	sha2.update(&h, kind[:])
	frame(&h, incoming(in_))
	names: [MAX_BINDINGS]string
	for p, i in in_.pairs[:in_.n_pairs] {names[i] = p.name}
	frame(&h, "bindings")
	for at := next_name(names[:in_.n_pairs], -1); at >= 0; at = next_name(names[:in_.n_pairs], at) {
		frame(&h, names[at])
		frame(&h, in_.pairs[at].value)
	}
	frame(&h, "dependencies")
	for at := next_name(dependencies, -1); at >= 0; at = next_name(dependencies, at) {
		frame(&h, dependencies[at])
	}
	sha2.final(&h, out[:])
	return
}
