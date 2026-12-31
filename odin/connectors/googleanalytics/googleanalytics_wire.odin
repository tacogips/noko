package googleanalytics

import "core:crypto/hash"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import strict "../../authusers/strictjson"
import effects "../soceffects"
import spec "spec"

// Buffers are caller-owned. On failure no staged bytes are published.
@(private)
Writer :: struct {
	bytes: []u8,
	n: int,
	full: bool,
}

@(private)
put :: proc(w: ^Writer, text: string) {
	if len(text) > len(w.bytes)-w.n {
		w.full = true
		return
	}
	w.n += copy(w.bytes[w.n:], text)
}

@(private)
byte :: proc(w: ^Writer, value: u8) {
	if w.n == len(w.bytes) {
		w.full = true
		return
	}
	w.bytes[w.n] = value
	w.n += 1
}

@(private)
decimal :: proc(w: ^Writer, n: u64) {
	buf: [20]u8
	put(w, strconv.write_uint(buf[:], n, 10))
}

@(private)
HEX := "0123456789ABCDEF"

@(private)
quoted :: proc(w: ^Writer, text: string) {
	byte(w, '"')
	for c in transmute([]u8)text {
		switch c {
		case '\\', '"':
			byte(w, '\\')
			byte(w, c)
		case 0..=31:
			put(w, "\\u00")
			byte(w, HEX[c >> 4])
			byte(w, HEX[c & 15])
		case: byte(w, c)
		}
	}
	byte(w, '"')
}

@(private)
encoded :: proc(w: ^Writer, text: string) {
	for c in transmute([]u8)text {
		switch c {
		case 'a'..='z', 'A'..='Z', '0'..='9', '-', '_', '.', '~': byte(w, c)
		case:
			byte(w, '%')
			byte(w, HEX[c >> 4])
			byte(w, HEX[c & 15])
		}
	}
}

@(private)
param :: proc(w: ^Writer, query: ^bool, key, value: string) {
	byte(w, '&' if query^ else '?')
	query^ = true
	put(w, key)
	byte(w, '=')
	encoded(w, value)
}

// Sorted provider JSON with no floating-point conversion. All workspace memory
// belongs to the caller's request arena.
@(private)
json_value :: proc(w: ^Writer, node: strict.Node, a: mem.Allocator) -> bool {
	switch node.kind {
	case .Null: put(w, "null")
	case .Bool: put(w, "true" if node.flag else "false")
	case .String: quoted(w, node.text)
	case .Number: put(w, node.text)
	case .Array:
		byte(w, '[')
		for item, i in node.items {
			if i != 0 do byte(w, ',')
			if !json_value(w, item, a) do return false
		}
		byte(w, ']')
	case .Object:
		// Sort a compact key/index pair so recursion has no ambient comparator state.
		entries, alloc := make([]struct{key: string, index: int}, len(node.keys), a)
		if alloc != nil do return false
		for key, i in node.keys do entries[i] = {key, i}
		slice.sort_by(entries, proc(lhs, rhs: struct{key: string, index: int}) -> bool {return lhs.key < rhs.key})
		byte(w, '{')
		for entry, i in entries {
			if i != 0 do byte(w, ',')
			quoted(w, entry.key)
			byte(w, ':')
			if !json_value(w, node.items[entry.index], a) do return false
		}
		byte(w, '}')
	}
	return !w.full
}

@(private)
http_method :: proc(method: spec.Method) -> effects.Method {
	switch method {
	case .GET: return .GET
	case .POST: return .POST
	case .PATCH: return .PATCH
	case .PUT: return .PUT
	case .DELETE: return .DELETE
	case .Invalid: return .GET
	}
	return .GET
}

@(private)
JSON_HEADER := [1]effects.Field{{"Content-Type", "application/json"}}

// Builds one pinned request. Wire borrows both buffers until request completion.
build_wire :: proc(id: spec.ID, operands: spec.Operands, target, body: []u8, scratch: mem.Allocator) -> (effects.Wire, bool) {
	row := spec.get(id)
	if spec.validate(id, operands) != .Ok do return {}, false
	args, _ := spec.unpack(operands)
	w := Writer{bytes = target}
	put(&w, spec.prefix(row.service))
	byte(&w, '/')
	endpoint := row.route
	if strings.has_prefix(endpoint, "{") {
		end := strings.index_byte(endpoint, '}')
		if end <= 1 do return {}, false
		resource, ok := spec.find(args, endpoint[1:end]).(string)
		if !ok do return {}, false
		put(&w, resource)
		endpoint = endpoint[end+1:]
	}
	put(&w, endpoint)
	query := false
	json_writer := Writer{bytes = body}
	for desc in row.arguments {
		value := spec.find(args, desc.name)
		switch v in value {
		case string:
			if desc.kind != .Resource do param(&w, &query, desc.name, v)
		case bool: param(&w, &query, desc.name, "true" if v else "false")
		case spec.Page:
			if v.size != 0 {
				buffer: [20]u8
				param(&w, &query, "pageSize", strconv.write_uint(buffer[:], u64(v.size), 10))
			}
			if v.token != "" do param(&w, &query, "pageToken", v.token)
		case spec.Texts:
			decoded, result := effects.decode_json(string(v), effects.json_bounds(spec.MAX_DOCUMENT), scratch)
			if result != .Valid || decoded.kind != .Array || len(decoded.items) == 0 do return {}, false
			for item in decoded.items {
				if item.kind != .String || item.text == "" do return {}, false
				for c in item.text {
					if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_') do return {}, false
				}
				param(&w, &query, desc.name, item.text)
			}
		case spec.JSON:
			node, result := effects.decode_json(string(v), effects.json_bounds(spec.MAX_DOCUMENT), scratch)
			if result != .Valid || node.kind != .Object do return {}, false
			input := spec.report_input(row.field)
			if input != "" && !input_valid(node, input) do return {}, false
			if row.effect != .Read && !body_target_matches(row, args, node) do return {}, false
			if !json_value(&json_writer, node, scratch) do return {}, false
		}
	}
	if w.full || json_writer.full do return {}, false
	wire := effects.Wire{
		method = http_method(row.method), authority = spec.host(row.service), target = string(target[:w.n]),
		body = body[:json_writer.n], credential = effects.Credential{spec.host(row.service), "Authorization", "Bearer ", nil}, limits = {body = spec.MAX_REPLY, attempts = 1},
	}
	if row.method != .GET do wire.headers = JSON_HEADER[:]
	_, valid := effects.wire_digest(&wire)
	return wire, valid
}

@(private)
input_valid :: proc(node: strict.Node, type_name: string) -> bool {
	if strings.has_suffix(type_name, "!") {
		if node.kind == .Null do return false
		return input_valid(node, type_name[:len(type_name)-1])
	}
	if node.kind == .Null do return true
	if strings.has_prefix(type_name, "[") && strings.has_suffix(type_name, "]") {
		if node.kind != .Array do return false
		for item in node.items {
			if !input_valid(item, type_name[1:len(type_name)-1]) do return false
		}
		return true
	}
	switch type_name {
	case "JSON": return true
	case "String": return node.kind == .String && spec.safe_text(node.text, spec.MAX_DOCUMENT)
	case "Boolean": return node.kind == .Bool
	case "PageInput", "GtmPageInput":
		if node.kind != .Object do return false
		for key, i in node.keys {
			switch key {
			case "pageSize":
				if type_name == "GtmPageInput" || !input_valid(node.items[i], "Int") do return false
			case "nextPageToken":
				if !input_valid(node.items[i], "String") do return false
			case: return false
			}
		}
		return true
	case "Int":
		if node.kind != .Number do return false
		n, ok := strconv.parse_i64(node.text)
		return ok && n >= i64(min(i32)) && n <= i64(max(i32))
	}
	for item in spec.INPUT_ENUMS {
		if item.name != type_name do continue
		if node.kind != .String do return false
		for value in item.fields {
			if value.name == node.text do return true
		}
		return false
	}
	for item in spec.INPUT_DATA {
		if item.name != type_name do continue
		if node.kind != .Object do return false
		for key, i in node.keys {
			found := false
			for field in item.fields {
				if key != field.name do continue
				child := node.items[i]
				if !input_valid(child, field.type_name) do return false
				if (key == "dimensions" || key == "metrics" || key == "dateRanges") && child.kind == .Array {
					for item in child.items {
						if item.kind != .Object do return false
					}
				}
				if key == "startDate" || key == "endDate" {
					if node.items[i].kind == .String && !date_valid(node.items[i].text) do return false
				}
				found = true
				break
			}
			if !found do return false
		}
		for field in item.fields {
			if strings.has_suffix(field.type_name, "!") {
				if _, found := strict.member(node, field.name); !found do return false
			}
		}
		return true
	}
	return false
}

@(private)
date_valid :: proc(text: string) -> bool {
	if text == "today" || text == "yesterday" do return true
	if strings.has_suffix(text, "daysAgo") {
		_, ok := strconv.parse_u64(text[:len(text)-7])
		return ok
	}
	if len(text) != 10 || text[4] != '-' || text[7] != '-' do return false
	year, y := strconv.parse_u64(text[:4])
	month, m := strconv.parse_u64(text[5:7])
	day, d := strconv.parse_u64(text[8:])
	if !y || !m || !d || year == 0 || month < 1 || month > 12 || day == 0 do return false
	days := [12]u64{31,28,31,30,31,30,31,31,30,31,30,31}
	if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) do days[1] = 29
	return day <= days[month-1]
}

digest :: proc(values: []string) -> effects.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	for value in values {
		n := u64be(len(value))
		hash.update(&h, (cast(^[8]u8)&n)[:])
		hash.update(&h, transmute([]u8)value)
	}
	out: effects.Digest
	hash.final(&h, out[:])
	return out
}

// Resource-free queries with an explicit provider selector still need the
// policy entry for that exact selector.
policy_target :: proc(row: spec.Row, args: spec.Arguments) -> string {
	target := spec.resource(args, row)
	if target != "" do return target
	switch row.field {
	case "gaProperties":
		value, _ := spec.find(args, "filter").(string)
		return value
	}
	return ""
}

@(private)
body_target_matches :: proc(row: spec.Row, args: spec.Arguments, node: strict.Node) -> bool {
	target := spec.resource(args, row)
	if target == "" do return true
	// Direct updates cannot use a body resource to select a second target.
	if row.method == .PATCH || row.method == .PUT {
		key := "path" if row.service == .Tag_Manager else "name"
		name, present := strict.member(node, key)
		if present && (name.kind != .String || name.text != target) do return false
	}
	if strings.has_prefix(row.field, "gaBatch") {
		requests, present := strict.member(node, "requests")
		if !present do return true
		if requests.kind != .Array do return false
		for request in requests.items {
			if request.kind != .Object do return false
			binding, has_binding := strict.member(request, "accessBinding")
			if !has_binding do binding = request
			name, present_name := strict.member(binding, "name")
			if !present_name do continue
			if name.kind != .String || len(name.text) <= len(target)+1 ||
			   !strings.has_prefix(name.text, target) || name.text[len(target)] != '/' ||
			   !strings.has_prefix(name.text[len(target)+1:], "accessBindings/") {return false}
		}
	}
	return true
}
