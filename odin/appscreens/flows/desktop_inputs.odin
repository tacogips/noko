#+build darwin
package flows_screen

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import ph "../../planhost"
import rh "../../runhost"

@(private)
CATALOG_VALUE_MAX :: 4096
@(private)
CATALOG_ID_MAX :: 128
@(private)
CATALOG_INPUT_BYTES :: ph.MAX_INPUT_BYTES + ph.MAX_INPUT_BINDINGS*3 + ph.MAX_INPUT_DEPENDENCIES*(CATALOG_ID_MAX+2)

@(private)
Input_Editor :: struct {
	set: ph.Input_Set,
}

@(private)
inputs_clear :: proc(e: ^Input_Editor, a: mem.Allocator) {
	for pair in e.set.pairs[:e.set.n_pairs] {
		delete(pair.name, a)
		wipe_text(pair.value, a)
	}
	for id in e.set.dependencies[:e.set.n_dependencies] {delete(id, a)}
	e^ = {}
}

@(private)
wipe_text :: proc(text: string, a: mem.Allocator) {
	if len(text) == 0 {return}
	mem.zero_explicit(raw_data(text), len(text))
	delete(text, a)
}

@(private)
input_pair :: proc(e: ^Input_Editor, name, value: string, a: mem.Allocator) -> bool {
	if !rh.catalog_id_valid(name) || len(value) > CATALOG_VALUE_MAX ||
	   !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 {return false}
	for b in e.set.pairs[:e.set.n_pairs] {if name == b.name {return false}}
	name_copy, ne := strings.clone(name, a)
	if ne != nil {return false}
	value_copy, ve := strings.clone(value, a)
	if ve != nil {
		delete(name_copy, a)
		return false
	}
	if ph.input_add_binding(&e.set, name_copy, value_copy) != .None {
		delete(name_copy, a)
		wipe_text(value_copy, a)
		return false
	}
	return true
}

@(private)
input_dependency :: proc(e: ^Input_Editor, id: string, a: mem.Allocator) -> bool {
	if !rh.catalog_id_valid(id) {return false}
	for previous in e.set.dependencies[:e.set.n_dependencies] {if previous == id {return false}}
	owned, err := strings.clone(id, a)
	if err != nil {return false}
	if ph.input_add_dependency(&e.set, owned) != .None {
		delete(owned, a)
		return false
	}
	return true
}

@(private)
input_remove :: proc(e: ^Input_Editor, i: int, dependency: bool, a: mem.Allocator) -> bool {
	s := &e.set
	if dependency {
		if i < 0 || i >= s.n_dependencies {return false}
		delete(s.dependencies[i], a)
		s.n_dependencies -= 1
		copy(s.dependencies[i:], s.dependencies[i+1:s.n_dependencies+1])
		s.dependencies[s.n_dependencies] = ""
	} else {
		if i < 0 || i >= s.n_pairs {return false}
		pair := s.pairs[i]
		s.bytes -= len(pair.name) + len(pair.value)
		delete(pair.name, a)
		wipe_text(pair.value, a)
		s.n_pairs -= 1
		copy(s.pairs[i:], s.pairs[i+1:s.n_pairs+1])
		s.pairs[s.n_pairs] = {}
	}
	return true
}

// Each record has its kind and one NUL terminator. The first equals delimits
// the name. The remainder is exact, including a zero-length value.
@(private)
encode_inputs :: proc(e: ^Input_Editor, a: mem.Allocator) -> ([]u8, bool) {
	size := 0
	for p in e.set.pairs[:e.set.n_pairs] {size += 3 + len(p.name) + len(p.value)}
	for id in e.set.dependencies[:e.set.n_dependencies] {size += 2 + len(id)}
	if size > CATALOG_INPUT_BYTES {return nil, false}
	buf, err := make([]u8, size, a)
	if err != nil {return nil, false}
	at := 0
	for p in e.set.pairs[:e.set.n_pairs] {
		buf[at] = 'p'
		at += 1
		at += copy(buf[at:], p.name)
		buf[at] = '='
		at += 1
		at += copy(buf[at:], p.value)
		buf[at] = 0
		at += 1
	}
	for id in e.set.dependencies[:e.set.n_dependencies] {
		buf[at] = 'd'
		at += 1
		at += copy(buf[at:], id)
		buf[at] = 0
		at += 1
	}
	return buf, true
}

@(private)
decode_inputs :: proc(data: []u8, a: mem.Allocator) -> (Input_Editor, bool) {
	if len(data) > CATALOG_INPUT_BYTES {return {}, false}
	out: Input_Editor
	text := string(data)
	for text != "" {
		entry, rest, terminated := cut_field(text, 0)
		if !terminated || len(entry) < 2 {break}
		ok := false
		switch entry[0] {
		case 'p':
			name, value, has := cut_field(entry[1:], '=')
			ok = has && input_pair(&out, name, value, a)
		case 'd':
			ok = input_dependency(&out, entry[1:], a)
		}
		if !ok {break}
		text = rest
	}
	if text != "" {
		inputs_clear(&out, a)
		return {}, false
	}
	return out, true
}

@(private)
cut_field :: proc(text: string, delimiter: u8) -> (string, string, bool) {
	at := strings.index_byte(text, delimiter)
	if at < 0 {return "", "", false}
	return text[:at], text[at+1:], true
}
