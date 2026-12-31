package x

import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import soc "../soceffects"
import "spec"

READER_SDK_BYTES :: 8 * 1024 * 1024

Reader_Failure_Mode :: enum u8 {Fail, Output}

@(private)
reader_id :: proc(root: string) -> spec.ID {
	for id in ([?]spec.ID{.account_me, .posts, .search_posts, .following_timeline}) {
		row := spec.get(id)
		if root == row.root {return id}
	}
	return .Invalid
}

@(private)
Reader_Selection :: struct {
	fields: [spec.MAX_PROJECTION_FIELDS]spec.Projection_Field,
	count: int,
}

@(private)
reader_add_field :: proc(s: ^Reader_Selection, parent: u16, name, alias: string) -> (u16, bool) {
	if name == "" || s.count == len(s.fields) {return 0, false}
	s.fields[s.count] = {name, alias, parent}
	s.count += 1
	return u16(s.count), true
}

@(private)
reader_operands :: proc(id: spec.ID, args: [spec.MAX_ARGS]spec.Value, s: ^Reader_Selection,
                        alias: string, a: mem.Allocator) -> (spec.Operands, bool) {
	p := spec.Projection{alias, s.fields[:s.count]}
	o := spec.Operands{id = id, args = spec.arguments(id, args), timeout_ms = 30000, projection = p}
	if spec.validate(id, o) != .Extended {return {}, false}
	fields, err := make([]spec.Projection_Field, s.count, a)
	if err != nil {return {}, false}
	copy(fields, p.fields)
	o.projection.fields = fields
	return o, true
}

@(private)
Reader_Query :: struct {
	rest: string,
	allocator: mem.Allocator,
}

@(private)
reader_space :: proc(p: ^Reader_Query) {
	for len(p.rest) > 0 {
		switch p.rest[0] {
		case ' ', '\t', '\r', '\n', ',': p.rest = p.rest[1:]
		case '#':
			n := strings.index_any(p.rest, "\r\n")
			p.rest = p.rest[n:] if n >= 0 else ""
		case: return
		}
	}
}

@(private)
reader_take :: proc(p: ^Reader_Query, c: u8) -> bool {
	reader_space(p)
	if len(p.rest) == 0 || p.rest[0] != c {return false}
	p.rest = p.rest[1:]
	return true
}

@(private)
reader_name :: proc(p: ^Reader_Query) -> string {
	reader_space(p)
	for c, i in transmute([]u8)p.rest {
		if c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		   (i > 0 && c >= '0' && c <= '9') {continue}
		name := p.rest[:i]
		p.rest = p.rest[i:]
		return name
	}
	name := p.rest
	p.rest = ""
	return name
}

@(private)
reader_literal :: proc(p: ^Reader_Query, kind: spec.Kind) -> (spec.Value, bool) {
	#partial switch kind {
	case .IDs:
		if !reader_take(p, '[') {return nil, false}
		list: [100]string
		n := 0
		for !reader_take(p, ']') {
			if n == len(list) {return nil, false}
			v, ok := reader_literal(p, .ID)
			if !ok {return nil, false}
			list[n], _ = v.(string)
			n += 1
		}
		ids, err := make([]string, n, p.allocator)
		if err != nil {return nil, false}
		copy(ids, list[:n])
		return ids, true
	case .Bool:
		switch reader_name(p) {
		case "true": return true, true
		case "false": return false, true
		}
	case .Int, .Text, .Cursor, .ID:
		reader_space(p)
		t := json.make_tokenizer(p.rest, .JSON, true)
		token, err := json.get_token(&t)
		if err != nil || len(token.text) == 0 {return nil, false}
		if kind == .Int {
			if token.kind != .Integer {return nil, false}
			n, ok := strconv.parse_u64(token.text, 10)
			if !ok {return nil, false}
			p.rest = p.rest[len(token.text):]
			return n, true
		}
		if token.kind != .String || soc.preflight_json(token.text, soc.json_bounds(spec.MAX_DOCUMENT), p.allocator) != .Valid {
			return nil, false
		}
		value, unquoted := json.unquote_string(token, .JSON, p.allocator)
		if unquoted != nil {return nil, false}
		p.rest = p.rest[len(token.text):]
		return value, true
	}
	return nil, false
}

@(private)
reader_query_fields :: proc(p: ^Reader_Query, s: ^Reader_Selection, parent: u16, depth: int) -> bool {
	if depth > spec.MAX_PROJECTION_DEPTH {return false}
	first := s.count
	for !reader_take(p, '}') {
		name := reader_name(p)
		if name == "" {return false}
		alias := ""
		if reader_take(p, ':') {alias, name = name, reader_name(p)}
		child, ok := reader_add_field(s, parent, name, alias)
		if !ok {return false}
		if reader_take(p, '{') && !reader_query_fields(p, s, child, depth + 1) {return false}
	}
	return s.count > first
}

// Admits one literal query. Names and decoded strings borrow the document or
// the caller arena. Keep both alive through execution.
lower_read :: proc(source: string, a: mem.Allocator) -> (spec.Operands, bool) {
	if len(source) == 0 || len(source) > spec.MAX_DOCUMENT || !utf8.valid_string(source) {return {}, false}
	p := Reader_Query{source, a}
	if !reader_take(&p, '{') {
		if reader_name(&p) != "query" {return {}, false}
		_ = reader_name(&p)
		if !reader_take(&p, '{') {return {}, false}
	}
	root := reader_name(&p)
	if root == "" {return {}, false}
	alias := ""
	if reader_take(&p, ':') {alias, root = root, reader_name(&p)}
	id := reader_id(root)
	if id == .Invalid {return {}, false}
	args: [spec.MAX_ARGS]spec.Value
	if reader_take(&p, '(') {
		for {
			key := reader_name(&p)
			i := spec.parameter_index(id, key)
			if i < 0 || args[i] != nil || !reader_take(&p, ':') {return {}, false}
			v, ok := reader_literal(&p, spec.get(id).parameters[i].kind)
			if !ok {return {}, false}
			args[i] = v
			if reader_take(&p, ')') {break}
		}
	}
	s: Reader_Selection
	if !reader_take(&p, '{') || !reader_query_fields(&p, &s, 0, 1) || !reader_take(&p, '}') {return {}, false}
	reader_space(&p)
	if p.rest != "" {return {}, false}
	return reader_operands(id, args, &s, alias, a)
}

@(private)
reader_tree :: proc(node: soc.JSON_Node, s: ^Reader_Selection, parent: u16, depth: int) -> bool {
	if node.kind != .Object || len(node.items) == 0 || depth > spec.MAX_PROJECTION_DEPTH {return false}
	for child, i in node.items {
		index, ok := reader_add_field(s, parent, node.keys[i], "")
		if !ok {return false}
		if child.kind == .Bool && child.flag {continue}
		if !reader_tree(child, s, index, depth + 1) {return false}
	}
	return true
}

@(private)
reader_path :: proc(s: ^Reader_Selection, path: string) -> bool {
	if len(path) == 0 || len(path) > spec.MAX_PROJECTION_PATH {return false}
	parent: u16
	remaining := path
	for _ in 0 ..< spec.MAX_PROJECTION_DEPTH {
		name, sep, rest := strings.partition(remaining, ".")
		if name == "" {return false}
		index: u16
		for entry, i in s.fields[:s.count] {
			if entry.parent == parent && entry.field == name {index = u16(i+1); break}
		}
		if index != 0 {
			if sep == "" {return false}
			has_child := false
			for entry in s.fields[index:s.count] {
				if entry.parent == index {has_child = true; break}
			}
			if !has_child {return false}
		} else {
			ok: bool
			index, ok = reader_add_field(s, parent, name, "")
			if !ok {return false}
		}
		if sep == "" {return true}
		parent, remaining = index, rest
	}
	return false
}

// The trusted template resolver is a separate host boundary. This decoder
// accepts literal queryTemplate or typed arguments and selection, exclusively.
lower_sdk_read :: proc(source: string, a: mem.Allocator) -> (spec.Operands, Reader_Failure_Mode, bool) {
	if len(source) > READER_SDK_BYTES {return {}, .Fail, false}
	if reader_preflight_sdk(source, a) != .Valid {return {}, .Fail, false}
	root, parsed := soc.decode_json(source, soc.json_bounds(READER_SDK_BYTES), a)
	if parsed != .Valid || root.kind != .Object {return {}, .Fail, false}
	mode := Reader_Failure_Mode.Fail
	for value, i in root.items {
		switch root.keys[i] {
		case "version": if value.kind != .String || value.text != "1" {return {}, .Fail, false}
		case "providerFailure":
			if value.kind != .String || (value.text != "fail" && value.text != "output") {return {}, .Fail, false}
			if value.text == "output" {mode = .Output}
		case "queryTemplate", "operation", "arguments", "select", "selection":
		case: return {}, .Fail, false
		}
	}
	template, query := soc.json_member(root, "queryTemplate")
	operation, has_operation := soc.json_member(root, "operation")
	arguments, has_args := soc.json_member(root, "arguments")
	tree, has_tree := soc.json_member(root, "select")
	paths, has_paths := soc.json_member(root, "selection")
	if query {
		if has_operation || has_args || has_tree || has_paths || template.kind != .String {return {}, .Fail, false}
		o, ok := lower_read(template.text, a)
		return o, mode if ok else .Fail, ok
	}
	id := reader_id(operation.text)
	if !has_operation || operation.kind != .String || id == .Invalid ||
	   (has_tree && has_paths) || (has_args && arguments.kind != .Object) {return {}, .Fail, false}
	args_text := buffer_start(spec.MAX_DOCUMENT, a)
	if has_args {write_node(&args_text, arguments)}
	if args_text.failed {return {}, .Fail, false}
	args, ok := decode_arguments(id, buffer_text(&args_text), a)
	if !ok {return {}, .Fail, false}
	s: Reader_Selection
	switch {
	case has_tree:
		if !reader_tree(tree, &s, 0, 1) {return {}, .Fail, false}
	case has_paths:
		if paths.kind != .Array || len(paths.items) == 0 || len(paths.items) > spec.MAX_PROJECTION_FIELDS {
			return {}, .Fail, false
		}
		for path in paths.items {
			if path.kind != .String || !reader_path(&s, path.text) {return {}, .Fail, false}
		}
	case:
		defaults := []string{"posts.id", "posts.text", "posts.createdAt", "pageInfo.resultCount", "pageInfo.nextToken"}
		if id == .account_me {defaults = {"id", "username", "name"}}
		for path in defaults {
			if !reader_path(&s, path) {return {}, .Fail, false}
		}
	}
	o, checked := reader_operands(id, args, &s, "", a)
	return o, mode if checked else .Fail, checked
}

@(private)
reader_preflight_sdk :: proc(raw: string, a: mem.Allocator) -> soc.JSON_Result {
	bounds := soc.json_bounds(READER_SDK_BYTES)
	if result := soc.preflight_json(raw, bounds, a); result != .Valid {return result}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	work := INPUT_KEY_WORK
	return reader_input_key_check(raw, &work, bounds.members, mem.dynamic_arena_allocator(&arena))
}


@(private)
reader_input_key_check :: proc(raw: string, work: ^int, members: int, a: mem.Allocator) -> soc.JSON_Result {
	tokens := json.make_tokenizer(raw, .JSON, true)
	first, err := json.get_token(&tokens)
	if err != nil {return .Invalid}
	return check_input_keys(&tokens, first, work, members, a)
}
