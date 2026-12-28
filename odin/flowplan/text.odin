package flowplan

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// Replacement of the text of one root literal node. It edits literal output
// only. Every byte outside the selected string token is copied verbatim.

TEXT_EDIT_MAX_BYTES :: 4096
TEXT_EDIT_MAX_SOURCE :: 1048576

Text_Edit_Error :: enum u8 {
	None,
	Invalid_Source,
	Invalid_Text,
	Missing_Node,
	Ambiguous_Node,
	Unsupported_Node,
	Unchanged,
	Too_Large,
	Out_Of_Memory,
}

@(private)
valid_edit_text :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > TEXT_EDIT_MAX_BYTES || !utf8.valid_string(text) {return false}
	if strings.index_byte(text, 0) >= 0 {return false}
	return len(strings.trim_space(text)) != 0
}

// JSON encoding of one string. dst may be empty to measure only.
@(private)
encode_text :: proc(text: string, dst: []u8) -> int {
	put :: proc(dst: []u8, n: ^int, b: u8) {
		if n^ < len(dst) {dst[n^] = b}
		n^ += 1
	}
	hex := "0123456789abcdef"
	n := 0
	put(dst, &n, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		short: u8
		switch c {
		case '"': short = '"'
		case '\\': short = '\\'
		case '\n': short = 'n'
		case '\r': short = 'r'
		case '\t': short = 't'
		}
		if short != 0 {
			put(dst, &n, '\\')
			put(dst, &n, short)
		} else if c < 0x20 {
			put(dst, &n, '\\')
			put(dst, &n, 'u')
			put(dst, &n, '0')
			put(dst, &n, '0')
			put(dst, &n, hex[c >> 4])
			put(dst, &n, hex[c & 15])
		} else {
			put(dst, &n, c)
		}
	}
	put(dst, &n, '"')
	return n
}

// Select the text token of exactly one root literal node. An empty node_id
// selects only a sole eligible node. An explicit miss never defaults.
@(private)
select_text_token :: proc(s: ^Schema, node_id: string) -> (u32, Text_Edit_Error) {
	// Inherited definitions stay out of reach.
	if lookup_member(s, 0, "extends") != 0 {return 0, .Unsupported_Node}
	nodes := lookup_member(s, 0, "nodes")
	if nodes == 0 {return 0, .Missing_Node}
	chosen: u32
	matched := 0
	for j := nodes + 1; j < s.tape[nodes].next; j = s.tape[j].next {
		id := lookup_member(s, j, "id")
		kind := lookup_member(s, j, "kind")
		text := lookup_member(s, j, "text")
		literal := kind != 0 && decoded(s, kind) == "literal" && text != 0 && s.tape[text].kind == .Text
		if node_id == "" {
			if !literal {continue}
		} else if id == 0 || decoded(s, id) != node_id {
			continue
		}
		matched += 1
		if matched > 1 {return 0, .Ambiguous_Node}
		if !literal {return 0, .Unsupported_Node}
		chosen = text
	}
	if matched == 0 {return 0, .Missing_Node}
	return chosen, .None
}

// The caller owns the returned bytes and releases them with a. source, bindings
// and text are borrowed for this call. Failure returns nil.
replace_literal_text :: proc(source: []u8, bindings: []Binding, node_id, text: string, a: mem.Allocator) -> (result: []u8, err: Text_Edit_Error) {
	if !valid_edit_text(text) {return nil, .Invalid_Text}
	if len(source) == 0 || len(source) > TEXT_EDIT_MAX_SOURCE {return nil, .Invalid_Source}
	p, problem := prepare(source, bindings, a)
	if p == nil {
		if problem.phase == .Out_Of_Memory {return nil, .Out_Of_Memory}
		// Missing bindings keep inherited or bound text out of reach.
		return nil, .Invalid_Source
	}
	defer discard(&p)
	return replace_literal_in_schema(&p.schema,node_id,text,a)
}

// The catalog has already verified the canonical tree and compiled this
// document's projection. Only an inline root literal is editable here.
replace_bundle_literal_text :: proc(source: []u8, node_id, text: string, a: mem.Allocator) -> ([]u8, Text_Edit_Error) {
	if !valid_edit_text(text) {return nil, .Invalid_Text}
	if len(source) == 0 || len(source) > TEXT_EDIT_MAX_SOURCE {return nil, .Invalid_Source}
	s: Schema
	err := bundle_scan(source,&s,a)
	defer bundle_scan_release(&s,a)
	if err == .Out_Of_Memory {return nil, .Out_Of_Memory}
	if err != .None {return nil, .Invalid_Source}
	nodes := lookup_member(&s,0,"nodes")
	if nodes != 0 {
		if s.tape[nodes].kind != .Array {return nil, .Invalid_Source}
		for node := nodes+1; node < s.tape[nodes].next; node = s.tape[node].next {
			if s.tape[node].kind != .Object {return nil, .Invalid_Source}
		}
	}
	return replace_literal_in_schema(&s,node_id,text,a)
}

@(private)
replace_literal_in_schema :: proc(s: ^Schema, node_id, text: string, a: mem.Allocator) -> ([]u8, Text_Edit_Error) {
	source := s.source
	token, selected := select_text_token(s, node_id)
	if selected != .None {return nil, selected}
	if decoded(s, token) == text {return nil, .Unchanged}
	start, end := int(s.tape[token].start), int(s.tape[token].end)
	if start < 0 || end > len(source) || end - start < 2 || source[start] != '"' || source[end - 1] != '"' {
		return nil, .Invalid_Source
	}
	encoded := encode_text(text, nil)
	kept := len(source) - (end - start)
	if encoded > TEXT_EDIT_MAX_SOURCE - kept {return nil, .Too_Large}
	out, alloc_err := make([]u8, kept + encoded, a)
	if alloc_err != nil {return nil, .Out_Of_Memory}
	copy(out, source[:start])
	_ = encode_text(text, out[start:start + encoded])
	copy(out[start + encoded:], source[end:])
	return out, .None
}
