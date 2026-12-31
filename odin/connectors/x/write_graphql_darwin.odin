package x

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import soc "../soceffects"
import "spec"

Write_Diagnostic :: enum u8 {Invalid, Unsupported, Valid}

// The host opens private input and resolves checked file references before
// passing them here. This foreground decoder opens no paths and reads no keys.
Write_Input :: struct {
	files: []spec.File_Ref,
	protected_document: bool,
}

@(private)
Write_Parser :: struct {
	text: string,
	at: int,
	a: mem.Allocator,
}

@(private)
write_space :: proc(p: ^Write_Parser) {
	for p.at < len(p.text) {
		switch p.text[p.at] {
		case ' ', '\t', '\n', '\r', ',': p.at += 1
		case '#':
			for p.at < len(p.text) && p.text[p.at] != '\r' && p.text[p.at] != '\n' {p.at += 1}
		case: return
		}
	}
}

@(private)
write_take :: proc(p: ^Write_Parser, ch: u8) -> bool {
	write_space(p)
	if p.at == len(p.text) || p.text[p.at] != ch {return false}
	p.at += 1
	return true
}

@(private)
write_ident :: proc(p: ^Write_Parser) -> string {
	write_space(p)
	start := p.at
	for p.at < len(p.text) {
		c := p.text[p.at]
		if !(c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		     p.at > start && c >= '0' && c <= '9') {break}
		p.at += 1
	}
	value := p.text[start:p.at]
	return value if write_name(value) else ""
}

@(private)
write_literal_string :: proc(p: ^Write_Parser) -> (soc.JSON_Node, bool) {
	write_space(p)
	start := p.at
	if !write_take(p, '"') {return {}, false}
	for p.at < len(p.text) {
		c := p.text[p.at]
		p.at += 1
		if c == '"' {
			node, checked := soc.decode_json(p.text[start:p.at], soc.json_bounds(spec.MAX_DOCUMENT), p.a)
			return node, checked == .Valid && node.kind == .String
		}
		if c == '\\' {
			if p.at == len(p.text) {return {}, false}
			p.at += 1
		}
	}
	return {}, false
}

@(private)
Write_Type :: enum u8 {Invalid, String, ID, Boolean, Int, PostAttachmentInput}

@(private)
Write_Variable :: struct {
	name: string,
	kind: Write_Type,
	list, required, used, supplied: bool,
	value: soc.JSON_Node,
}

@(private)
write_variable :: proc(p: ^Write_Parser, variables: soc.JSON_Node) -> (Write_Variable, bool) {
	if !write_take(p, '$') {return {}, false}
	name := write_ident(p)
	if name == "" || !write_take(p, ':') {return {}, false}
	list := write_take(p, '[')
	kind: Write_Type
	switch write_ident(p) {
	case "String": kind = .String
	case "ID": kind = .ID
	case "Boolean": kind = .Boolean
	case "Int": kind = .Int
	case "PostAttachmentInput": kind = .PostAttachmentInput
	case: return {}, false
	}
	if list {
		if (kind != .ID && kind != .PostAttachmentInput) || !write_take(p, '!') ||
		   !write_take(p, ']') {return {}, false}
	} else if kind == .PostAttachmentInput {return {}, false}
	required := write_take(p, '!')
	value, supplied := soc.json_member(variables, name)
	if required && value.kind == .Null {return {}, false}
	return {name = name, kind = kind, list = list, required = required, supplied = supplied, value = value}, true
}

@(private)
write_arg_type :: proc(parameter: spec.Parameter) -> Write_Type {
	#partial switch parameter.kind {
	case .Bool: return .Boolean
	case .Int: return .Int
	case .Attachments: return .PostAttachmentInput
	case .JSON, .File: return .String
	}
	switch parameter.name {
	case "text", "name", "title", "mediaCategory", "mediaType", "description", "type",
	     "classification", "noteText", "altText", "languageCode", "url", "fromDate", "toDate",
	     "eventType", "filter", "tag", "messageId", "encodedMessageCreateEvent",
	     "encodedMessageEventSignature", "conversationToken":
		return .String
	}
	return .ID
}

@(private)
write_attachment_literal :: proc(p: ^Write_Parser) -> (soc.JSON_Node, bool) {
	if !write_take(p, '{') {return {}, false}
	keys: [3]string
	nodes: [3]soc.JSON_Node
	count := 0
	for !write_take(p, '}') {
		if count == len(keys) {return {}, false}
		key := write_ident(p)
		if (key != "kind" && key != "filePath" && key != "altText") || !write_take(p, ':') {return {}, false}
		for prior in keys[:count] {if key == prior {return {}, false}}
		node, ok := write_literal_string(p)
		if !ok {return {}, false}
		keys[count], nodes[count] = key, node
		count += 1
	}
	owned_keys, key_error := make([]string, count, p.a)
	if key_error != nil {return {}, false}
	owned_nodes, node_error := make([]soc.JSON_Node, count, p.a)
	if node_error != nil {return {}, false}
	copy(owned_keys, keys[:count])
	copy(owned_nodes, nodes[:count])
	return {kind = .Object, keys = owned_keys, items = owned_nodes}, true
}

@(private)
write_literal :: proc(p: ^Write_Parser, kind: Write_Type, list: bool) -> (soc.JSON_Node, bool) {
	write_space(p)
	if p.at == len(p.text) {return {}, false}
	if p.text[p.at] == 'n' {return {}, write_ident(p) == "null"}
	if list {
		if !write_take(p, '[') {return {}, false}
		nodes: [100]soc.JSON_Node
		limit := spec.MAX_ATTACHMENTS if kind == .PostAttachmentInput else len(nodes)
		count := 0
		for !write_take(p, ']') {
			if count == limit {return {}, false}
			node: soc.JSON_Node
			ok: bool
			if kind == .PostAttachmentInput {
				node, ok = write_attachment_literal(p)
			} else {
				node, ok = write_literal_string(p)
			}
			if !ok {return {}, false}
			nodes[count] = node
			count += 1
		}
		items, err := make([]soc.JSON_Node, count, p.a)
		if err != nil {return {}, false}
		copy(items, nodes[:count])
		return {kind = .Array, items = items}, true
	}
	#partial switch kind {
	case .String, .ID: return write_literal_string(p)
	case .Boolean:
		word := write_ident(p)
		return {kind = .Bool, flag = word == "true"}, word == "true" || word == "false"
	case .Int:
		start := p.at
		for p.at < len(p.text) && p.text[p.at] >= '0' && p.text[p.at] <= '9' {p.at += 1}
		number := p.text[start:p.at]
		return {kind = .Number, text = number},
		       len(number) > 0 && (len(number) == 1 || number[0] != '0')
	}
	return {}, false
}

@(private)
write_argument :: proc(p: ^Write_Parser, parameter: spec.Parameter,
                        variables: []Write_Variable) -> (node: soc.JSON_Node, omitted_variable, valid: bool) {
	kind := write_arg_type(parameter)
	list := parameter.kind == .IDs || parameter.kind == .Attachments
	if !write_take(p, '$') {
		literal, parsed := write_literal(p, kind, list)
		return literal, false, parsed
	}
	name := write_ident(p)
	for &v in variables {
		if v.name != name {continue}
		if v.kind != kind || v.list != list || parameter.required && !v.required {return {}, false, false}
		v.used = true
		return v.value, !v.supplied, true
	}
	return {}, false, false
}

@(private)
write_arg_value :: proc(node: soc.JSON_Node, parameter: spec.Parameter, files: ^[]spec.File_Ref,
                         a: mem.Allocator) -> (spec.Value, spec.Attachments, bool) {
	if node.kind == .Null {return nil, nil, !parameter.required}
	switch parameter.kind {
	case .Bool: return node.flag, nil, node.kind == .Bool
	case .Int:
		read: int
		n, ok := strconv.parse_u64(node.text, 10, &read)
		return n, nil, node.kind == .Number && ok && read == len(node.text)
	case .IDs:
		if node.kind != .Array || len(node.items) > 100 ||
		   len(node.items) == 0 && parameter.name != "additionalOwners" {return nil, nil, false}
		ids, err := make([]string, len(node.items), a)
		if err != nil {return nil, nil, false}
		for item, i in node.items {
			if item.kind != .String {return nil, nil, false}
			ids[i] = item.text
		}
		return ids, nil, true
	case .File:
		if node.kind != .String || len(files^) == 0 || files^[0].path != node.text {return nil, nil, false}
		ref := files^[0]
		files^ = files^[1:]
		return ref, nil, true
	case .Attachments:
		if node.kind != .Array || len(node.items) == 0 || len(node.items) > spec.MAX_ATTACHMENTS ||
		   len(node.items) != len(files^) {return nil, nil, false}
		raw := buffer_start(spec.MAX_DOCUMENT, a)
		write_node(&raw, node)
		if raw.failed {return nil, nil, false}
		attachments, ok := decode_attachments(buffer_text(&raw), files^, a)
		if !ok {return nil, nil, false}
		files^ = nil
		return nil, attachments, true
	case .JSON:
		if node.kind != .String || preflight_input_json(node.text, a) != .Valid {return nil, nil, false}
		return spec.Raw_JSON(node.text), nil, true
	case .Text, .ID, .Path, .Conversation, .Cursor:
		return node.text, nil, node.kind == .String
	case .Local_Input, .Invalid: return nil, nil, false
	}
	return nil, nil, false
}

@(private)
write_selection :: proc(p: ^Write_Parser, fields: ^[spec.MAX_PROJECTION_FIELDS]spec.Projection_Field,
                         count: ^int, parent: u16) -> bool {
	if !write_take(p, '{') {return false}
	start := count^
	for !write_take(p, '}') {
		if count^ == len(fields^) {return false}
		field := write_ident(p)
		if field == "" {return false}
		alias: string
		if write_take(p, ':') {alias, field = field, write_ident(p)}
		if field == "" {return false}
		index := count^
		fields^[index] = {field, alias, parent}
		count^ += 1
		write_space(p)
		if p.at < len(p.text) && p.text[p.at] == '{' {
			if parent != 0 || !write_selection(p, fields, count, u16(index+1)) {return false}
		}
	}
	return count^ > start
}

// Lower an ordinary mutation document or a bounded query/variables envelope.
// The issued grant comes from the caller, then must match write_right.
lower_write :: proc(source: string, a: mem.Allocator) -> (spec.Operands, bool) {
	o, diagnostic := lower_write_input(source, {}, a)
	return o, diagnostic == .Valid
}

lower_write_input :: proc(source: string, input: Write_Input, a: mem.Allocator) -> (spec.Operands, Write_Diagnostic) {
	if len(source) > spec.MAX_DOCUMENT || !utf8.valid_string(source) {return {}, .Invalid}
	document := source
	variables: soc.JSON_Node
	trimmed := strings.trim_space(source)
	if strings.has_prefix(trimmed, "{") {
		envelope, ok := decode_input_json(source, a)
		if !ok || envelope.kind != .Object {return {}, .Invalid}
		query, has_query := member_kind(envelope, "query", .String)
		if !has_query {return {}, .Invalid}
		document = query.text
		for key in envelope.keys {if key != "query" && key != "variables" {return {}, .Invalid}}
		variables, _ = soc.json_member(envelope, "variables")
		if variables.kind != .Null && variables.kind != .Object {return {}, .Invalid}
	}
	p := Write_Parser{text = document, a = a}
	head := write_ident(&p)
	if head == "query" || head == "subscription" {return {}, .Unsupported}
	if head != "mutation" {return {}, .Invalid}
	declarations: [32]Write_Variable
	declared := 0
	if !write_take(&p, '{') {
		write_ident(&p)
		if write_take(&p, '(') {
			for {
				if declared == len(declarations) {return {}, .Invalid}
				v, valid := write_variable(&p, variables)
				if !valid {return {}, .Invalid}
				for prior in declarations[:declared] {if prior.name == v.name {return {}, .Invalid}}
				declarations[declared] = v
				declared += 1
				if write_take(&p, ')') {break}
			}
		}
		if !write_take(&p, '{') {return {}, .Invalid}
	}
	for key in variables.keys {
		found := false
		for v in declarations[:declared] {if v.name == key {found = true; break}}
		if !found {return {}, .Invalid}
	}
	root := write_ident(&p)
	if root == "" {return {}, .Invalid}
	alias := root
	if write_take(&p, ':') {
		root = write_ident(&p)
		if root == "" {return {}, .Invalid}
	}
	id := spec.resolve_root(root)
	row := spec.get(id)
	if row.effect != .Write && row.effect != .Upload {return {}, .Unsupported}
	if id == .send_encrypted_chat_message && !input.protected_document {return {}, .Invalid}
	files := input.files
	o := spec.Operands{id = id, timeout_ms = 30000}
	values: [spec.MAX_ARGS]spec.Value
	seen: [spec.MAX_ARGS]bool
	if write_take(&p, '(') {
		for !write_take(&p, ')') {
			key := write_ident(&p)
			index := spec.parameter_index(id, key)
			if index < 0 || seen[index] || !write_take(&p, ':') {return {}, .Invalid}
			seen[index] = true
			parameter := row.parameters[index]
			node, omitted_variable, valid := write_argument(&p, parameter, declarations[:declared])
			if !valid {return {}, .Invalid}
			if id == .update_stream_rules && node.kind == .Null && !omitted_variable {return {}, .Invalid}
			value, attachments, lowered := write_arg_value(node, parameter, &files, a)
			if !lowered {return {}, .Invalid}
			values[index] = value
			if attachments != nil {o.attachments = attachments}
		}
	} else if id != .initialize_chat_group {return {}, .Invalid}
	if len(files) != 0 {return {}, .Invalid}
	for v in declarations[:declared] {if !v.used {return {}, .Invalid}}
	o.args = spec.arguments(id, values)
	fields: [spec.MAX_PROJECTION_FIELDS]spec.Projection_Field
	count := 0
	if !write_selection(&p, &fields, &count, 0) || !write_take(&p, '}') {return {}, .Invalid}
	write_space(&p)
	if p.at != len(document) {return {}, .Invalid}
	o.projection = {root_alias = alias, fields = fields[:count]}
	normalized, valid := normalize_write(o)
	if !valid {return {}, .Invalid}
	if id == .create_article_draft || id == .update_stream_rules {
		_, formed := build_exact_wire(normalized, spec.ORIGIN, "", nil, a)
		if !formed {return {}, .Invalid}
	}
	owned, err := make([]spec.Projection_Field, count, a)
	if err != nil {return {}, .Invalid}
	copy(owned, fields[:count])
	normalized.projection.fields = owned
	return normalized, .Valid
}

// Native JSON treats null as absent for optional parameters. GraphQL applies
// its stream-rule null check before conversion to typed operands. File paths
// must exactly match the pre-admitted refs. This procedure never opens a file.
decode_write_arguments :: proc(o: spec.Operands, raw: string, input: Write_Input,
                               a: mem.Allocator) -> (spec.Operands, bool) {
	row := spec.get(o.id)
	if row.effect != .Write && row.effect != .Upload ||
	   o.id == .send_encrypted_chat_message && !input.protected_document {return {}, false}
	object := soc.JSON_Node{kind = .Object}
	if raw != "" {
		parsed, valid := decode_input_json(raw, a)
		if !valid || parsed.kind != .Object || len(parsed.items) > len(row.parameters) {return {}, false}
		object = parsed
	}
	formed := o
	formed.attachments = nil
	values: [spec.MAX_ARGS]spec.Value
	files := input.files
	for key, i in object.keys {
		index := spec.parameter_index(o.id, key)
		if index < 0 {return {}, false}
		value, attachments, valid := write_arg_value(object.items[i], row.parameters[index], &files, a)
		if !valid {return {}, false}
		values[index] = value
		if attachments != nil {formed.attachments = attachments}
	}
	if len(files) != 0 {return {}, false}
	formed.args = spec.arguments(o.id, values)
	normalized, valid := normalize_write(formed)
	if !valid {return {}, false}
	if o.id == .create_article_draft || o.id == .update_stream_rules {
		_, valid = build_exact_wire(normalized, spec.ORIGIN, "", nil, a)
		if !valid {return {}, false}
	}
	return normalized, true
}
