package containercli

// Extract `[sandbox.default_container]` from the host `config.toml`. Other
// content is skipped by splitting keys, strings and brackets. A spelling that
// could set the same settings another way (inline table, dotted key, nested
// table) is refused rather than ignored.

import "core:strings"
import reg "../containerregistry"

CONFIG_BYTES :: 1024 * 1024

@(private)
Scope :: enum u8 {
	Top,
	Sandbox,
	Target,
	Other,
}

@(private)
Scan :: struct {
	s:   string,
	pos: int,
}

@(private)
peek :: proc(c: ^Scan, ahead := 0) -> u8 {
	return c.s[c.pos + ahead] if c.pos + ahead < len(c.s) else 0
}

@(private)
skip_blank :: proc(c: ^Scan) {
	for peek(c) == ' ' || peek(c) == '\t' {c.pos += 1}
}

@(private)
skip_lines :: proc(c: ^Scan) {
	for c.pos < len(c.s) {
		switch peek(c) {
		case ' ', '\t', '\r', '\n': c.pos += 1
		case '#':
			for c.pos < len(c.s) && peek(c) != '\n' {c.pos += 1}
		case: return
		}
	}
}

// Step over one string. simple is the body of a single line string without
// escapes, which is the only form a setting may take.
@(private)
scan_quoted :: proc(c: ^Scan) -> (body: string, simple: bool, ok: bool) {
	quote := peek(c)
	multi := peek(c, 1) == quote && peek(c, 2) == quote
	c.pos += 3 if multi else 1
	start := c.pos
	simple = !multi
	for c.pos < len(c.s) {
		ch := peek(c)
		if ch == '\\' && quote == '"' {
			simple = false
			c.pos += 2
			continue
		}
		if ch == '\n' && !multi {return "", false, false}
		if ch == quote {
			if !multi {
				body = c.s[start:c.pos]
				c.pos += 1
				return body, simple, true
			}
			if peek(c, 1) == quote && peek(c, 2) == quote {
				c.pos += 3
				// Up to two further quotes belong to the string.
				for extra := 0; extra < 2 && peek(c) == quote; extra += 1 {c.pos += 1}
				return "", false, true
			}
		}
		c.pos += 1
	}
	return "", false, false
}

// Read a dotted key into parts. count may exceed len(parts).
@(private)
scan_key :: proc(c: ^Scan, parts: []string) -> (count: int, ok: bool) {
	for {
		skip_blank(c)
		part := ""
		if peek(c) == '"' || peek(c) == '\'' {
			body, simple, quoted := scan_quoted(c)
			if !quoted || !simple {return 0, false}
			part = body
		} else {
			start := c.pos
			for {
				ch := peek(c)
				if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') {break}
				c.pos += 1
			}
			if c.pos == start {return 0, false}
			part = c.s[start:c.pos]
		}
		if count < len(parts) {parts[count] = part}
		count += 1
		skip_blank(c)
		if peek(c) != '.' {return count, true}
		c.pos += 1
	}
}

// Step over one value of any type, to the end of its last line.
@(private)
skip_value :: proc(c: ^Scan) -> bool {
	depth := 0
	some := false
	for c.pos < len(c.s) {
		switch peek(c) {
		case '"', '\'':
			_, _, ok := scan_quoted(c)
			if !ok {return false}
			some = true
			continue
		case '[', '{':
			depth += 1
		case ']', '}':
			depth -= 1
			if depth < 0 {return false}
		case '#':
			for c.pos < len(c.s) && peek(c) != '\n' {c.pos += 1}
			continue
		case '\n':
			if depth == 0 {return some}
		case ' ', '\t', '\r':
			c.pos += 1
			continue
		}
		some = true
		c.pos += 1
	}
	return some && depth == 0
}

// The returned strings borrow text. ok is false for anything refused.
parse_overrides :: proc(text: string) -> (out: reg.Overrides, ok: bool) {
	if len(text) > CONFIG_BYTES {return {}, false}
	c := Scan{s = text}
	scope := Scope.Top
	seen_target := false
	parts: [3]string
	for {
		skip_lines(&c)
		if c.pos >= len(c.s) {return out, true}
		if peek(&c) == '[' {
			c.pos += 1
			array := peek(&c) == '['
			if array {c.pos += 1}
			n := scan_key(&c, parts[:]) or_return
			if peek(&c) != ']' {return {}, false}
			c.pos += 1
			if array {
				if peek(&c) != ']' {return {}, false}
				c.pos += 1
			}
			skip_blank(&c)
			if peek(&c) == '#' {
				for c.pos < len(c.s) && peek(&c) != '\n' {c.pos += 1}
			}
			if c.pos < len(c.s) && peek(&c) != '\n' && peek(&c) != '\r' {return {}, false}
			scope = .Other
			if parts[0] == "sandbox" {
				if n == 1 {
					if array {return {}, false}
					scope = .Sandbox
				} else if parts[1] == "default_container" {
					if n != 2 || array || seen_target {return {}, false}
					seen_target = true
					scope = .Target
				}
			}
			continue
		}
		n := scan_key(&c, parts[:]) or_return
		if peek(&c) != '=' {return {}, false}
		c.pos += 1
		skip_blank(&c)
		setting := parts[0] == "profile" || parts[0] == "runtime" || parts[0] == "image"
		switch {
		case scope == .Top && parts[0] == "sandbox":
			return {}, false
		case scope == .Sandbox && parts[0] == "default_container":
			return {}, false
		case scope == .Target && setting:
			if n != 1 || (peek(&c) != '"' && peek(&c) != '\'') {return {}, false}
			body, simple, quoted := scan_quoted(&c)
			if !quoted || !simple {return {}, false}
			for i in 0 ..< len(body) {
				if body[i] < 0x20 || body[i] == 0x7f {return {}, false}
			}
			skip_blank(&c)
			if c.pos < len(c.s) && !strings.has_prefix(c.s[c.pos:], "\n") && !strings.has_prefix(c.s[c.pos:], "\r\n") && peek(&c) != '#' {return {}, false}
			switch parts[0] {
			case "profile":
				if out.has_profile {return {}, false}
				out.profile, out.has_profile = body, true
			case "runtime":
				if out.has_runtime {return {}, false}
				out.runtime, out.has_runtime = body, true
			case "image":
				if out.has_image {return {}, false}
				out.image, out.has_image = body, true
			}
		case:
			skip_value(&c) or_return
		}
	}
}
