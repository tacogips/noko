#+build darwin
package main

// Strict JSON for the private task binding and the client's response check, and
// the canonical form of reported evidence. Objects reject duplicate keys, the
// whole input is one value, numbers are unsigned integers and \u escapes are
// limited to control characters.

import "core:mem"
import gql "../../../vendor/odin-graphql/graphql"

TASK_JSON_DEPTH :: 8

Task_Json :: struct {
	s:     string,
	at:    int,
	arena: mem.Allocator,
}

task_json_parse :: proc(s: string, arena: mem.Allocator) -> (gql.Value, bool) {
	p := Task_Json{s = s, arena = arena}
	v, ok := task_json_value(&p, 0)
	task_json_ws(&p)
	if !ok || p.at != len(p.s) {return {}, false}
	return v, true
}

@(private = "file")
task_json_ws :: proc(p: ^Task_Json) {
	for p.at < len(p.s) {
		switch p.s[p.at] {
		case ' ', '\t', '\r', '\n': p.at += 1
		case: return
		}
	}
}

@(private = "file")
task_json_eat :: proc(p: ^Task_Json, c: u8) -> bool {
	task_json_ws(p)
	if p.at < len(p.s) && p.s[p.at] == c {
		p.at += 1
		return true
	}
	return false
}

@(private = "file")
task_json_hex :: proc(c: u8) -> (int, bool) {
	switch c {
	case '0' ..= '9': return int(c - '0'), true
	case 'a' ..= 'f': return int(c - 'a') + 10, true
	}
	return 0, false
}

@(private = "file")
task_json_string :: proc(p: ^Task_Json) -> (string, bool) {
	if !task_json_eat(p, '"') {return "", false}
	// Decoded text is never longer than its source.
	out, err := make([]u8, len(p.s) - p.at, p.arena)
	if err != nil {return "", false}
	n := 0
	for p.at < len(p.s) {
		c := p.s[p.at]
		p.at += 1
		if c == '"' {return string(out[:n]), true}
		if c < 0x20 {return "", false}
		if c == '\\' {
			if p.at >= len(p.s) {return "", false}
			e := p.s[p.at]
			p.at += 1
			switch e {
			case '"', '\\', '/': c = e
			case 'b': c = '\b'
			case 'f': c = '\f'
			case 'n': c = '\n'
			case 'r': c = '\r'
			case 't': c = '\t'
			case 'u':
				if len(p.s) - p.at < 4 || p.s[p.at] != '0' || p.s[p.at + 1] != '0' {return "", false}
				hi, a := task_json_hex(p.s[p.at + 2])
				lo, b := task_json_hex(p.s[p.at + 3])
				if !a || !b || hi > 1 {return "", false}
				c = u8(hi * 16 + lo)
				p.at += 4
			case: return "", false
			}
		}
		out[n] = c
		n += 1
	}
	return "", false
}

@(private = "file")
task_json_value :: proc(p: ^Task_Json, depth: int) -> (gql.Value, bool) {
	if depth > TASK_JSON_DEPTH {return {}, false}
	task_json_ws(p)
	if p.at >= len(p.s) {return {}, false}
	rest := p.s[p.at:]
	switch {
	case rest[0] == '"':
		s, ok := task_json_string(p)
		return gql.v_str(s), ok
	case rest[0] == '{':
		p.at += 1
		fields := make([dynamic]gql.Field_Value, p.arena)
		if task_json_eat(p, '}') {return gql.v_obj(fields[:]), true}
		for {
			name, nok := task_json_string(p)
			if !nok || !task_json_eat(p, ':') || len(fields) >= 64 {return {}, false}
			for f in fields {
				if f.name == name {return {}, false}
			}
			v, ok := task_json_value(p, depth + 1)
			if !ok {return {}, false}
			append(&fields, gql.Field_Value{name, v})
			if task_json_eat(p, '}') {return gql.v_obj(fields[:]), true}
			if !task_json_eat(p, ',') {return {}, false}
		}
	case rest[0] == '[':
		p.at += 1
		items := make([dynamic]gql.Value, p.arena)
		if task_json_eat(p, ']') {return gql.v_list(items[:]), true}
		for {
			v, ok := task_json_value(p, depth + 1)
			if !ok || len(items) >= 64 {return {}, false}
			append(&items, v)
			if task_json_eat(p, ']') {return gql.v_list(items[:]), true}
			if !task_json_eat(p, ',') {return {}, false}
		}
	case len(rest) >= 4 && rest[:4] == "true":
		p.at += 4
		return gql.v_bool(true), true
	case len(rest) >= 5 && rest[:5] == "false":
		p.at += 5
		return gql.v_bool(false), true
	case len(rest) >= 4 && rest[:4] == "null":
		p.at += 4
		return gql.v_null(), true
	case rest[0] >= '0' && rest[0] <= '9':
		n: i64
		digits := 0
		for p.at < len(p.s) && p.s[p.at] >= '0' && p.s[p.at] <= '9' {
			if digits > 0 && n == 0 || digits >= 18 {return {}, false}
			n = n * 10 + i64(p.s[p.at] - '0')
			p.at += 1
			digits += 1
		}
		return gql.v_int(n), true
	}
	return {}, false
}

@(private = "file")
task_canon_string :: proc(out: ^[dynamic]u8, s: string) {
	HEX := "0123456789abcdef"
	append(out, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"': append(out, "\\\"")
		case '\\': append(out, "\\\\")
		case '\b': append(out, "\\b")
		case '\f': append(out, "\\f")
		case '\n': append(out, "\\n")
		case '\r': append(out, "\\r")
		case '\t': append(out, "\\t")
		case:
			if c < 0x20 {
				append(out, "\\u00")
				append(out, HEX[c >> 4], HEX[c & 15])
			} else {
				append(out, c)
			}
		}
	}
	append(out, '"')
}

@(private = "file")
task_canon_int :: proc(out: ^[dynamic]u8, v: i64) {
	x := u64(v)
	if v < 0 {
		append(out, '-')
		x = u64(-(v + 1)) + 1
	}
	digits: [20]u8
	i := len(digits)
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	append(out, ..digits[i:])
}

// Recursively key-sorted compact form. False for a float or a duplicate key.
task_canon :: proc(out: ^[dynamic]u8, v: gql.Value, depth: int) -> bool {
	if depth > TASK_JSON_DEPTH {return false}
	#partial switch v.kind {
	case .Null: append(out, "null")
	case .Bool: append(out, v.b ? "true" : "false")
	case .Int: task_canon_int(out, v.i)
	case .String, .Enum: task_canon_string(out, v.s)
	case .List:
		append(out, '[')
		for item, i in v.items {
			if i > 0 {append(out, ',')}
			if !task_canon(out, item, depth + 1) {return false}
		}
		append(out, ']')
	case .Object:
		if len(v.fields) > 64 {return false}
		used: [64]bool
		append(out, '{')
		for n in 0 ..< len(v.fields) {
			best := -1
			for f, i in v.fields {
				if used[i] {continue}
				if best < 0 || f.name < v.fields[best].name {best = i}
			}
			used[best] = true
			if n > 0 {
				append(out, ',')
			}
			task_canon_string(out, v.fields[best].name)
			append(out, ':')
			if !task_canon(out, v.fields[best].value, depth + 1) {return false}
		}
		append(out, '}')
	case: return false
	}
	return true
}
