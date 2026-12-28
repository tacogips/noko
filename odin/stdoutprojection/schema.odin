package stdoutprojection

import "core:math"
import "core:strconv"

@(private)
Type :: enum u8 {Unknown, Object, Array, String, Integer, Number, Boolean, Null}

@(private)
type_of :: proc(t: ^Tree, node: Index) -> Type {
	if t.nodes[node].kind != .String {return .Unknown}
	switch text_of(t, node) {
	case "object": return .Object
	case "array": return .Array
	case "string": return .String
	case "integer": return .Integer
	case "number": return .Number
	case "boolean": return .Boolean
	case "null": return .Null
	}
	return .Unknown
}

@(private)
plain_uint :: proc(t: ^Tree, i: Index) -> (u64, bool) {
	if t.nodes[i].kind != .Number {return 0, false}
	s := text_of(t, i)
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
	}
	return strconv.parse_u64(s, 10)
}

@(private)
is_bool :: proc(k: Kind) -> bool {return k == .True || k == .False}

@(private)
check_node :: proc(t: ^Tree, node: Index, depth: int) -> (Index, bool) {
	if depth > 128 || t.nodes[node].kind != .Object {return node, false}
	for key := t.nodes[node].child; key != 0; key = t.nodes[key].next {
		if !charge(t.work, 1 + len(text_of(t, key))) {return key, false}
		v := t.nodes[key].child
		entry := t.nodes[v]
		switch text_of(t, key) {
		case "$schema", "title", "description":
			if entry.kind != .String {return v, false}
		case "type":
			if entry.kind == .Array {
				if entry.child == 0 {return v, false}
				for a := entry.child; a != 0; a = t.nodes[a].next {
					if type_of(t, a) == .Unknown {return a, false}
				}
			} else if type_of(t, v) == .Unknown {return v, false}
		case "properties":
			if entry.kind != .Object {return v, false}
			for k := entry.child; k != 0; k = t.nodes[k].next {
				if bad, ok := check_node(t, t.nodes[k].child, depth+1); !ok {return bad, false}
			}
		case "required":
			if entry.kind != .Array {return v, false}
			for a := entry.child; a != 0; a = t.nodes[a].next {
				if t.nodes[a].kind != .String || t.nodes[a].size == 0 {return a, false}
			}
		case "additionalProperties", "items":
			if text_of(t, key) == "additionalProperties" && is_bool(entry.kind) {continue}
			if bad, ok := check_node(t, v, depth+1); !ok {return bad, false}
		case "enum":
			if entry.kind != .Array || entry.child == 0 {return v, false}
		case "const":
		case "minLength", "maxLength", "minItems", "maxItems":
			if _, ok := plain_uint(t, v); !ok {return v, false}
		case "minimum", "maximum":
			if entry.kind != .Number {return v, false}
		case "uniqueItems":
			if !is_bool(entry.kind) {return v, false}
		case "anyOf", "oneOf", "allOf":
			if entry.kind != .Array || entry.child == 0 {return v, false}
			for a := entry.child; a != 0; a = t.nodes[a].next {
				if bad, ok := check_node(t, a, depth+1); !ok {return bad, false}
			}
		case: return key, false
		}
	}
	for pair in ([?][2]string{{"minLength","maxLength"},{"minItems","maxItems"},{"minimum","maximum"}}) {
		a, b := member(t, node, pair[0]), member(t, node, pair[1])
		if a != 0 && b != 0 && number_compare(t, a, t, b) > 0 {return b, false}
	}
	return 0, !t.work.exhausted
}

@(private)
permits_object :: proc(t: ^Tree, node: Index) -> bool {
	if !charge(t.work, 1) {return false}
	if k := member(t, node, "type"); k != 0 {
		allowed := type_of(t, k) == .Object
		if t.nodes[k].kind == .Array {
			for i := t.nodes[k].child; i != 0; i = t.nodes[i].next {
				allowed |= type_of(t, i) == .Object
			}
		}
		if !allowed {return false}
	}
	if c := member(t, node, "const"); c != 0 && t.nodes[c].kind != .Object {return false}
	if list := member(t, node, "enum"); list != 0 {
		found := false
		for i := t.nodes[list].child; i != 0; i = t.nodes[i].next {found |= t.nodes[i].kind == .Object}
		if !found {return false}
	}
	for name in ([?]string{"allOf","anyOf","oneOf"}) {
		list := member(t, node, name)
		if list == 0 {continue}
		found := false
		for i := t.nodes[list].child; i != 0; i = t.nodes[i].next {
			allowed := permits_object(t, i)
			if !allowed && name == "allOf" {return false}
			found |= allowed
		}
		if !found {return false}
	}
	if t.nodes[member(t, node, "additionalProperties")].kind == .False {
		req, props := member(t, node, "required"), member(t, node, "properties")
		for i := t.nodes[req].child; i != 0; i = t.nodes[i].next {
			if member(t, props, text_of(t, i)) == 0 {return false}
		}
	}
	return !t.work.exhausted
}

@(private)
check_root :: proc(t: ^Tree, root: Index) -> (Result, int) {
	bad, ok := check_node(t, root, 0)
	if t.work.exhausted {return .Resource, 0}
	if !ok {return .Invalid, int(t.nodes[bad].start)}
	if type_of(t, member(t, root, "type")) != .Object || !permits_object(t, root) {
		return .Resource if t.work.exhausted else .Invalid, int(t.nodes[root].start)
	}
	return .Success, 0
}

@(private)
SCHEMA_NODES :: MAX_SCHEMA_BYTES/2 + 2

Schema_Scratch :: struct {
	nodes: [SCHEMA_NODES]Node,
	text: [MAX_SCHEMA_BYTES]u8,
}

// Checks borrowed schema without allocation. Compact JSON occupies at most
// MAX_SCHEMA_BYTES. Every node after the first needs a separator or opening
// delimiter and at least one token byte.
preflight :: proc(schema: string, scratch: ^Schema_Scratch) -> (Result, int) {
	if len(schema) > MAX_SOURCE_BYTES {return .Too_Large, 0}
	work := Budget{remaining = 16_000_000}
	tree := Tree{nodes = scratch.nodes[:], text = scratch.text[:], source = schema, work = &work}
	root, status, at := read(&tree, true)
	if status != .Success {return status, at}
	return check_root(&tree, root)
}

@(private)
Numeric :: struct {integer: i128, float: f64, integral_token: bool}

@(private)
numeric :: proc(s: string) -> Numeric {
	if s[0] == '-' {
		if v, ok := strconv.parse_i64(s, 10); ok && v != 0 {
			return {integer = i128(v), integral_token = true}
		}
	} else if v, ok := strconv.parse_u64(s, 10); ok {
		return {integer = i128(v), integral_token = true}
	}
	v, _ := number_float(s)
	return {float = v}
}

@(private)
integer_compare :: proc(a, b: i128) -> int {
	return -1 if a < b else (1 if a > b else 0)
}

@(private)
float_compare :: proc(a, b: f64) -> int {
	return -1 if a < b else (1 if a > b else 0)
}

@(private)
float_integer_compare :: proc(a: f64, b: i128) -> int {
	// The integer representation is restricted to i64/u64. Guard the
	// conversion at those boundaries before checking its fractional part.
	if a < -9223372036854775808.0 {return -1}
	if a >= 18446744073709551616.0 {return 1}
	whole := math.trunc(a)
	if order := integer_compare(i128(whole), b); order != 0 {return order}
	return float_compare(a, whole)
}

@(private)
number_compare :: proc(a: ^Tree, ai: Index, b: ^Tree, bi: Index) -> int {
	x, y := text_of(a, ai), text_of(b, bi)
	if !charge(a.work, len(x)+len(y)) {return 0}
	p, q := numeric(x), numeric(y)
	if p.integral_token && q.integral_token {return integer_compare(p.integer, q.integer)}
	if p.integral_token {return -float_integer_compare(q.float, p.integer)}
	if q.integral_token {return float_integer_compare(p.float, q.integer)}
	return float_compare(p.float, q.float)
}
