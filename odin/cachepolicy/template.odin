// The `{{path}}` templates of authored JSON. A whole template inserts the JSON
// value, an embedded one inserts text, a missing path is an error and inserted
// data is never rendered again.
package cachepolicy

import "core:strings"

// The value at a dotted path below input. A leading "input" names input itself.
// The result borrows input.
resolve :: proc(path: string, input: Value) -> (value: Value, ok: bool) {
	if len(path) == 0 {
		return
	}
	for i in 0 ..< len(path) {
		c := path[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.' || c == '-') {
			return
		}
	}
	rest := path
	value = input
	first := true
	for {
		dot := strings.index_byte(rest, '.')
		part := rest if dot < 0 else rest[:dot]
		if len(part) == 0 {
			return value, false
		}
		if !(first && part == "input") {
			value = member(value, part) or_return
		}
		first = false
		if dot < 0 {
			return value, true
		}
		rest = rest[dot + 1:]
	}
}

// One authored string. Built text is at most limit bytes. Allocations belong to
// the arena-like allocator; the result may borrow source and input.
render_string :: proc(source: string, input: Value, limit: int, allocator := context.allocator) -> (result: Value, ok: bool) {
	context.allocator = allocator
	trimmed := strings.trim_space(source)
	if len(trimmed) >= 4 && strings.has_prefix(trimmed, "{{") && strings.has_suffix(trimmed, "}}") {
		path := trimmed[2:len(trimmed) - 2]
		if !strings.contains(path, "{{") && !strings.contains(path, "}}") {
			return resolve(strings.trim_space(path), input)
		}
	}
	b := strings.builder_make()
	rest := source
	for {
		at := strings.index(rest, "{{")
		if at < 0 {
			break
		}
		if strings.contains(rest[:at], "}}") {
			return
		}
		strings.write_string(&b, rest[:at])
		rest = rest[at + 2:]
		end := strings.index(rest, "}}")
		if end < 0 {
			return
		}
		found := resolve(strings.trim_space(rest[:end]), input) or_return
		#partial switch found.kind {
		case .Null:
		case .String:
			strings.write_string(&b, found.text)
		case:
			write_canonical(&b, found)
		}
		if strings.builder_len(b) > limit {
			return
		}
		rest = rest[end + 2:]
	}
	if strings.contains(rest, "}}") {
		return
	}
	strings.write_string(&b, rest)
	return Value{kind = .String, text = strings.to_string(b)}, true
}

@(private)
spend :: proc(budget: ^int, n: int) -> bool {
	if n > budget^ {
		return false
	}
	budget^ -= n
	return true
}

// Every string of value rendered against input. budget bounds the canonical
// size of the result, limit the text built by one embedded template.
render :: proc(value, input: Value, budget: ^int, depth: int, limit: int, allocator := context.allocator) -> (result: Value, ok: bool) {
	context.allocator = allocator
	if depth > 64 {
		return
	}
	#partial switch value.kind {
	case .String:
		if strings.contains(value.text, "{{") || strings.contains(value.text, "}}") {
			result = render_string(value.text, input, limit, allocator) or_return
			return result, spend(budget, len(canonical(result)))
		}
	case .Array:
		items, err := make([]Value, len(value.items))
		if err != nil {
			return
		}
		for item, i in value.items {
			items[i] = render(item, input, budget, depth + 1, limit, allocator) or_return
		}
		return Value{kind = .Array, items = items}, true
	case .Object:
		members, err := make([]Member, len(value.members))
		if err != nil {
			return
		}
		for m, i in value.members {
			if !spend(budget, len(m.key) + 2) {
				return
			}
			members[i].key = m.key
			members[i].value = render(m.value, input, budget, depth + 1, limit, allocator) or_return
		}
		return Value{kind = .Object, members = members}, true
	}
	return value, spend(budget, len(canonical(value)))
}
