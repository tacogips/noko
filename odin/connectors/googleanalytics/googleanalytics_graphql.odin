package googleanalytics

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import strict "../../authusers/strictjson"
import effects "../soceffects"
import spec "spec"

Document :: struct {
	roots: [spec.MAX_ROOTS]Root,
	count: u8,
	mutation: bool,
}

Root :: struct {
	key: string,
	operation: spec.ID,
	operands: spec.Operands,
	confirmation: string,
}

Document_Error :: enum u8 {Invalid, Unsupported, Tier, Ok}

@(private)
Variable :: struct {
	name, type_name: string,
	value: strict.Node,
	used: bool,
}

@(private)
Graph_Parser :: struct {
	p: Selection_Parser,
	variables: [64]Variable,
	count: int,
}

// The document and variables remain borrowed during compilation. Operands and
// JSON literal values are valid until the caller destroys its request arena.
parse_document :: proc(text, variables: string, tier: spec.Role, a: mem.Allocator) -> (Document, Document_Error) {
	if len(text) == 0 || len(text) > spec.MAX_DOCUMENT || len(variables) > spec.MAX_DOCUMENT ||
	   !utf8.valid_string(text) || tier == .Invalid {
		return {}, .Invalid
	}
	g := Graph_Parser{p = {source = text, a = a}}
	supplied := strict.Node{kind = .Object}
	if variables != "" {
		variable_node, result := effects.decode_json(variables, effects.json_bounds(spec.MAX_DOCUMENT), a)
		if result != .Valid || variable_node.kind != .Object do return {}, .Invalid
		supplied = variable_node
	}
	doc: Document
	space(&g.p)
	if !take(&g.p, '{') {
		verb := name(&g.p)
		if verb != "query" && verb != "mutation" do return {}, .Invalid
		doc.mutation = verb == "mutation"
		_ = name(&g.p)
		if take(&g.p, '(') {
			for !take(&g.p, ')') {
				if g.count == len(g.variables) || !take(&g.p, '$') do return {}, .Invalid
				key := name(&g.p)
				if key == "" || !take(&g.p, ':') do return {}, .Invalid
				for decl in g.variables[:g.count] {
					if decl.name == key do return {}, .Invalid
				}
				space(&g.p)
				start := g.p.at
				if !graphql_type(&g.p, 0) do return {}, .Invalid
				type_name := text[start:g.p.at]
				variable, present := strict.member(supplied, key)
				if take(&g.p, '=') {
					fallback, ok := graph_value(&g, 0, false)
					if !ok || !input_valid(fallback, type_name) do return {}, .Invalid
					if !present do variable = fallback
				}
				if !input_valid(variable, type_name) do return {}, .Invalid
				g.variables[g.count] = {key, type_name, variable, false}
				g.count += 1
			}
		}
		if !take(&g.p, '{') do return {}, .Invalid
	}
	for key in supplied.keys {
		found := false
		for decl in g.variables[:g.count] {
			if key == decl.name do found = true
		}
		if !found do return {}, .Invalid
	}
	for !take(&g.p, '}') {
		if int(doc.count) >= (1 if doc.mutation else spec.MAX_ROOTS) do return {}, .Invalid
		key := name(&g.p)
		field := key
		if take(&g.p, ':') do field = name(&g.p)
		row := spec.field_row(field)
		if row.id == 0 do return {}, .Invalid
		if row.role > tier || (row.effect != .Read) != doc.mutation do return {}, .Tier
		if !row.supported do return {}, .Unsupported
		for prior in doc.roots[:doc.count] {
			if prior.key == key do return {}, .Invalid
		}
		args: spec.Arguments
		confirmation := ""
		if take(&g.p, '(') {
			for !take(&g.p, ')') {
				arg_name := name(&g.p)
				if arg_name == "" || !take(&g.p, ':') do return {}, .Invalid
				node, ok := graph_value(&g, 0, true)
				if !ok do return {}, .Invalid
				if arg_name == "confirm" && row.effect == .Delete {
					if confirmation != "" || node.kind != .String || node.text == "" do return {}, .Invalid
					confirmation = node.text
					continue
				}
				if int(args.count) == len(args.args) do return {}, .Invalid
				found := false
				for argument in row.arguments {
					if argument.name != arg_name do continue
					converted, valid := graph_argument(argument, node, a)
					if !valid do return {}, .Invalid
					args.args[args.count] = {arg_name, converted}
					args.count += 1
					found = true
					break
				}
				if !found do return {}, .Invalid
			}
		}
		space(&g.p)
		start := g.p.at
		kind := unwrapped(row.model)
		object := len(spec.model_fields(kind)) != 0 || strings.has_suffix(kind, "Connection")
		if take(&g.p, '{') {
			if !object do return {}, .Invalid
			_, parsed := selected(&g.p, row.model, 2, true)
			if !parsed do return {}, .Invalid
			args.select = spec.Selection(text[start:g.p.at])
		} else if object {
			return {}, .Invalid
		}
		operands := spec.pack(row.effect, args)
		if spec.validate(row.id, operands) != .Ok do return {}, .Invalid
		if confirmation != "" && confirmation != spec.resource(args, row) do return {}, .Invalid
		doc.roots[doc.count] = {key, row.id, operands, confirmation}
		doc.count += 1
	}
	space(&g.p)
	if doc.count == 0 || g.p.at != len(text) do return {}, .Invalid
	for decl in g.variables[:g.count] {
		if !decl.used do return {}, .Invalid
	}
	return doc, .Ok
}

@(private)
graphql_type :: proc(p: ^Selection_Parser, depth: int) -> bool {
	if depth > spec.MAX_DEPTH do return false
	if take(p, '[') {
		if !graphql_type(p, depth+1) || !take(p, ']') do return false
	} else if name(p) == "" {
		return false
	}
	// Whitespace belongs to the next token, unless a suffix consumes it.
	end := p.at
	if !take(p, '!') do p.at = end
	return true
}

@(private)
graph_argument :: proc(desc: spec.Argument, node: strict.Node, a: mem.Allocator) -> (spec.Value, bool) {
	switch desc.kind {
	case .Resource, .Text: return node.text, node.kind == .String
	case .Flag: return node.flag, node.kind == .Bool
	case .Json, .Texts, .Page:
		storage, err := make([]u8, spec.MAX_DOCUMENT, a)
		if err != nil do return nil, false
		out := Writer{bytes = storage}
		if !json_value(&out, node, a) do return nil, false
		return decode_argument(desc, string(storage[:out.n]), a)
	}
	return nil, false
}

@(private)
graph_value :: proc(g: ^Graph_Parser, depth: int, vars: bool) -> (strict.Node, bool) {
	p := &g.p
	if depth >= spec.MAX_DEPTH do return {}, false
	if take(p, '$') {
		key := name(p)
		if key == "" || !vars do return {}, false
		for &decl in g.variables[:g.count] {
			if decl.name == key {
				decl.used = true
				return decl.value, true
			}
		}
		return {}, false
	}
	if take(p, '{') {
		keys, keys_error := make([dynamic]string, 0, 0, p.a)
		nodes, nodes_error := make([dynamic]strict.Node, 0, 0, p.a)
		if keys_error != nil || nodes_error != nil do return {}, false
		for !take(p, '}') {
			key := name(p)
			if key == "" || !take(p, ':') || len(keys) >= 4096 do return {}, false
			for prior in keys {
				if prior == key do return {}, false
			}
			child, valid := graph_value(g, depth+1, vars)
			if !valid do return {}, false
			if _, err := append(&keys, key); err != nil do return {}, false
			if _, err := append(&nodes, child); err != nil do return {}, false
		}
		return {kind = .Object, keys = keys[:], items = nodes[:]}, true
	}
	if take(p, '[') {
		nodes, allocated := make([dynamic]strict.Node, 0, 0, p.a)
		if allocated != nil do return {}, false
		for !take(p, ']') {
			child, valid := graph_value(g, depth+1, vars)
			if !valid || len(nodes) == 4096 do return {}, false
			if _, err := append(&nodes, child); err != nil do return {}, false
		}
		return {kind = .Array, items = nodes[:]}, true
	}
	if p.at >= len(p.source) do return {}, false
	start := p.at
	if p.source[p.at] == '"' {
		p.at += 1
		for p.at < len(p.source) {
			c := p.source[p.at]
			p.at += 1
			if c == '"' {
				decoded, result := effects.decode_json(p.source[start:p.at], effects.json_bounds(spec.MAX_DOCUMENT), p.a)
				return decoded, result == .Valid
			}
			if c == '\\' do p.at += 1
		}
		return {}, false
	}
	word := name(p)
	if word != "" {
		switch word {
		case "true", "false": return {kind = .Bool, flag = word == "true"}, true
		case "null": return {}, true
		case: return {kind = .String, text = word}, true
		}
	}
	for p.at < len(p.source) {
		c := p.source[p.at]
		if !(c >= '0' && c <= '9' || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E') do break
		p.at += 1
	}
	if p.at == start do return {}, false
	number, result := effects.decode_json(p.source[start:p.at], effects.json_bounds(spec.MAX_DOCUMENT), p.a)
	return number, result == .Valid && number.kind == .Number
}

// Validate the whole batch before callers acquire grants or open any account.
preflight :: proc(cmd: Command, a: mem.Allocator) -> bool {
	body, body_error := make([]u8, spec.MAX_DOCUMENT, a)
	target, target_error := make([]u8, effects.MAX_TARGET, a)
	if body_error != nil || target_error != nil do return false
	_, wire := build_wire(cmd.id, cmd.operands, target, body, a)
	if !wire do return false
	args, _ := spec.unpack(cmd.operands)
	_, valid := selection(args.select, spec.get(cmd.id), a)
	return valid
}

schema :: proc(role: spec.Role, out: []u8) -> (int, bool) {
	if role == .Invalid do return 0, false
	w := Writer{bytes = out}
	put(&w, "scalar JSON\n\ntype PageInfo {\n  nextPageToken: String\n}\n\n")
	put(&w, "input GAPageInput {\n  pageSize: Int\n  nextPageToken: String\n}\n\n")
	put(&w, "input GTMPageInput {\n  nextPageToken: String\n}\n\n")
	for groups in spec.models() {
		for model in groups do schema_type(&w, "type", model)
	}
	for model in spec.INPUT_DATA do schema_type(&w, "input", model)
	for model in spec.INPUT_ENUMS do schema_type(&w, "enum", model)
	for i in 1..=spec.ROW_COUNT {
		row := spec.get(spec.ID(i))
		if !strings.has_suffix(row.model, "Connection") do continue
		first := true
		for j in 1..<i {
			if spec.get(spec.ID(j)).model == row.model do first = false
		}
		if !first do continue
		put(&w, "type ")
		put(&w, row.model)
		put(&w, " {\n  nodes: [")
		put(&w, row.model[:len(row.model)-len("Connection")])
		put(&w, "!]!\n  pageInfo: PageInfo!\n}\n\n")
	}
	put(&w, "type Query {\n")
	schema_roots(&w, role, false)
	put(&w, "}\n")
	if role != .Reader {
		put(&w, "\ntype Mutation {\n")
		schema_roots(&w, role, true)
		put(&w, "}\n")
	}
	return w.n if !w.full else 0, !w.full
}

@(private)
schema_type :: proc(w: ^Writer, kind: string, model: spec.Model) {
	put(w, kind)
	byte(w, ' ')
	put(w, model.name)
	put(w, " {\n")
	for item in model.fields {
		put(w, "  ")
		put(w, item.name)
		if item.type_name != "" {
			put(w, ": ")
			put(w, item.type_name)
		}
		byte(w, '\n')
	}
	put(w, "}\n\n")
}

@(private)
schema_roots :: proc(w: ^Writer, role: spec.Role, mutations: bool) {
	for i in 1..=spec.ROW_COUNT {
		row := spec.get(spec.ID(i))
		if row.role > role || (row.effect != .Read) != mutations do continue
		put(w, "  ")
		put(w, row.field)
		has_confirm := row.effect == .Delete
		if len(row.arguments) > 0 || has_confirm do byte(w, '(')
		for argument, index in row.arguments {
			if index > 0 do put(w, ", ")
			put(w, argument.name)
			put(w, ": ")
			switch argument.kind {
			case .Resource, .Text: put(w, "String")
			case .Flag: put(w, "Boolean")
			case .Json:
				input := spec.report_input(row.field)
				put(w, "JSON" if input == "" else input)
			case .Texts: put(w, "[String!]")
			case .Page: put(w, "GTMPageInput" if row.service == .Tag_Manager else "GAPageInput")
			}
			if argument.required do byte(w, '!')
		}
		if has_confirm {
			if len(row.arguments) > 0 do put(w, ", ")
			put(w, "confirm: String!")
		}
		if len(row.arguments) > 0 || has_confirm do byte(w, ')')
		put(w, ": ")
		put(w, row.model)
		if !row.supported do put(w, " @deprecated(reason: \"Unsupported provider operation\")")
		byte(w, '\n')
	}
}
