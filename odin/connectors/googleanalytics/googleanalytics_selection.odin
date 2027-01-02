package googleanalytics

import "core:mem"
import "core:strings"
import strict "../../authusers/strictjson"
import spec "spec"

@(private)
Selection_Node :: struct {
	field, key: string,
	children: [dynamic]Selection_Node,
}

@(private)
Selection_Parser :: struct {
	source: string,
	at, fields: int,
	a: mem.Allocator,
}

@(private)
space :: proc(p: ^Selection_Parser) {
	for p.at < len(p.source) {
		switch p.source[p.at] {
		case ' ', '\t', '\r', '\n', ',': p.at += 1
		case '#':
			for p.at < len(p.source) && p.source[p.at] != '\n' do p.at += 1
		case: return
		}
	}
}

@(private)
take :: proc(p: ^Selection_Parser, char: u8) -> bool {
	space(p)
	if p.at >= len(p.source) || p.source[p.at] != char do return false
	p.at += 1
	return true
}

@(private)
name :: proc(p: ^Selection_Parser) -> string {
	space(p)
	start := p.at
	for p.at < len(p.source) {
		c := p.source[p.at]
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '_' || p.at > start && c >= '0' && c <= '9') do break
		p.at += 1
	}
	return p.source[start:p.at]
}

@(private)
unwrapped :: proc(model: string) -> string {
	return strings.trim(model, "[]!")
}

@(private)
field_type :: proc(type_name, field: string) -> string {
	model := unwrapped(type_name)
	if strings.has_suffix(model, "Connection") {
		switch field {
		case "nodes": return model[:len(model)-len("Connection")]
		case "pageInfo": return "PageInfo"
		}
	}
	for item in spec.model_fields(model) {
		if item.name == field do return item.type_name
	}
	// JSON root operations can select the whole scalar.
	return ""
}

@(private)
destroy_selection :: proc(fields: ^[dynamic]Selection_Node) {
	for &field in fields^ {
		destroy_selection(&field.children)
	}
	delete(fields^)
	fields^ = {}
}

// The caller owns the returned tree. Field and alias names borrow p.source.
@(private)
selected :: proc(p: ^Selection_Parser, model: string, depth: int, braces: bool) -> ([dynamic]Selection_Node, bool) {
	if depth > spec.MAX_DEPTH do return nil, false
	fields, err := make([dynamic]Selection_Node, 0, 0, p.a)
	if err != nil do return nil, false
	published := false
	defer if !published do destroy_selection(&fields)
	for {
		space(p)
		if braces && take(p, '}') do break
		if p.at == len(p.source) {
			if braces do return nil, false
			break
		}
		key := name(p)
		if key == "" || p.fields == 4096 do return nil, false
		p.fields += 1
		for existing in fields {
			if existing.key == key do return nil, false
		}
		field := key
		if take(p, ':') do field = name(p)
		child_model := field_type(model, field)
		if child_model == "" do return nil, false
		has_nested := take(p, '{')
		child_name := unwrapped(child_model)
		is_object := len(spec.model_fields(child_name)) != 0 || strings.has_suffix(child_name, "Connection")
		if has_nested != is_object do return nil, false
		if _, append_error := append(&fields, Selection_Node{field = field, key = key}); append_error != nil do return nil, false
		if has_nested {
			child, ok := selected(p, child_model, depth+1, true)
			if !ok do return nil, false
			fields[len(fields)-1].children = child
		}
	}
	if len(fields) == 0 do return nil, false
	published = true
	return fields, true
}

// The caller owns the returned tree. Names remain borrowed from text.
@(private)
selection :: proc(text: spec.Selection, row: spec.Row, a: mem.Allocator) -> ([dynamic]Selection_Node, bool) {
	if text == "" do return nil, true
	p := Selection_Parser{source = string(text), a = a}
	braces := take(&p, '{')
	nodes, ok := selected(&p, row.model, 2, braces)
	if !ok do return nil, false
	space(&p)
	if p.at != len(text) {
		destroy_selection(&nodes)
		return nil, false
	}
	return nodes, true
}

@(private)
project :: proc(w: ^Writer, node: strict.Node, fields: []Selection_Node, a: mem.Allocator) -> bool {
	if len(fields) == 0 || node.kind == .Null do return json_value(w, node, a)
	if node.kind == .Array {
		byte(w, '[')
		for item, i in node.items {
			if i != 0 do byte(w, ',')
			if !project(w, item, fields, a) do return false
		}
		byte(w, ']')
		return !w.full
	}
	if node.kind != .Object do return false
	byte(w, '{')
	for field, i in fields {
		if i != 0 do byte(w, ',')
		quoted(w, field.key)
		byte(w, ':')
		child, _ := strict.member(node, field.field)
		if !project(w, child, field.children[:], a) do return false
	}
	byte(w, '}')
	return !w.full
}

@(private)
redact_node :: proc(node: ^strict.Node, token: string, a: mem.Allocator) -> bool {
	remaining := spec.MAX_REPLY
	return redact_walk(node, token, a, &remaining)
}

@(private)
redact_walk :: proc(node: ^strict.Node, token: string, a: mem.Allocator, remaining: ^int) -> bool {
	if token == "" do return true
	for key in node.keys {
		if strings.contains(key, token) do return false
	}
	if node.kind == .String && strings.contains(node.text, token) {
		size, valid := redaction_size(node.text, token, remaining^)
		if !valid do return false
		buf, err := make([]u8, size, a)
		if err != nil do return false
		remaining^ -= size
		text := node.text
		w := Writer{bytes = buf}
		for {
			start := strings.index(text, token)
			if start < 0 {
				put(&w, text)
				break
			}
			put(&w, text[:start])
			put(&w, "[REDACTED]")
			text = text[redaction_end(text, token, start):]
		}
		if w.full do return false
		node.text = string(buf)
	}
	for &item in node.items {
		if !redact_walk(&item, token, a, remaining) do return false
	}
	return true
}

@(private)
redaction_size :: proc(value, token: string, cap: int) -> (int, bool) {
	text := value
	n := 0
	for {
		start := strings.index(text, token)
		if start < 0 do return n+len(text), len(text) <= cap-n
		added := start+len("[REDACTED]")
		if added > cap-n do return 0, false
		n += added
		text = text[redaction_end(text, token, start):]
	}
}

@(private)
redaction_end :: proc(text, token: string, start: int) -> int {
	end := start+len(token)
	for next := start+1; next < end && next <= len(text)-len(token); next += 1 {
		if text[next:next+len(token)] == token do end = next+len(token)
	}
	return end
}
