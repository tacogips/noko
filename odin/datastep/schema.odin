package datastep

import "core:unicode/utf8"

// The output-schema subset of the Rust preflight and validator. "pattern" is not
// supported (design section 7). Every failure is Schema, or a budget reason.

@(private)
MAX_SCHEMA_DEPTH :: 128

@(private)
schema_keyword :: proc "contextless" (key: string) -> bool {
	switch key {
	case "$schema", "title", "description", "type", "properties", "required", "additionalProperties",
	     "items", "enum", "const", "minLength", "maxLength", "minimum", "maximum", "minItems",
	     "maxItems", "uniqueItems", "anyOf", "oneOf", "allOf":
		return true
	}
	return false
}

@(private)
schema_type_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "null", "boolean", "object", "array", "number", "integer", "string":
		return true
	}
	return false
}

@(private)
nonempty_array :: proc "contextless" (v: ^Value) -> bool {
	return v.kind == .Array && len(v.items) != 0
}

// minimum above maximum is refused.
@(private)
ordered_bounds :: proc(schema: ^Value, low, high: string) -> bool {
	a, has_low := member(schema, low)
	b, has_high := member(schema, high)
	if !has_low || !has_high {return true}
	x, ok1 := decimal_of(a.text)
	y, ok2 := decimal_of(b.text)
	return ok1 && ok2 && decimal_cmp(x, y) <= 0
}

@(private)
check_definition :: proc(w: ^Work, schema: ^Value, depth: int) -> (r: Reason) {
	tick(w) or_return
	if depth > MAX_SCHEMA_DEPTH || schema.kind != .Object {return .Schema}
	for m in schema.members {
		tick_bytes(w, len(m.key)) or_return
		if !schema_keyword(m.key) {return .Schema}
		v := m.value
		switch m.key {
		case "$schema", "title", "description":
			if v.kind != .String {return .Schema}
		case "type":
			if v.kind == .String {
				if !schema_type_name(v.text) {return .Schema}
			} else {
				if !nonempty_array(v) {return .Schema}
				for item in v.items {
					if item.kind != .String || !schema_type_name(item.text) {return .Schema}
				}
			}
		case "properties":
			if v.kind != .Object {return .Schema}
			for p in v.members {check_definition(w, p.value, depth+1) or_return}
		case "required":
			if v.kind != .Array {return .Schema}
			for item in v.items {
				if item.kind != .String || len(item.text) == 0 {return .Schema}
			}
		case "additionalProperties":
			if v.kind != .True && v.kind != .False {check_definition(w, v, depth+1) or_return}
		case "items":
			check_definition(w, v, depth+1) or_return
		case "enum":
			if !nonempty_array(v) {return .Schema}
		case "minLength", "maxLength", "minItems", "maxItems":
			if _, ok := plain_uint(v); !ok {return .Schema}
		case "minimum", "maximum":
			if v.kind != .Number {return .Schema}
		case "uniqueItems":
			if v.kind != .True && v.kind != .False {return .Schema}
		case "anyOf", "oneOf", "allOf":
			if !nonempty_array(v) {return .Schema}
			for item in v.items {check_definition(w, item, depth+1) or_return}
		}
	}
	if !ordered_bounds(schema, "minLength", "maxLength") || !ordered_bounds(schema, "minItems", "maxItems") ||
	   !ordered_bounds(schema, "minimum", "maximum") {
		return .Schema
	}
	return .None
}

@(private)
allows_object_type :: proc "contextless" (kind: ^Value) -> bool {
	if kind.kind == .String {return kind.text == "object"}
	for item in kind.items {
		if item.kind == .String && item.text == "object" {return true}
	}
	return false
}

// Whether the schema can admit an object. Only called after check_definition.
@(private)
permits_object :: proc(w: ^Work, schema: ^Value) -> (ok: bool, r: Reason) {
	tick(w) or_return
	if kind, has := member(schema, "type"); has && !allows_object_type(kind) {return false, .None}
	if v, has := member(schema, "const"); has && v.kind != .Object {return false, .None}
	if v, has := member(schema, "enum"); has {
		found := false
		for item in v.items {
			if item.kind == .Object {found = true; break}
		}
		if !found {return false, .None}
	}
	if v, has := member(schema, "allOf"); has {
		for item in v.items {
			if !(permits_object(w, item) or_return) {return false, .None}
		}
	}
	for name in ([?]string{"anyOf", "oneOf"}) {
		v, has := member(schema, name)
		if !has {continue}
		found := false
		for item in v.items {
			if permits_object(w, item) or_return {found = true; break}
		}
		if !found {return false, .None}
	}
	closed, has_closed := member(schema, "additionalProperties")
	required, has_required := member(schema, "required")
	if has_closed && closed.kind == .False && has_required {
		properties, has_properties := member(schema, "properties")
		for name in required.items {
			tick_bytes(w, len(name.text)) or_return
			if !has_properties {return false, .None}
			if _, found := member(properties, name.text); !found {return false, .None}
		}
	}
	return true, .None
}

// check_config and evaluate both accept a definition through this.
@(private)
check_schema :: proc(w: ^Work, schema: ^Value) -> (r: Reason) {
	check_definition(w, schema, 0) or_return
	admits := permits_object(w, schema) or_return
	if !admits {return .Schema}
	return .None
}

@(private)
type_accepts :: proc(name: string, v: ^Value) -> bool {
	switch name {
	case "object": return v.kind == .Object
	case "array": return v.kind == .Array
	case "string": return v.kind == .String
	case "number": return v.kind == .Number
	case "boolean": return v.kind == .True || v.kind == .False
	case "null": return v.kind == .Null
	}
	return false
}

// type_accepts and "integer". A type list may name a type more than once, and
// every visit of a number asks again, so each reading of the spelling is paid.
@(private)
charged_accepts :: proc(w: ^Work, name: string, v: ^Value) -> (ok: bool, r: Reason) {
	if name != "integer" {return type_accepts(name, v), .None}
	if v.kind != .Number {return false, .None}
	d, good := decimal_scan(w, v.text) or_return
	return good && (d.count == 0 || d.exp >= 0), .None
}

@(private)
matches_type :: proc(w: ^Work, kind, v: ^Value) -> (ok: bool, r: Reason) {
	if kind.kind == .String {return charged_accepts(w, kind.text, v)}
	for item in kind.items {
		if charged_accepts(w, item.text, v) or_return {return true, .None}
	}
	return false, .None
}

@(private)
within :: proc(schema: ^Value, low, high: string, n: int) -> bool {
	if v, has := member(schema, low); has {
		if bound, ok := plain_uint(v); !ok || n < bound {return false}
	}
	if v, has := member(schema, high); has {
		if bound, ok := plain_uint(v); !ok || n > bound {return false}
	}
	return true
}

@(private)
validate_object :: proc(w: ^Work, schema, v: ^Value) -> (ok: bool, r: Reason) {
	if required, has := member(schema, "required"); has {
		for name in required.items {
			tick_bytes(w, len(name.text)) or_return
			if _, found := member(v, name.text); !found {return false, .None}
		}
	}
	properties, has_properties := member(schema, "properties")
	additional, has_additional := member(schema, "additionalProperties")
	for m in v.members {
		tick_bytes(w, len(m.key)) or_return
		child: ^Value
		if has_properties {child, _ = member(properties, m.key)}
		if child == nil && has_additional {
			if additional.kind == .False {return false, .None}
			if additional.kind == .True {continue}
			child = additional
		}
		if child == nil {continue}
		good := validate_schema(w, child, m.value) or_return
		if !good {return false, .None}
	}
	return true, .None
}

@(private)
validate_array :: proc(w: ^Work, schema, v: ^Value) -> (ok: bool, r: Reason) {
	if !within(schema, "minItems", "maxItems", len(v.items)) {return false, .None}
	if unique, has := member(schema, "uniqueItems"); has && unique.kind == .True {
		// Quadratic, bounded by the work budget only.
		for item, i in v.items {
			for previous in v.items[:i] {
				same := json_equal(w, previous, item, false) or_return
				if same {return false, .None}
			}
		}
	}
	if items, has := member(schema, "items"); has {
		for item in v.items {
			good := validate_schema(w, items, item) or_return
			if !good {return false, .None}
		}
	}
	return true, .None
}

// Recursion follows the schema, whose depth check_definition bounded.
@(private)
validate_schema :: proc(w: ^Work, schema, v: ^Value) -> (ok: bool, r: Reason) {
	tick(w) or_return
	if kind, has := member(schema, "type"); has {
		matched := matches_type(w, kind, v) or_return
		if !matched {return false, .None}
	}
	if expected, has := member(schema, "const"); has {
		same := json_equal(w, expected, v, false) or_return
		if !same {return false, .None}
	}
	if choices, has := member(schema, "enum"); has {
		found := false
		for choice in choices.items {
			if json_equal(w, choice, v, false) or_return {found = true; break}
		}
		if !found {return false, .None}
	}
	#partial switch v.kind {
	case .Object:
		good := validate_object(w, schema, v) or_return
		if !good {return false, .None}
	case .Array:
		good := validate_array(w, schema, v) or_return
		if !good {return false, .None}
	case .String:
		_, has_low := member(schema, "minLength")
		_, has_high := member(schema, "maxLength")
		if has_low || has_high {
			tick_bytes(w, len(v.text)) or_return
			graphemes, _, _ := utf8.grapheme_count(v.text)
			if !within(schema, "minLength", "maxLength", graphemes) {return false, .None}
		}
	case .Number:
		// Each visit reads both spellings again, however the parser charged them
		// once, so every scan and the digit comparison are charged as they run.
		x, good := decimal_scan(w, v.text) or_return
		if !good {return false, .Input}
		if low, has := member(schema, "minimum"); has {
			y, ok2 := decimal_scan(w, low.text) or_return
			if !ok2 {return false, .None}
			order := decimal_compare(w, x, y) or_return
			if order < 0 {return false, .None}
		}
		if high, has := member(schema, "maximum"); has {
			y, ok2 := decimal_scan(w, high.text) or_return
			if !ok2 {return false, .None}
			order := decimal_compare(w, x, y) or_return
			if order > 0 {return false, .None}
		}
	}
	for name in ([?]string{"anyOf", "oneOf", "allOf"}) {
		clauses, has := member(schema, name)
		if !has {continue}
		count := 0
		for clause in clauses.items {
			if validate_schema(w, clause, v) or_return {count += 1}
		}
		switch name {
		case "anyOf":
			if count == 0 {return false, .None}
		case "oneOf":
			if count != 1 {return false, .None}
		case "allOf":
			if count != len(clauses.items) {return false, .None}
		}
	}
	return true, .None
}
