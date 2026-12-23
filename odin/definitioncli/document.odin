// The version 1 document of a local plan, its strict patch, pointer and diff.
package definitioncli

import "core:mem"
import "core:strings"

// A local plan stores exactly one authored file.
SOURCE_FILE :: "workflow.json"
MAX_PATCH_BYTES :: 1024 * 1024
MAX_PATCH_OPERATIONS :: 1024

// {formatVersion, runtime: {workflow, nodePayloads}, authoredFiles}.
document :: proc(source: string, a: mem.Allocator) -> (result: Value, ok: bool) {
	workflow := decode(source, a) or_return
	if workflow.kind != .Object {
		return {}, false
	}
	runtime := object_value(a)
	set(&runtime, "workflow", workflow)
	set(&runtime, "nodePayloads", object_value(a))
	files := object_value(a)
	set(&files, SOURCE_FILE, string_value(source))
	result = object_value(a)
	set(&result, "formatVersion", Value{kind = .Number, text = "1"})
	set(&result, "runtime", runtime)
	set(&result, "authoredFiles", files)
	return result, true
}

// The authored view holds each JSON file as its parsed value.
authored_view :: proc(source: string, a: mem.Allocator) -> (result: Value, ok: bool) {
	workflow := decode(source, a) or_return
	result = object_value(a)
	set(&result, SOURCE_FILE, workflow)
	return result, true
}

// The source text of an edited view. An unchanged value keeps the previous
// text verbatim and a changed one is pretty printed. A local plan can neither
// gain nor lose a file.
source_from_view :: proc(view: Value, previous: string, a: mem.Allocator) -> (string, bool) {
	workflow, found := get(view, SOURCE_FILE)
	if !found || len(view.items) != 1 {
		return "", false
	}
	old, old_ok := decode(previous, a)
	if old_ok && equal(old, workflow) {
		return previous, true
	}
	return strings.concatenate({text_of(workflow, true, a), "\n"}, a), true
}

// Decode an archive as printed by show. Anything a local plan cannot keep is
// refused and never dropped.
archive_source :: proc(data: string, a: mem.Allocator) -> (source: string, ok: bool) {
	archive := decode(data, a) or_return
	if archive.kind != .Object || len(archive.items) != 3 {
		return "", false
	}
	version := get(archive, "formatVersion") or_return
	runtime := get(archive, "runtime") or_return
	files := get(archive, "authoredFiles") or_return
	if version.kind != .Number || version.text != "1" || runtime.kind != .Object || files.kind != .Object {
		return "", false
	}
	workflow := get(runtime, "workflow") or_return
	payloads := get(runtime, "nodePayloads") or_return
	if len(runtime.items) != 2 || payloads.kind != .Object || len(payloads.items) != 0 {
		return "", false
	}
	text := get(files, SOURCE_FILE) or_return
	if len(files.items) != 1 || text.kind != .String {
		return "", false
	}
	authored := decode(text.text, a) or_return
	if !equal(authored, workflow) {
		return "", false
	}
	return text.text, true
}

// Canonical decimal array index.
@(private)
array_index :: proc(token: string) -> (int, bool) {
	if len(token) == 0 || len(token) > 9 || (len(token) > 1 && token[0] == '0') {
		return 0, false
	}
	n := 0
	for i in 0 ..< len(token) {
		if token[i] < '0' || token[i] > '9' {
			return 0, false
		}
		n = n * 10 + int(token[i] - '0')
	}
	return n, true
}

@(private)
pointer_tokens :: proc(pointer: string, a: mem.Allocator) -> (tokens: []string, ok: bool) {
	if pointer == "" {
		return nil, true
	}
	if pointer[0] != '/' {
		return nil, false
	}
	parts := strings.split(pointer[1:], "/", a)
	for &part in parts {
		b := strings.builder_make(a)
		for i := 0; i < len(part); i += 1 {
			if part[i] != '~' {
				strings.write_byte(&b, part[i])
				continue
			}
			if i + 1 >= len(part) || (part[i + 1] != '0' && part[i + 1] != '1') {
				return nil, false
			}
			strings.write_byte(&b, '~' if part[i + 1] == '0' else '/')
			i += 1
		}
		part = strings.to_string(b)
	}
	return parts, true
}

@(private)
child :: proc(value: ^Value, token: string) -> (^Value, bool) {
	#partial switch value.kind {
	case .Object:
		i, found := key_position(value^, token)
		if found {
			return &value.items[i], true
		}
	case .Array:
		i, valid := array_index(token)
		if valid && i < len(value.items) {
			return &value.items[i], true
		}
	}
	return nil, false
}

// JSON Pointer lookup.
pointer :: proc(value: Value, path: string, a: mem.Allocator) -> (Value, bool) {
	tokens, ok := pointer_tokens(path, a)
	if !ok {
		return {}, false
	}
	current := value
	for token in tokens {
		next, found := child(&current, token)
		if !found {
			return {}, false
		}
		current = next^
	}
	return current, true
}

Operation_Kind :: enum u8 {
	Add,
	Remove,
	Replace,
	Test,
}

Operation :: struct {
	kind:  Operation_Kind,
	path:  string,
	value: Value,
}

// The diagnostic is empty on success and never repeats document text.
parse_patch :: proc(text: string, a: mem.Allocator) -> (operations: []Operation, diagnostic: string) {
	if len(text) > MAX_PATCH_BYTES {
		return nil, "patch is too large"
	}
	rows, ok := decode(text, a)
	if !ok {
		return nil, "invalid patch JSON"
	}
	if rows.kind != .Array || len(rows.items) > MAX_PATCH_OPERATIONS {
		return nil, "patch must be an array"
	}
	out := make([]Operation, len(rows.items), a)
	names := [Operation_Kind]string{.Add = "add", .Remove = "remove", .Replace = "replace", .Test = "test"}
	for row, i in rows.items {
		if row.kind != .Object {
			return nil, "invalid patch"
		}
		path, has_path := get(row, "path")
		if !has_path || path.kind != .String {
			return nil, "patch path is required"
		}
		op, _ := get(row, "op")
		found := false
		for name, kind in names {
			if op.kind == .String && op.text == name {
				out[i].kind = kind
				found = true
			}
		}
		want := 2 if out[i].kind == .Remove else 3
		if !found || len(row.items) != want {
			return nil, "invalid patch operation"
		}
		out[i].path = path.text
		if out[i].kind != .Remove {
			value, has_value := get(row, "value")
			if !has_value {
				return nil, "patch value is required"
			}
			out[i].value = value
		}
	}
	return out, ""
}

@(private)
apply_one :: proc(root: ^Value, operation: Operation, a: mem.Allocator) -> bool {
	tokens := pointer_tokens(operation.path, a) or_return
	if len(tokens) == 0 {
		switch operation.kind {
		case .Add, .Replace:
			root^ = clone(operation.value, a)
			return true
		case .Test:
			return equal(root^, operation.value)
		case .Remove:
		}
		return false
	}
	parent := root
	for token in tokens[:len(tokens) - 1] {
		parent = child(parent, token) or_return
	}
	last := tokens[len(tokens) - 1]
	#partial switch parent.kind {
	case .Object:
		i, found := key_position(parent^, last)
		switch operation.kind {
		case .Add:
			set(parent, last, clone(operation.value, a))
			return true
		case .Remove:
			if found {
				ordered_remove(&parent.keys, i)
				ordered_remove(&parent.items, i)
			}
		case .Replace:
			if found {
				parent.items[i] = clone(operation.value, a)
			}
		case .Test:
			return found && equal(parent.items[i], operation.value)
		}
		return found
	case .Array:
		if operation.kind == .Add {
			at := len(parent.items)
			if last != "-" {
				at = array_index(last) or_return
			}
			if at > len(parent.items) {
				return false
			}
			inject_at(&parent.items, at, clone(operation.value, a))
			return true
		}
		i := array_index(last) or_return
		if i >= len(parent.items) {
			return false
		}
		#partial switch operation.kind {
		case .Remove:
			ordered_remove(&parent.items, i)
		case .Replace:
			parent.items[i] = clone(operation.value, a)
		case .Test:
			return equal(parent.items[i], operation.value)
		}
		return true
	}
	return false
}

// All operations or none.
apply_patch :: proc(value: ^Value, operations: []Operation, a: mem.Allocator) -> bool {
	work := clone(value^, a)
	for operation in operations {
		apply_one(&work, operation, a) or_return
	}
	value^ = work
	return true
}

// Rust Debug text of a string.
@(private)
debug_string :: proc(out: ^strings.Builder, text: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(out, '"')
	for c in text {
		switch c {
		case '"':
			strings.write_string(out, `\"`)
		case '\\':
			strings.write_string(out, `\\`)
		case '\n':
			strings.write_string(out, `\n`)
		case '\r':
			strings.write_string(out, `\r`)
		case '\t':
			strings.write_string(out, `\t`)
		case 0:
			strings.write_string(out, `\0`)
		case:
			if c < 0x20 || (c >= 0x7f && c <= 0x9f) {
				strings.write_string(out, `\u{`)
				if c >= 16 {
					strings.write_byte(out, HEX[c >> 4])
				}
				strings.write_byte(out, HEX[c & 15])
				strings.write_byte(out, '}')
			} else {
				strings.write_rune(out, c)
			}
		}
	}
	strings.write_byte(out, '"')
}

// Debug text of one JSON value as the historical library prints it.
@(private)
debug_value :: proc(out: ^strings.Builder, value: Value) {
	switch value.kind {
	case .Null:
		strings.write_string(out, "Null")
	case .Bool:
		strings.write_string(out, "Bool(true)" if value.boolean else "Bool(false)")
	case .Number:
		strings.write_string(out, "Number(")
		strings.write_string(out, value.text)
		strings.write_byte(out, ')')
	case .String:
		strings.write_string(out, "String(")
		debug_string(out, value.text)
		strings.write_byte(out, ')')
	case .Array, .Object:
		object := value.kind == .Object
		strings.write_string(out, "Object {" if object else "Array [")
		for item, i in value.items {
			if i > 0 {
				strings.write_string(out, ", ")
			}
			if object {
				debug_string(out, value.keys[i])
				strings.write_string(out, ": ")
			}
			debug_value(out, item)
		}
		strings.write_byte(out, '}' if object else ']')
	}
}

@(private)
diff_entry :: proc(entries: ^Value, path: string, before, after: Maybe(Value), a: mem.Allocator) {
	b := strings.builder_make(a)
	strings.write_string(&b, "DiffEntry { path: ")
	debug_string(&b, path)
	sides := [2]Maybe(Value){before, after}
	labels := [2]string{", before: ", ", after: "}
	for side, i in sides {
		strings.write_string(&b, labels[i])
		if value, present := side.?; present {
			strings.write_string(&b, "Some(")
			debug_value(&b, value)
			strings.write_byte(&b, ')')
		} else {
			strings.write_string(&b, "None")
		}
	}
	strings.write_string(&b, " }")
	append(&entries.items, string_value(strings.to_string(b)))
}

@(private)
escape_segment :: proc(path, key: string, a: mem.Allocator) -> string {
	b := strings.builder_make(a)
	strings.write_string(&b, path)
	strings.write_byte(&b, '/')
	for i in 0 ..< len(key) {
		switch key[i] {
		case '~':
			strings.write_string(&b, "~0")
		case '/':
			strings.write_string(&b, "~1")
		case:
			strings.write_byte(&b, key[i])
		}
	}
	return strings.to_string(b)
}

@(private)
visit :: proc(entries: ^Value, path: string, before, after: Maybe(Value), a: mem.Allocator) {
	left, has_left := before.?
	right, has_right := after.?
	if has_left && has_right && left.kind == .Object && right.kind == .Object {
		// Both key lists are sorted, so a merge walks the sorted union.
		i, j := 0, 0
		for i < len(left.keys) || j < len(right.keys) {
			switch {
			case j == len(right.keys) || (i < len(left.keys) && left.keys[i] < right.keys[j]):
				visit(entries, escape_segment(path, left.keys[i], a), left.items[i], nil, a)
				i += 1
			case i == len(left.keys) || right.keys[j] < left.keys[i]:
				visit(entries, escape_segment(path, right.keys[j], a), nil, right.items[j], a)
				j += 1
			case:
				visit(entries, escape_segment(path, left.keys[i], a), left.items[i], right.items[j], a)
				i += 1
				j += 1
			}
		}
		return
	}
	if has_left && has_right && left.kind == .Array && right.kind == .Array {
		for index in 0 ..< max(len(left.items), len(right.items)) {
			b := strings.builder_make(a)
			strings.write_string(&b, path)
			strings.write_byte(&b, '/')
			strings.write_int(&b, index)
			x, y: Maybe(Value)
			if index < len(left.items) {
				x = left.items[index]
			}
			if index < len(right.items) {
				y = right.items[index]
			}
			visit(entries, strings.to_string(b), x, y, a)
		}
		return
	}
	if has_left != has_right || (has_left && !equal(left, right)) {
		diff_entry(entries, path, before, after, a)
	}
}

// An array of one printed entry per difference.
diff :: proc(before, after: Value, a: mem.Allocator) -> Value {
	entries := array_value(a)
	visit(&entries, "", before, after, a)
	return entries
}
