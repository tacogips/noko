package googlemarketing_wire

import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import strict "../../../authusers/strictjson"
import effects "../../soceffects"
import spec "../spec"

HEX :: "0123456789ABCDEF"
JSON_HEADERS := [?]effects.Field{{"Content-Type", "application/json"}}

// Returned wire and body borrow the caller's arena and supplied operands.
base :: proc(row: spec.Row, target: string, body: string, login_customer: string, a: mem.Allocator) -> (effects.Wire, bool) {
	if len(target) == 0 || len(body) > spec.REQUEST_BYTES {return {}, false}
	wire := effects.Wire{authority = row.authority, target = target, method = .GET,
		limits = {body = spec.RESPONSE_BYTES, error_body = 64 * 1024, attempts = 1}}
	if row.method == .POST {
		wire.method = .POST
		wire.headers = JSON_HEADERS[:]
		wire.body = transmute([]u8)body
	}
	if login_customer != "" {
		fields, err := make([]effects.Field, len(wire.headers) + 1, a)
		if err != nil {return {}, false}
		copy(fields, wire.headers)
		fields[len(fields)-1] = {"login-customer-id", login_customer}
		wire.headers = fields
	}
	_, valid := effects.wire_digest(&wire)
	return wire, valid
}

join :: proc(parts: []string, a: mem.Allocator) -> (string, bool) {
	text, err := strings.concatenate(parts, a)
	return text, err == nil
}

ads_path :: proc(customer, method: string, a: mem.Allocator) -> (string, bool) {
	separator := "/" if len(method) != 0 && method[0] != ':' else ""
	return join({"/v25/customers/", customer, separator, method}, a)
}

escape :: proc(text: string, colon: bool, a: mem.Allocator) -> (string, bool) {
	if len(text) > spec.ID_BYTES {return "", false}
	bytes, err := make([]u8, 3 * len(text), a)
	if err != nil {return "", false}
	n := 0
	hex := HEX
	for c in transmute([]u8)text {
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9',
		     c == '-', c == '_', c == '.', c == '~', colon && c == ':':
			bytes[n] = c
			n += 1
		case:
			bytes[n] = '%'
			bytes[n+1] = hex[c >> 4]
			bytes[n+2] = hex[c & 15]
			n += 3
		}
	}
	return string(bytes[:n]), true
}

quote :: proc(text: string, a: mem.Allocator) -> (string, bool) {
	data, err := json.marshal(text, allocator = a)
	return string(data), err == nil
}

object :: proc(text: string, limit: int, a: mem.Allocator) -> (strict.Node, bool) {
	node, decoded := effects.decode_json(text, effects.json_bounds(limit), a)
	return node, decoded == .Valid && node.kind == .Object
}

text :: proc(node: strict.Node, key: string) -> (string, bool) {
	value, ok := strict.member(node, key)
	return value.text, ok && value.kind == .String
}

serialize :: proc(node: strict.Node, limit: int, a: mem.Allocator) -> (string, bool) {
	out := strings.builder_make(a)
	if !write_node(&out, node, limit, a) {return "", false}
	return strings.to_string(out), true
}

@(private)
put :: proc(out: ^strings.Builder, text: string, limit: int) -> bool {
	if len(text) > limit - len(strings.to_string(out^)) {return false}
	n, err := strings.write_string(out, text)
	return err == nil && n == len(text)
}

@(private)
write_node :: proc(out: ^strings.Builder, node: strict.Node, limit: int, a: mem.Allocator) -> bool {
	switch node.kind {
	case .Null: return put(out, "null", limit)
	case .Bool: return put(out, "true" if node.flag else "false", limit)
	case .Number: return put(out, node.text, limit)
	case .String:
		value := quote(node.text, a) or_return
		return put(out, value, limit)
	case .Array:
		if !put(out, "[", limit) {return false}
		for child, i in node.items {
			if i != 0 && !put(out, ",", limit) {return false}
			if !write_node(out, child, limit, a) {return false}
		}
		return put(out, "]", limit)
	case .Object:
		if !put(out, "{", limit) {return false}
		index, err := make([]Key_Index, len(node.keys), a)
		if err != nil {return false}
		for key, i in node.keys {index[i] = {key, i}}
		slice.sort_by(index, proc(left, right: Key_Index) -> bool {return left.key < right.key})
		for item, i in index {
			k := item.index
			if i != 0 && !put(out, ",", limit) {return false}
			key := quote(node.keys[k], a) or_return
			if !put(out, key, limit) || !put(out, ":", limit) || !write_node(out, node.items[k], limit, a) {return false}
		}
		return put(out, "}", limit)
	}
	return false
}

positive_id :: proc(value: strict.Node) -> (string, bool) {
	if (value.kind != .String && value.kind != .Number) || !spec.decimal(value.text) {return "", false}
	n, ok := strconv.parse_u64(value.text, 10)
	return value.text, ok && n > 0 && n <= u64(max(i64))
}

@(private)
Key_Index :: struct {key: string, index: int}
