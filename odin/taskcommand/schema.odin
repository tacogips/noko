package taskcommand

// The offline Draft 2020-12 subset of the historical answer validator. Every
// other keyword, including the regular expression keywords, is refused, so a
// schema is never partly enforced.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

Schema_Result :: enum u8 {
	Accepted,
	Rejected,
	Unsupported,
}

// Bounds the total work of references and combinators.
@(private = "file")
SCHEMA_STEPS :: 1_000_000

@(private = "file")
Validator :: struct {
	root:      Json,
	refs:      [dynamic]string,
	steps:     int,
	allocator: mem.Allocator,
}

@(private = "file")
spend :: proc(v: ^Validator, depth: int) -> bool {
	v.steps += 1
	return depth <= MAX_JSON_DEPTH && v.steps <= SCHEMA_STEPS
}

@(private = "file")
type_name_ok :: proc(name: string) -> bool {
	switch name {
	case "null", "boolean", "object", "array", "string", "number", "integer": return true
	}
	return false
}

@(private = "file")
string_set :: proc(value: Json) -> bool {
	if value.kind != .Array {return false}
	for item, i in value.items {
		if item.kind != .String {return false}
		for other in value.items[:i] {
			if other.text == item.text {return false}
		}
	}
	return true
}

// A nonnegative integral bound, saturated to the largest count.
@(private = "file")
count_of :: proc(value: Json, allocator: mem.Allocator) -> (out: u64, ok: bool) {
	if value.kind != .Number {return}
	d := decimal_of(value.text, allocator) or_return
	if d.negative || !decimal_integral(d) {return}
	for i in 0 ..< i64(len(d.digits)) + d.exponent {
		digit := u64(d.digits[i]) if i < i64(len(d.digits)) else 0
		if out > (max(u64) - digit) / 10 {return max(u64), true}
		out = out * 10 + digit
	}
	return out, true
}

// A local JSON Pointer reference with strict escapes.
@(private = "file")
resolve :: proc(v: ^Validator, reference: Json) -> (target: Json, ok: bool) {
	if reference.kind != .String {return}
	if reference.text != "#" && !strings.has_prefix(reference.text, "#/") {return}
	target = v.root
	if reference.text == "#" {return target, true}
	rest := reference.text[2:]
	for {
		slash := strings.index_byte(rest, '/')
		segment := rest if slash < 0 else rest[:slash]
		name := strings.builder_make(v.allocator)
		for i := 0; i < len(segment); i += 1 {
			c := segment[i]
			if c == '~' {
				if i + 1 >= len(segment) || (segment[i + 1] != '0' && segment[i + 1] != '1') {return {}, false}
				i += 1
				c = '~' if segment[i] == '0' else '/'
			}
			strings.write_byte(&name, c)
		}
		key := strings.to_string(name)
		#partial switch target.kind {
		case .Object:
			target = json_get(target, key) or_return
		case .Array:
			if key == "" || (len(key) > 1 && key[0] == '0') || len(key) > 9 {return {}, false}
			index := 0
			for i in 0 ..< len(key) {
				if key[i] < '0' || key[i] > '9' {return {}, false}
				index = index * 10 + int(key[i] - '0')
			}
			if index >= len(target.items) {return {}, false}
			target = target.items[index]
		case:
			return {}, false
		}
		if slash < 0 {return target, true}
		rest = rest[slash + 1:]
	}
}

// The whole schema is checked before any value is judged.
@(private = "file")
supported :: proc(v: ^Validator, schema: Json, depth: int) -> bool {
	if !spend(v, depth) {return false}
	if schema.kind == .Bool {return true}
	if schema.kind != .Object {return false}
	for key, i in schema.keys {
		item := schema.items[i]
		switch key {
		case "$schema", "$id", "$comment", "title", "description":
			if item.kind != .String {return false}
		case "readOnly", "writeOnly", "deprecated", "uniqueItems":
			if item.kind != .Bool {return false}
		case "examples":
			if item.kind != .Array {return false}
		case "default", "const":
		case "enum":
			if item.kind != .Array || len(item.items) == 0 {return false}
		case "$ref":
			target := resolve(v, item) or_return
			for seen in v.refs {
				if seen == item.text {return false}
			}
			append(&v.refs, item.text)
			sound := supported(v, target, depth + 1)
			pop(&v.refs)
			if !sound {return false}
		case "$defs", "definitions", "properties", "dependentSchemas":
			if item.kind != .Object {return false}
			for child in item.items {
				if !supported(v, child, depth + 1) {return false}
			}
		case "additionalProperties", "propertyNames", "items", "contains", "not", "if", "then", "else":
			if !supported(v, item, depth + 1) {return false}
		case "allOf", "anyOf", "oneOf", "prefixItems":
			if item.kind != .Array || len(item.items) == 0 {return false}
			for child in item.items {
				if !supported(v, child, depth + 1) {return false}
			}
		case "type":
			if item.kind == .String {
				if !type_name_ok(item.text) {return false}
			} else {
				if !string_set(item) || len(item.items) == 0 {return false}
				for name in item.items {
					if !type_name_ok(name.text) {return false}
				}
			}
		case "required":
			if !string_set(item) {return false}
		case "dependentRequired":
			if item.kind != .Object {return false}
			for names in item.items {
				if !string_set(names) {return false}
			}
		case "minProperties", "maxProperties", "minItems", "maxItems", "minContains", "maxContains", "minLength", "maxLength":
			_ = count_of(item, v.allocator) or_return
		case "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf":
			if item.kind != .Number {return false}
			d := decimal_of(item.text, v.allocator) or_return
			if key == "multipleOf" && (d.negative || len(d.digits) == 0) {return false}
		case:
			return false
		}
	}
	return true
}

// Numbers compare by exact value at any nesting.
@(private)
json_equal :: proc(a, b: Json, allocator: mem.Allocator) -> bool {
	if a.kind != b.kind {return false}
	switch a.kind {
	case .Null: return true
	case .Bool: return a.boolean == b.boolean
	case .String: return a.text == b.text
	case .Number:
		x, ok_x := decimal_of(a.text, allocator)
		y, ok_y := decimal_of(b.text, allocator)
		if !ok_x || !ok_y {return a.text == b.text}
		return decimal_compare(x, y) == 0
	case .Array:
		if len(a.items) != len(b.items) {return false}
		for item, i in a.items {
			if !json_equal(item, b.items[i], allocator) {return false}
		}
	case .Object:
		if len(a.keys) != len(b.keys) {return false}
		for key, i in a.keys {
			other, found := json_get(b, key)
			if !found || !json_equal(a.items[i], other, allocator) {return false}
		}
	}
	return true
}

@(private = "file")
type_matches :: proc(name: string, value: Json, allocator: mem.Allocator) -> bool {
	switch name {
	case "null": return value.kind == .Null
	case "boolean": return value.kind == .Bool
	case "object": return value.kind == .Object
	case "array": return value.kind == .Array
	case "string": return value.kind == .String
	case "number": return value.kind == .Number
	case "integer":
		if value.kind != .Number {return false}
		d, ok := decimal_of(value.text, allocator)
		return ok && decimal_integral(d)
	}
	return false
}

@(private = "file")
length_ok :: proc(v: ^Validator, schema: Json, length: int, low, high: string) -> bool {
	if bound, found := json_get(schema, low); found {
		n, _ := count_of(bound, v.allocator)
		if u64(length) < n {return false}
	}
	if bound, found := json_get(schema, high); found {
		n, _ := count_of(bound, v.allocator)
		if u64(length) > n {return false}
	}
	return true
}

@(private = "file")
judge :: proc(v: ^Validator, schema, value: Json, depth: int) -> Schema_Result {
	if !spend(v, depth) {return .Unsupported}
	if schema.kind == .Bool {return .Accepted if schema.boolean else .Rejected}
	next := depth + 1
	if reference, found := json_get(schema, "$ref"); found {
		target, ok := resolve(v, reference)
		if !ok {return .Unsupported}
		if r := judge(v, target, value, next); r != .Accepted {return r}
	}
	if types, found := json_get(schema, "type"); found {
		valid := types.kind == .String && type_matches(types.text, value, v.allocator)
		for name in types.items {
			valid ||= type_matches(name.text, value, v.allocator)
		}
		if !valid {return .Rejected}
	}
	if want, found := json_get(schema, "const"); found && !json_equal(want, value, v.allocator) {return .Rejected}
	if choices, found := json_get(schema, "enum"); found {
		listed := false
		for choice in choices.items {
			listed ||= json_equal(choice, value, v.allocator)
		}
		if !listed {return .Rejected}
	}
	for keyword in ([]string{"allOf", "anyOf", "oneOf"}) {
		children := json_get(schema, keyword) or_continue
		count := 0
		for child in children.items {
			r := judge(v, child, value, next)
			if r == .Unsupported {return r}
			if r == .Accepted {count += 1}
		}
		if (keyword == "allOf" && count != len(children.items)) || (keyword == "anyOf" && count == 0) || (keyword == "oneOf" && count != 1) {
			return .Rejected
		}
	}
	if child, found := json_get(schema, "not"); found {
		r := judge(v, child, value, next)
		if r == .Unsupported {return r}
		if r == .Accepted {return .Rejected}
	}
	if condition, found := json_get(schema, "if"); found {
		r := judge(v, condition, value, next)
		if r == .Unsupported {return r}
		if branch, chosen := json_get(schema, "then" if r == .Accepted else "else"); chosen {
			if result := judge(v, branch, value, next); result != .Accepted {return result}
		}
	}
	#partial switch value.kind {
	case .Object: return judge_object(v, schema, value, next)
	case .Array: return judge_array(v, schema, value, next)
	case .String:
		if !length_ok(v, schema, utf8.rune_count_in_string(value.text), "minLength", "maxLength") {return .Rejected}
	case .Number: return judge_number(v, schema, value)
	}
	return .Accepted
}

@(private = "file")
judge_number :: proc(v: ^Validator, schema, value: Json) -> Schema_Result {
	number: Decimal
	parsed := false
	for keyword in ([]string{"minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf"}) {
		rule := json_get(schema, keyword) or_continue
		if !parsed {
			ok: bool
			number, ok = decimal_of(value.text, v.allocator)
			if !ok {return .Rejected}
			parsed = true
		}
		bound, ok := decimal_of(rule.text, v.allocator)
		if !ok {return .Unsupported}
		if keyword == "multipleOf" {
			multiple, judged := decimal_multiple(number, bound, v.allocator)
			if !judged {return .Unsupported}
			if !multiple {return .Rejected}
			continue
		}
		order := decimal_compare(number, bound)
		fails := false
		switch keyword {
		case "minimum": fails = order < 0
		case "maximum": fails = order > 0
		case "exclusiveMinimum": fails = order <= 0
		case "exclusiveMaximum": fails = order >= 0
		}
		if fails {return .Rejected}
	}
	return .Accepted
}

@(private = "file")
judge_object :: proc(v: ^Validator, schema, value: Json, depth: int) -> Schema_Result {
	if !length_ok(v, schema, len(value.keys), "minProperties", "maxProperties") {return .Rejected}
	if required, found := json_get(schema, "required"); found {
		for name in required.items {
			if _, present := json_get(value, name.text); !present {return .Rejected}
		}
	}
	if dependencies, found := json_get(schema, "dependentRequired"); found {
		for key, i in dependencies.keys {
			if _, present := json_get(value, key); !present {continue}
			for name in dependencies.items[i].items {
				if _, has := json_get(value, name.text); !has {return .Rejected}
			}
		}
	}
	if dependencies, found := json_get(schema, "dependentSchemas"); found {
		for key, i in dependencies.keys {
			if _, present := json_get(value, key); !present {continue}
			if r := judge(v, dependencies.items[i], value, depth); r != .Accepted {return r}
		}
	}
	properties, _ := json_get(schema, "properties")
	names, has_names := json_get(schema, "propertyNames")
	extra, has_extra := json_get(schema, "additionalProperties")
	for key, i in value.keys {
		if has_names {
			if r := judge(v, names, {kind = .String, text = key}, depth); r != .Accepted {return r}
		}
		child, covered := json_get(properties, key)
		if !covered {
			if !has_extra {continue}
			child = extra
		}
		if r := judge(v, child, value.items[i], depth); r != .Accepted {return r}
	}
	return .Accepted
}

@(private = "file")
judge_array :: proc(v: ^Validator, schema, value: Json, depth: int) -> Schema_Result {
	if !length_ok(v, schema, len(value.items), "minItems", "maxItems") {return .Rejected}
	if unique, found := json_get(schema, "uniqueItems"); found && unique.boolean {
		for item, i in value.items {
			for other in value.items[:i] {
				if !spend(v, depth) {return .Unsupported}
				if json_equal(other, item, v.allocator) {return .Rejected}
			}
		}
	}
	prefix, _ := json_get(schema, "prefixItems")
	rest, has_rest := json_get(schema, "items")
	for item, i in value.items {
		child := rest
		if i < len(prefix.items) {
			child = prefix.items[i]
		} else if !has_rest {
			continue
		}
		if r := judge(v, child, item, depth); r != .Accepted {return r}
	}
	contains, found := json_get(schema, "contains")
	if !found {return .Accepted}
	count := u64(0)
	for item in value.items {
		r := judge(v, contains, item, depth)
		if r == .Unsupported {return r}
		if r == .Accepted {count += 1}
	}
	low, high := u64(1), max(u64)
	if bound, given := json_get(schema, "minContains"); given {low, _ = count_of(bound, v.allocator)}
	if bound, given := json_get(schema, "maxContains"); given {high, _ = count_of(bound, v.allocator)}
	return .Rejected if count < low || count > high else .Accepted
}

// allocator should be an arena.
schema_validate :: proc(schema, value: Json, allocator := context.allocator) -> Schema_Result {
	v := Validator{root = schema, refs = make([dynamic]string, allocator), allocator = allocator}
	if !supported(&v, schema, 0) {return .Unsupported}
	v.steps = 0
	return judge(&v, schema, value, 0)
}
