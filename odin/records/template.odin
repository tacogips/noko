package records

import "base:runtime"
import "core:encoding/json"
import "core:strings"

@(private)
mem_allocator :: runtime.Allocator

@(private)
clone_string :: proc(s: string, allocator: runtime.Allocator) -> string {
	r, _ := strings.clone(s, allocator)
	return r
}

Render_Error :: enum u8 {
	None,
	Depth,
	Malformed, // stray, unbalanced or mixed double braces
	Missing, // a path segment is empty or absent
	Too_Large,
}

// Rough compact JSON size of a value, used to bound expansion before any copy.
size_of_value :: proc(v: json.Value, depth := 0) -> int {
	if depth > MAX_DEPTH + 1 {
		return MAX_JSON + 1
	}
	switch x in v {
	case json.Null:
		return 4
	case json.Boolean:
		return 5
	case json.Integer, json.Float:
		return 24
	case json.String:
		return len(x) * 6 + 2
	case json.Array:
		n := 2
		for e in x {
			n += size_of_value(e, depth + 1) + 1
			if n > MAX_JSON {
				return n
			}
		}
		return n
	case json.Object:
		n := 2
		for k, e in x {
			n += len(k) * 6 + 3 + size_of_value(e, depth + 1) + 1
			if n > MAX_JSON {
				return n
			}
		}
		return n
	}
	return 0
}

@(private)
clone_value :: proc(v: json.Value, allocator: mem_allocator) -> json.Value {
	switch x in v {
	case json.Null, json.Boolean, json.Integer, json.Float:
		return v
	case json.String:
		return json.String(clone_string(string(x), allocator))
	case json.Array:
		out := make(json.Array, len(x), allocator)
		for e, i in x {
			out[i] = clone_value(e, allocator)
		}
		return out
	case json.Object:
		out := make(json.Object, len(x), allocator)
		for k, e in x {
			out[clone_string(k, allocator)] = clone_value(e, allocator)
		}
		return out
	}
	return nil
}

// Resolve a dotted path from the input root. Every segment must be nonempty.
resolve :: proc(input: json.Value, path: string) -> (json.Value, Render_Error) {
	cur := input
	start := 0
	for i := 0; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '.' {
			continue
		}
		seg := path[start:i]
		start = i + 1
		if len(seg) == 0 {
			return nil, .Missing
		}
		obj, is_obj := cur.(json.Object)
		if !is_obj {
			return nil, .Missing
		}
		next, found := obj[seg]
		if !found {
			return nil, .Missing
		}
		cur = next
	}
	return cur, .None
}

@(private)
trim :: proc(s: string) -> string {
	a, b := 0, len(s)
	for a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\n' || s[a] == '\r') {
		a += 1
	}
	for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\n' || s[b - 1] == '\r') {
		b -= 1
	}
	return s[a:b]
}

@(private)
contains_brace :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == '{' || s[i] == '}' {
			return true
		}
	}
	return false
}

// Render a template. A string that is exactly one trimmed double-brace
// path takes the JSON value found in input with its type preserved. A
// string with any other brace is malformed, so mixed interpolation fails.
// spent counts the bytes of every substitution and is checked before the
// value is copied. The result lives in allocator.
render :: proc(
	tmpl: json.Value,
	input: json.Value,
	spent: ^int,
	allocator: mem_allocator,
	depth := 0,
) -> (
	out: json.Value,
	err: Render_Error,
) {
	if depth > MAX_DEPTH {
		return nil, .Depth
	}
	switch x in tmpl {
	case json.Null, json.Boolean, json.Integer, json.Float:
		return tmpl, .None
	case json.String:
		s := string(x)
		if !contains_brace(s) {
			return json.String(clone_string(s, allocator)), .None
		}
		t := trim(s)
		if len(t) < 4 || t[:2] != "{{" || t[len(t) - 2:] != "}}" {
			return nil, .Malformed
		}
		path := trim(t[2:len(t) - 2])
		if contains_brace(path) {
			return nil, .Malformed
		}
		v := resolve(input, path) or_return
		spent^ += size_of_value(v)
		if spent^ > MAX_JSON {
			return nil, .Too_Large
		}
		return clone_value(v, allocator), .None
	case json.Array:
		res := make(json.Array, len(x), allocator)
		for e, i in x {
			res[i] = render(e, input, spent, allocator, depth + 1) or_return
		}
		return res, .None
	case json.Object:
		res := make(json.Object, len(x), allocator)
		for k, e in x {
			res[clone_string(k, allocator)] = render(e, input, spent, allocator, depth + 1) or_return
		}
		return res, .None
	}
	return nil, .Malformed
}
