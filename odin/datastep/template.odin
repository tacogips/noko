package datastep

import "core:strings"

// Templates follow the Rust renderer: a configuration string that contains
// "{{" or "}}" is, after trimming, exactly one {{ path }}. The value is inserted
// once and never rendered again.

@(private)
has_template_text :: proc(s: string) -> bool {
	return strings.contains(s, "{{") || strings.contains(s, "}}")
}

@(private)
has_template :: proc(v: ^Value) -> bool {
	#partial switch v.kind {
	case .String: return has_template_text(v.text)
	case .Array:
		for item in v.items {
			if has_template(item) {return true}
		}
	case .Object:
		for m in v.members {
			if has_template(m.value) {return true}
		}
	}
	return false
}

// The path of a well formed template string. Every segment is nonempty.
@(private)
template_path :: proc(s: string) -> (string, bool) {
	text := strings.trim_space(s)
	if len(text) < 4 || !strings.has_prefix(text, "{{") || !strings.has_suffix(text, "}}") {return "", false}
	path := strings.trim_space(text[2:len(text)-2])
	if len(path) == 0 {return "", false}
	previous: u8 = '.'
	for i in 0 ..< len(path) {
		c := path[i]
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '_', '-':
		case '.':
			if previous == '.' {return "", false}
		case: return "", false
		}
		previous = c
	}
	if previous == '.' {return "", false}
	return path, true
}

// "input" names the whole input; any other first segment a member of it. Later
// segments go through objects only.
@(private)
resolve_template :: proc(w: ^Work, path: string, input: ^Value) -> (^Value, Reason) {
	current := input
	rest := path
	first := true
	for {
		at := strings.index_byte(rest, '.')
		segment := rest if at < 0 else rest[:at]
		if r := tick(w); r != .None {return nil, r}
		if !(first && segment == "input") {
			next, ok := member(current, segment)
			if !ok {return nil, .Missing}
			current = next
		}
		first = false
		if at < 0 {return current, .None}
		rest = rest[at+1:]
	}
}

// Returns v itself when nothing below it holds a template.
@(private)
render :: proc(w: ^Work, v: ^Value, input: ^Value) -> (^Value, Reason) {
	if r := tick(w); r != .None {return nil, r}
	#partial switch v.kind {
	case .String:
		if !has_template_text(v.text) {return v, .None}
		path, ok := template_path(v.text)
		if !ok {return nil, .Template}
		return resolve_template(w, path, input)
	case .Array:
		out, err := make([]^Value, len(v.items), w.a)
		if err != nil {return nil, .Out_Of_Memory}
		changed := false
		for item, i in v.items {
			next, r := render(w, item, input)
			if r != .None {return nil, r}
			out[i] = next
			changed |= next != item
		}
		if !changed {return v, .None}
		return mk_array(w, out)
	case .Object:
		out, err := make([]Member, len(v.members), w.a)
		if err != nil {return nil, .Out_Of_Memory}
		changed := false
		for m, i in v.members {
			next, r := render(w, m.value, input)
			if r != .None {return nil, r}
			out[i] = {m.key, next}
			changed |= next != m.value
		}
		if !changed {return v, .None}
		return mk_object(w, out)
	}
	return v, .None
}

// Template syntax only, for a configuration that has no input yet.
@(private)
check_templates :: proc(v: ^Value) -> Reason {
	#partial switch v.kind {
	case .String:
		if has_template_text(v.text) {
			if _, ok := template_path(v.text); !ok {return .Template}
		}
	case .Array:
		for item in v.items {
			if r := check_templates(item); r != .None {return r}
		}
	case .Object:
		for m in v.members {
			if r := check_templates(m.value); r != .None {return r}
		}
	}
	return .None
}
