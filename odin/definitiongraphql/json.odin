package definitiongraphql

// A small canonical JSON tree for definition documents. Objects are kept sorted
// by key, numbers keep their spelling and strings are held decoded, so equal
// values always serialize to equal bytes. All memory comes from the caller's
// allocator, which is expected to be an arena.

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"

MAX_JSON_DEPTH :: 128
MAX_PATCH_BYTES :: 1024 * 1024
MAX_PATCH_OPERATIONS :: 1024

Json_Kind :: enum u8 {
	Null,
	Bool,
	Number,
	String,
	Array,
	Object,
}

Member :: struct {
	key:   string,
	value: Json,
}

Json :: struct {
	kind:    Json_Kind,
	text:    string, // literal spelling, or decoded characters of a string
	items:   [dynamic]Json,
	members: [dynamic]Member,
}

@(private)
Reader :: struct {
	text: string,
	at:   int,
	a:    mem.Allocator,
}

@(private)
skip_space :: proc(r: ^Reader) {
	for r.at < len(r.text) {
		switch r.text[r.at] {
		case ' ', '\t', '\n', '\r': r.at += 1
		case: return
		}
	}
}

@(private)
take :: proc(r: ^Reader, c: u8) -> bool {
	skip_space(r)
	if r.at < len(r.text) && r.text[r.at] == c {
		r.at += 1
		return true
	}
	return false
}

@(private)
hex_quad :: proc(r: ^Reader) -> (code: rune, ok: bool) {
	if r.at + 4 > len(r.text) {return 0, false}
	for _ in 0 ..< 4 {
		c := r.text[r.at]
		digit: rune
		switch c {
		case '0' ..= '9': digit = rune(c - '0')
		case 'a' ..= 'f': digit = rune(c - 'a' + 10)
		case 'A' ..= 'F': digit = rune(c - 'A' + 10)
		case: return 0, false
		}
		code = code * 16 + digit
		r.at += 1
	}
	return code, true
}

// The reader stands on the opening quote.
@(private)
read_string :: proc(r: ^Reader) -> (result: string, ok: bool) {
	if !take(r, '"') {return "", false}
	out, builder_err := strings.builder_make(r.a)
	if builder_err != nil {return "", false}
	for r.at < len(r.text) {
		c := r.text[r.at]
		r.at += 1
		if c == '"' {return strings.to_string(out), true}
		if c < 0x20 {return "", false}
		if c == '\\' {
			if r.at >= len(r.text) {return "", false}
			c = r.text[r.at]
			r.at += 1
			switch c {
			case '"', '\\', '/':
			case 'b': c = '\b'
			case 'f': c = '\f'
			case 'n': c = '\n'
			case 'r': c = '\r'
			case 't': c = '\t'
			case 'u':
				code := hex_quad(r) or_return
				if utf16.is_surrogate(code) {
					if r.at + 2 > len(r.text) || r.text[r.at] != '\\' || r.text[r.at + 1] != 'u' {return "", false}
					r.at += 2
					low := hex_quad(r) or_return
					code = utf16.decode_surrogate_pair(code, low)
					if code == utf8.RUNE_ERROR {return "", false}
				}
				if _, err := strings.write_rune(&out, code); err != nil {return "", false}
				continue
			case: return "", false
			}
		}
		if _, err := strings.write_byte(&out, c); err != nil {return "", false}
	}
	return "", false
}

@(private)
digits :: proc(r: ^Reader) -> int {
	start := r.at
	for r.at < len(r.text) && r.text[r.at] >= '0' && r.text[r.at] <= '9' {r.at += 1}
	return r.at - start
}

@(private)
read_number :: proc(r: ^Reader) -> (string, bool) {
	start := r.at
	if r.at < len(r.text) && r.text[r.at] == '-' {r.at += 1}
	leading_zero := r.at < len(r.text) && r.text[r.at] == '0'
	whole := digits(r)
	if whole == 0 || (leading_zero && whole > 1) {return "", false}
	if r.at < len(r.text) && r.text[r.at] == '.' {
		r.at += 1
		if digits(r) == 0 {return "", false}
	}
	if r.at < len(r.text) && (r.text[r.at] == 'e' || r.text[r.at] == 'E') {
		r.at += 1
		if r.at < len(r.text) && (r.text[r.at] == '+' || r.text[r.at] == '-') {r.at += 1}
		if digits(r) == 0 {return "", false}
	}
	return r.text[start:r.at], true
}

@(private)
member_less :: proc(a, b: Member) -> bool {
	return a.key < b.key
}

@(private)
read_value :: proc(r: ^Reader, depth: int) -> (value: Json, ok: bool) {
	if depth > MAX_JSON_DEPTH {return {}, false}
	skip_space(r)
	if r.at >= len(r.text) {return {}, false}
	switch r.text[r.at] {
	case '{':
		r.at += 1
		value.kind = .Object
		members, make_err := make([dynamic]Member, r.a)
		if make_err != nil {return {}, false}
		value.members = members
		if take(r, '}') {return value, true}
		for {
			key := read_string(r) or_return
			if !take(r, ':') {return {}, false}
			child := read_value(r, depth + 1) or_return
			if _, err := append(&value.members, Member{key, child}); err != nil {return {}, false}
			if take(r, ',') {continue}
			if !take(r, '}') {return {}, false}
			break
		}
		slice.sort_by(value.members[:], member_less)
		for i in 1 ..< len(value.members) {
			if value.members[i - 1].key == value.members[i].key {return {}, false}
		}
		return value, true
	case '[':
		r.at += 1
		value.kind = .Array
		items, make_err := make([dynamic]Json, r.a)
		if make_err != nil {return {}, false}
		value.items = items
		if take(r, ']') {return value, true}
		for {
			child := read_value(r, depth + 1) or_return
			if _, err := append(&value.items, child); err != nil {return {}, false}
			if take(r, ',') {continue}
			if !take(r, ']') {return {}, false}
			return value, true
		}
	case '"':
		text := read_string(r) or_return
		return Json{kind = .String, text = text}, true
	case 'n', 't', 'f':
		for word in ([]string{"null", "true", "false"}) {
			if strings.has_prefix(r.text[r.at:], word) {
				r.at += len(word)
				return Json{kind = .Null if word == "null" else .Bool, text = word}, true
			}
		}
		return {}, false
	}
	number := read_number(r) or_return
	return Json{kind = .Number, text = number}, true
}

// The whole text must be one value. Duplicate object keys are refused.
json_parse :: proc(text: string, a: mem.Allocator) -> (Json, bool) {
	if !utf8.valid_string(text) {return {}, false}
	r := Reader{text = text, a = a}
	value, ok := read_value(&r, 1)
	if !ok {return {}, false}
	skip_space(&r)
	if r.at != len(r.text) {return {}, false}
	return value, true
}

@(private)
write_text :: proc(out: ^strings.Builder, text: string) -> mem.Allocator_Error {
	hex := "0123456789abcdef"
	_ = strings.write_byte(out, '"') or_return
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"': _ = strings.write_string(out, "\\\"") or_return
		case '\\': _ = strings.write_string(out, "\\\\") or_return
		case '\b': _ = strings.write_string(out, "\\b") or_return
		case '\f': _ = strings.write_string(out, "\\f") or_return
		case '\n': _ = strings.write_string(out, "\\n") or_return
		case '\r': _ = strings.write_string(out, "\\r") or_return
		case '\t': _ = strings.write_string(out, "\\t") or_return
		case:
			if c >= 0x20 {
				_ = strings.write_byte(out, c) or_return
				continue
			}
			_ = strings.write_string(out, "\\u00") or_return
			_ = strings.write_byte(out, hex[c >> 4]) or_return
			_ = strings.write_byte(out, hex[c & 15]) or_return
		}
	}
	_ = strings.write_byte(out, '"') or_return
	return nil
}

@(private)
write_value :: proc(out: ^strings.Builder, value: Json) -> mem.Allocator_Error {
	switch value.kind {
	case .Null, .Bool, .Number: _ = strings.write_string(out, value.text) or_return
	case .String: write_text(out, value.text) or_return
	case .Array:
		_ = strings.write_byte(out, '[') or_return
		for item, i in value.items {
			if i > 0 {_ = strings.write_byte(out, ',') or_return}
			write_value(out, item) or_return
		}
		_ = strings.write_byte(out, ']') or_return
	case .Object:
		_ = strings.write_byte(out, '{') or_return
		for member, i in value.members {
			if i > 0 {_ = strings.write_byte(out, ',') or_return}
			write_text(out, member.key) or_return
			_ = strings.write_byte(out, ':') or_return
			write_value(out, member.value) or_return
		}
		_ = strings.write_byte(out, '}') or_return
	}
	return nil
}

// Compact JSON with sorted object keys, backed by the caller’s arena.
// An allocation failure returns an empty string.
json_write :: proc(value: Json, a: mem.Allocator) -> string {
	out, err := strings.builder_make(a)
	if err != nil || write_value(&out, value) != nil {return ""}
	return strings.to_string(out)
}

canonical :: proc(document: []u8, a: mem.Allocator) -> (string, bool) {
	value, ok := json_parse(string(document), a)
	if !ok {return "", false}
	rendered := json_write(value, a)
	return rendered, rendered != ""
}

// Upper bound of the bytes a string occupies inside a JSON response.
escaped_size :: proc(text: string) -> int {
	size := 2
	for i in 0 ..< len(text) {
		switch text[i] {
		case '"', '\\', '\b', '\f', '\n', '\r', '\t': size += 2
		case 0 ..< 0x08, 0x0b, 0x0e ..< 0x20: size += 6
		case: size += 1
		}
	}
	return size
}

// ---------------------------------------------------------------------------
// Difference
// ---------------------------------------------------------------------------

Diff_Row :: struct {
	path, op:              string,
	before, after:         string,
	has_before, has_after: bool,
}

@(private)
pointer_join :: proc(path, key: string, a: mem.Allocator) -> (text: string, err: mem.Allocator_Error) {
	out := strings.builder_make(a) or_return
	_ = strings.write_string(&out, path) or_return
	_ = strings.write_byte(&out, '/') or_return
	for i in 0 ..< len(key) {
		switch key[i] {
		case '~': _ = strings.write_string(&out, "~0") or_return
		case '/': _ = strings.write_string(&out, "~1") or_return
		case: _ = strings.write_byte(&out, key[i]) or_return
		}
	}
	return strings.to_string(out), nil
}

// Objects are walked by the sorted union of their keys. Arrays and leaves
// change as units. A missing side has no value.
@(private)
diff_walk :: proc(path: string, before, after: ^Json, rows: ^[dynamic]Diff_Row, a: mem.Allocator) -> mem.Allocator_Error {
	if before != nil && after != nil && before.kind == .Object && after.kind == .Object {
		i, k := 0, 0
		for i < len(before.members) || k < len(after.members) {
			older, newer: ^Json
			key: string
			switch {
			case k >= len(after.members) || (i < len(before.members) && before.members[i].key < after.members[k].key):
				key, older = before.members[i].key, &before.members[i].value
				i += 1
			case i >= len(before.members) || after.members[k].key < before.members[i].key:
				key, newer = after.members[k].key, &after.members[k].value
				k += 1
			case:
				key, older, newer = before.members[i].key, &before.members[i].value, &after.members[k].value
				i += 1
				k += 1
			}
			child_path := pointer_join(path, key, a) or_return
			diff_walk(child_path, older, newer, rows, a) or_return
		}
		return nil
	}
	row := Diff_Row{path = path}
	if before != nil {row.before, row.has_before = json_write(before^, a), true}
	if after != nil {row.after, row.has_after = json_write(after^, a), true}
	if (row.has_before && row.before == "") || (row.has_after && row.after == "") {return .Out_Of_Memory}
	if row.has_before && row.has_after && row.before == row.after {return nil}
	row.op = "add" if before == nil else ("remove" if after == nil else "replace")
	_, err := append(rows, row)
	return err
}

json_diff :: proc(before, after: Json, a: mem.Allocator, out_of_memory: ^bool = nil) -> []Diff_Row {
	left, right := before, after
	rows, alloc_err := make([dynamic]Diff_Row, a)
	if alloc_err != nil || diff_walk("", &left, &right, &rows, a) != nil {
		if out_of_memory != nil {out_of_memory^ = true}
		return nil
	}
	return rows[:]
}

// ---------------------------------------------------------------------------
// Patch
// ---------------------------------------------------------------------------

Patch_Kind :: enum u8 {
	Add,
	Remove,
	Replace,
	Test,
}

Patch_Operation :: struct {
	kind:  Patch_Kind,
	path:  []string, // decoded pointer tokens
	value: Json,
}

@(private)
pointer_tokens :: proc(pointer: string, a: mem.Allocator) -> ([]string, bool) {
	tokens, make_err := make([dynamic]string, a)
	if make_err != nil {return nil, false}
	if pointer == "" {return tokens[:], true}
	if pointer[0] != '/' {return nil, false}
	rest := pointer[1:]
	for {
		end := strings.index_byte(rest, '/')
		part := rest if end < 0 else rest[:end]
		out, builder_err := strings.builder_make(a)
		if builder_err != nil {return nil, false}
		for i := 0; i < len(part); i += 1 {
			if part[i] != '~' {
				if _, err := strings.write_byte(&out, part[i]); err != nil {return nil, false}
				continue
			}
			if i + 1 >= len(part) || (part[i + 1] != '0' && part[i + 1] != '1') {return nil, false}
			i += 1
			if _, err := strings.write_byte(&out, '~' if part[i] == '0' else '/'); err != nil {return nil, false}
		}
		if _, err := append(&tokens, strings.to_string(out)); err != nil {return nil, false}
		if end < 0 {break}
		rest = rest[end + 1:]
	}
	return tokens[:], true
}

@(private)
member_index :: proc(members: []Member, key: string) -> (int, bool) {
	low, high := 0, len(members)
	for low < high {
		mid := (low + high) / 2
		if members[mid].key < key {low = mid + 1} else {high = mid}
	}
	return low, low < len(members) && members[low].key == key
}

// Every row has exactly the keys its operation needs.
parse_patch :: proc(text: string, a: mem.Allocator) -> (operations: []Patch_Operation, ok: bool) {
	if len(text) > MAX_PATCH_BYTES {return nil, false}
	root, parsed := json_parse(text, a)
	if !parsed || root.kind != .Array || len(root.items) > MAX_PATCH_OPERATIONS {return nil, false}
	out, err := make([]Patch_Operation, len(root.items), a)
	if err != nil {return nil, false}
	names := [Patch_Kind]string{.Add = "add", .Remove = "remove", .Replace = "replace", .Test = "test"}
	for &row, i in root.items {
		if row.kind != .Object {return nil, false}
		op_at, has_op := member_index(row.members[:], "op")
		path_at, has_path := member_index(row.members[:], "path")
		if !has_op || !has_path {return nil, false}
		op, path := row.members[op_at].value, row.members[path_at].value
		if op.kind != .String || path.kind != .String {return nil, false}
		known := false
		for name, kind in names {
			if op.text == name {out[i].kind, known = kind, true}
		}
		if !known {return nil, false}
		value_at, has_value := member_index(row.members[:], "value")
		needs_value := out[i].kind != .Remove
		if has_value != needs_value || len(row.members) != (3 if needs_value else 2) {return nil, false}
		if needs_value {out[i].value = row.members[value_at].value}
		out[i].path = pointer_tokens(path.text, a) or_return
	}
	return out, true
}

// Decimal array position without a leading zero.
@(private)
array_index :: proc(token: string) -> (int, bool) {
	if len(token) == 0 || len(token) > 9 || (len(token) > 1 && token[0] == '0') {return 0, false}
	n := 0
	for i in 0 ..< len(token) {
		if token[i] < '0' || token[i] > '9' {return 0, false}
		n = n * 10 + int(token[i] - '0')
	}
	return n, true
}

@(private)
apply_at :: proc(node: ^Json, path: []string, operation: Patch_Operation, a: mem.Allocator) -> bool {
	if len(path) == 0 {
		#partial switch operation.kind {
		case .Add, .Replace:
			node^ = operation.value
			return true
		case .Test:
			actual := json_write(node^, a)
			return actual != "" && actual == json_write(operation.value, a)
		}
		return false
	}
	token, leaf := path[0], len(path) == 1
	#partial switch node.kind {
	case .Object:
		at, found := member_index(node.members[:], token)
		if !leaf {return found && apply_at(&node.members[at].value, path[1:], operation, a)}
		switch operation.kind {
		case .Add:
			if found {
				node.members[at].value = operation.value
				return true
			}
			inserted, err := inject_at(&node.members, at, Member{token, operation.value})
			return inserted && err == nil
		case .Remove:
			if found {ordered_remove(&node.members, at)}
			return found
		case .Replace, .Test:
			return found && apply_at(&node.members[at].value, nil, operation, a)
		}
	case .Array:
		if leaf && operation.kind == .Add {
			at, valid := len(node.items), token == "-"
			if !valid {at, valid = array_index(token)}
			if !valid || at > len(node.items) {return false}
			inserted, err := inject_at(&node.items, at, operation.value)
			return inserted && err == nil
		}
		at, valid := array_index(token)
		if !valid || at >= len(node.items) {return false}
		if leaf && operation.kind == .Remove {
			ordered_remove(&node.items, at)
			return true
		}
		return apply_at(&node.items[at], path[1:], operation, a)
	}
	return false
}

// Apply every operation in order to a private candidate. Any failure refuses
// the whole patch.
apply_patch :: proc(document: ^Json, patch: []Patch_Operation, a: mem.Allocator) -> bool {
	for operation in patch {
		if !apply_at(document, operation.path, operation, a) {return false}
	}
	return true
}
