#+build darwin
// Bounded TOML subset for the two policy layers. Anything outside the subset
// refuses, so an unrecognized document is never rewritten.
//
// Accepted: comments, table headers, bare or quoted keys, basic and literal
// strings, booleans, decimal integers and arrays of those values.
// Table arrays are accepted only for the two release receipt collections.
// Refused: floats, dates, inline tables, other table arrays, dotted keys and
// multiline strings.
package pluginpolicy_local

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_DEPTH :: 16

@(private)
Value :: union {
	string,
	bool,
	i64,
	^Array,
	^Table,
}

@(private)
Array :: struct {
	items:  [dynamic]Value,
	tables: bool, // built from [[name]] headers
}

@(private)
Entry :: struct {
	key:   string,
	value: Value,
}

@(private)
Table :: struct {
	entries: [dynamic]Entry,
	defined: bool, // named by its own header
}

@(private)
Parser :: struct {
	s:         string,
	i:         int,
	allocator: runtime.Allocator,
}

@(private)
new_table :: proc(a: runtime.Allocator) -> (t: ^Table, err: Error) {
	table, alloc_err := new(Table, a)
	if alloc_err != nil {return nil, .Memory}
	table.entries.allocator = a
	return table, .None
}

@(private)
destroy_value :: proc(v: Value, a: runtime.Allocator) {
	switch x in v {
	case string:
		delete(x, a)
	case bool, i64:
	case ^Array:
		for item in x.items {destroy_value(item, a)}
		delete(x.items)
		free(x, a)
	case ^Table:
		destroy_table(x, a)
	}
}

@(private)
destroy_table :: proc(t: ^Table, a: runtime.Allocator) {
	if t == nil {return}
	for entry in t.entries {
		delete(entry.key, a)
		destroy_value(entry.value, a)
	}
	delete(t.entries)
	free(t, a)
}

@(private)
find :: proc(t: ^Table, key: string) -> (index: int, found: bool) {
	for entry, i in t.entries {
		if entry.key == key {return i, true}
	}
	return 0, false
}

// Takes ownership of value. The key is copied.
@(private)
insert :: proc(t: ^Table, key: string, value: Value, a: runtime.Allocator) -> Error {
	copied, clone_err := strings.clone(key, a)
	if clone_err != nil {
		destroy_value(value, a)
		return .Memory
	}
	if _, err := append(&t.entries, Entry{copied, value}); err != nil {
		delete(copied, a)
		destroy_value(value, a)
		return .Memory
	}
	return .None
}

@(private)
peek :: proc(p: ^Parser, offset := 0) -> u8 {
	at := p.i + offset
	return at < len(p.s) ? p.s[at] : 0
}

@(private)
skip_space :: proc(p: ^Parser) {
	for peek(p) == ' ' || peek(p) == '\t' {p.i += 1}
}

@(private)
control :: proc(c: u8) -> bool {
	return (c < 0x20 && c != '\t') || c == 0x7f
}

// Consume an optional comment and one newline or the end of input.
@(private)
end_of_line :: proc(p: ^Parser) -> Error {
	skip_space(p)
	if peek(p) == '#' {
		for p.i < len(p.s) && p.s[p.i] != '\n' && p.s[p.i] != '\r' {
			if control(p.s[p.i]) {return .Invalid_Document}
			p.i += 1
		}
	}
	switch {
	case p.i >= len(p.s):
	case peek(p) == '\n':
		p.i += 1
	case peek(p) == '\r' && peek(p, 1) == '\n':
		p.i += 2
	case:
		return .Invalid_Document
	}
	return .None
}

// Skip blank lines and comments, as allowed between statements and in arrays.
@(private)
skip_blank :: proc(p: ^Parser) -> Error {
	for {
		skip_space(p)
		c := peek(p)
		if p.i >= len(p.s) || (c != '\n' && c != '\r' && c != '#') {return .None}
		end_of_line(p) or_return
	}
}

@(private)
hex_value :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9':
		return int(c - '0')
	case 'a' ..= 'f':
		return int(c - 'a') + 10
	case 'A' ..= 'F':
		return int(c - 'A') + 10
	}
	return -1
}

@(private)
put :: proc(out: ^[dynamic]u8, bytes: ..u8) -> Error {
	if _, err := append(out, ..bytes); err != nil {return .Memory}
	return .None
}

@(private)
string_body :: proc(p: ^Parser, quote: u8, out: ^[dynamic]u8) -> Error {
	for {
		if p.i >= len(p.s) {return .Invalid_Document}
		c := p.s[p.i]
		p.i += 1
		if c == quote {return .None}
		if control(c) {return .Invalid_Document}
		if c != '\\' || quote == '\'' {
			put(out, c) or_return
			continue
		}
		e := peek(p)
		p.i += 1
		digits := 0
		switch e {
		case 'b':
			put(out, '\b') or_return
		case 't':
			put(out, '\t') or_return
		case 'n':
			put(out, '\n') or_return
		case 'f':
			put(out, '\f') or_return
		case 'r':
			put(out, '\r') or_return
		case '"', '\\':
			put(out, e) or_return
		case 'u':
			digits = 4
		case 'U':
			digits = 8
		case:
			return .Invalid_Document
		}
		if digits == 0 {continue}
		code := 0
		for _ in 0 ..< digits {
			h := hex_value(peek(p))
			if h < 0 {return .Invalid_Document}
			code = code * 16 + h
			if code > 0x10ffff {return .Invalid_Document}
			p.i += 1
		}
		if code >= 0xd800 && code <= 0xdfff {return .Invalid_Document}
		encoded, n := utf8.encode_rune(rune(code))
		put(out, ..encoded[:n]) or_return
	}
}

// The result is owned by the caller.
@(private)
quoted :: proc(p: ^Parser) -> (out: string, err: Error) {
	quote := peek(p)
	if peek(p, 1) == quote && peek(p, 2) == quote {return "", .Invalid_Document}
	p.i += 1
	buf, make_err := make([dynamic]u8, 0, 16, p.allocator)
	if make_err != nil {return "", .Memory}
	defer delete(buf)
	string_body(p, quote, &buf) or_return
	copied, clone_err := strings.clone(string(buf[:]), p.allocator)
	if clone_err != nil {return "", .Memory}
	return copied, .None
}

@(private)
bare_byte :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// The result is owned by the caller.
@(private)
parse_key :: proc(p: ^Parser) -> (out: string, err: Error) {
	if c := peek(p); c == '"' || c == '\'' {return quoted(p)}
	start := p.i
	for bare_byte(peek(p)) {p.i += 1}
	if p.i == start {return "", .Invalid_Document}
	copied, clone_err := strings.clone(p.s[start:p.i], p.allocator)
	if clone_err != nil {return "", .Memory}
	return copied, .None
}

@(private)
integer :: proc(p: ^Parser) -> (out: i64, err: Error) {
	negative := peek(p) == '-'
	if c := peek(p); c == '+' || c == '-' {p.i += 1}
	first := p.i
	value: i64
	digit_before := false
	for {
		c := peek(p)
		if c == '_' {
			if !digit_before || peek(p, 1) < '0' || peek(p, 1) > '9' {return 0, .Invalid_Document}
			digit_before = false
			p.i += 1
			continue
		}
		if c < '0' || c > '9' {break}
		if p.i > first && p.s[first] == '0' {return 0, .Invalid_Document}
		digit := i64(c - '0')
		if value > (max(i64) - digit) / 10 {return 0, .Invalid_Document}
		value = value * 10 + digit
		digit_before = true
		p.i += 1
	}
	if !digit_before {return 0, .Invalid_Document}
	switch peek(p) {
	case 0, ' ', '\t', '\r', '\n', ',', ']', '#':
	case:
		return 0, .Invalid_Document
	}
	return negative ? -value : value, .None
}

@(private)
array :: proc(p: ^Parser, depth: int) -> (out: ^Array, err: Error) {
	result, alloc_err := new(Array, p.allocator)
	if alloc_err != nil {return nil, .Memory}
	result.items.allocator = p.allocator
	defer if err != .None {destroy_value(result, p.allocator)}
	p.i += 1
	for {
		skip_blank(p) or_return
		if peek(p) == ']' {
			p.i += 1
			return result, .None
		}
		item := parse_value(p, depth + 1) or_return
		if _, append_err := append(&result.items, item); append_err != nil {
			destroy_value(item, p.allocator)
			return result, .Memory
		}
		skip_blank(p) or_return
		switch peek(p) {
		case ',':
			p.i += 1
		case ']':
		case:
			return result, .Invalid_Document
		}
	}
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (out: Value, err: Error) {
	if depth > MAX_DEPTH {return nil, .Invalid_Document}
	switch peek(p) {
	case '"', '\'':
		text := quoted(p) or_return
		return text, .None
	case '[':
		items := array(p, depth) or_return
		return items, .None
	case '+', '-', '0' ..= '9':
		number := integer(p) or_return
		return number, .None
	}
	if strings.has_prefix(p.s[p.i:], "true") {
		p.i += 4
		return true, .None
	}
	if strings.has_prefix(p.s[p.i:], "false") {
		p.i += 5
		return false, .None
	}
	return nil, .Invalid_Document
}

// Find or create the child table of one header segment.
@(private)
child :: proc(t: ^Table, key: string, a: runtime.Allocator) -> (out: ^Table, err: Error) {
	if i, found := find(t, key); found {
		existing, is_table := t.entries[i].value.(^Table)
		if !is_table {return nil, .Invalid_Document}
		return existing, .None
	}
	made := new_table(a) or_return
	insert(t, key, made, a) or_return
	return made, .None
}

@(private)
UNSANDBOXED_KEY :: "unsandboxed_releases"
@(private)
EGRESS_KEY :: "egress_releases"

// One [[plugin.exec.KIND_releases]] header appends a table to that array.
@(private)
table_array_header :: proc(p: ^Parser, root: ^Table) -> (out: ^Table, err: Error) {
	p.i += 2
	current := root
	for segment in ([]string{"plugin", "exec"}) {
		skip_space(p)
		key := parse_key(p) or_return
		matches := key == segment
		delete(key, p.allocator)
		skip_space(p)
		if !matches || peek(p) != '.' {return nil, .Invalid_Document}
		p.i += 1
		current = child(current, segment, p.allocator) or_return
	}
	skip_space(p)
	key := parse_key(p) or_return
	defer delete(key, p.allocator)
	skip_space(p)
	if (key != UNSANDBOXED_KEY && key != EGRESS_KEY) || peek(p) != ']' || peek(p, 1) != ']' {
		return nil, .Invalid_Document
	}
	p.i += 2
	list: ^Array
	if i, found := find(current, key); found {
		existing, is_array := current.entries[i].value.(^Array)
		if !is_array || !existing.tables {return nil, .Invalid_Document}
		list = existing
	} else {
		made, alloc_err := new(Array, p.allocator)
		if alloc_err != nil {return nil, .Memory}
		made.items.allocator = p.allocator
		made.tables = true
		insert(current, key, made, p.allocator) or_return
		list = made
	}
	item := new_table(p.allocator) or_return
	item.defined = true
	if _, append_err := append(&list.items, Value(item)); append_err != nil {
		destroy_table(item, p.allocator)
		return nil, .Memory
	}
	end_of_line(p) or_return
	return item, .None
}

// The last table of a table array, so a following header can extend it.
@(private)
last_of_array :: proc(t: ^Table, key: string) -> (out: ^Table, found: bool) {
	index := find(t, key) or_return
	list := t.entries[index].value.(^Array) or_return
	if !list.tables || len(list.items) == 0 {return nil, false}
	return list.items[len(list.items) - 1].(^Table)
}

@(private)
header :: proc(p: ^Parser, root: ^Table) -> (out: ^Table, err: Error) {
	if peek(p, 1) == '[' {return table_array_header(p, root)}
	p.i += 1
	current := root
	for depth := 0; ; depth += 1 {
		if depth >= MAX_DEPTH {return nil, .Invalid_Document}
		skip_space(p)
		key := parse_key(p) or_return
		next, in_array := last_of_array(current, key)
		child_err := Error.None
		if !in_array {next, child_err = child(current, key, p.allocator)}
		delete(key, p.allocator)
		if child_err != .None {return nil, child_err}
		current = next
		skip_space(p)
		if peek(p) != '.' {break}
		p.i += 1
	}
	if peek(p) != ']' || current.defined {return nil, .Invalid_Document}
	p.i += 1
	current.defined = true
	end_of_line(p) or_return
	return current, .None
}

@(private)
pair :: proc(p: ^Parser, table: ^Table) -> Error {
	key := parse_key(p) or_return
	defer delete(key, p.allocator)
	if _, found := find(table, key); found {return .Invalid_Document}
	skip_space(p)
	if peek(p) != '=' {return .Invalid_Document}
	p.i += 1
	skip_space(p)
	value := parse_value(p, 0) or_return
	insert(table, key, value, p.allocator) or_return
	return end_of_line(p)
}

@(private)
parse_document :: proc(text: string, a: runtime.Allocator) -> (out: ^Table, err: Error) {
	if !utf8.valid_string(text) {return nil, .Invalid_Document}
	root := new_table(a) or_return
	defer if err != .None {
		destroy_table(root, a)
		out = nil
	}
	p := Parser{text, 0, a}
	current := root
	for {
		skip_blank(&p) or_return
		if p.i >= len(p.s) {break}
		if peek(&p) == '[' {
			current = header(&p, root) or_return
		} else {
			pair(&p, current) or_return
		}
	}
	return root, .None
}

@(private)
write_string :: proc(out: ^[dynamic]u8, text: string) -> Error {
	put(out, '"') or_return
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"', '\\':
			put(out, '\\', c) or_return
		case '\b':
			put(out, '\\', 'b') or_return
		case '\t':
			put(out, '\\', 't') or_return
		case '\n':
			put(out, '\\', 'n') or_return
		case '\f':
			put(out, '\\', 'f') or_return
		case '\r':
			put(out, '\\', 'r') or_return
		case:
			if control(c) {
				digits := "0123456789ABCDEF"
				put(out, '\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]) or_return
			} else {
				put(out, c) or_return
			}
		}
	}
	return put(out, '"')
}

@(private)
write_text :: proc(out: ^[dynamic]u8, text: string) -> Error {
	return put(out, ..transmute([]u8)text)
}

@(private)
write_key :: proc(out: ^[dynamic]u8, key: string) -> Error {
	bare := len(key) > 0
	for i in 0 ..< len(key) {
		if !bare_byte(key[i]) {bare = false}
	}
	return bare ? write_text(out, key) : write_string(out, key)
}

@(private)
write_value :: proc(out: ^[dynamic]u8, value: Value) -> Error {
	switch x in value {
	case string:
		return write_string(out, x)
	case bool:
		return write_text(out, x ? "true" : "false")
	case i64:
		digits: [24]u8
		magnitude := x < 0 ? u64(-(x + 1)) + 1 : u64(x)
		at := len(digits)
		for {
			at -= 1
			digits[at] = u8('0' + magnitude % 10)
			magnitude /= 10
			if magnitude == 0 {break}
		}
		if x < 0 {put(out, '-') or_return}
		return put(out, ..digits[at:])
	case ^Array:
		put(out, '[') or_return
		for item, i in x.items {
			if i > 0 {write_text(out, ", ") or_return}
			write_value(out, item) or_return
		}
		return put(out, ']')
	case ^Table:
	}
	return .Invalid_Document
}

@(private)
table_list :: proc(v: Value) -> (^Array, bool) {
	list, is_array := v.(^Array)
	if !is_array || !list.tables || len(list.items) == 0 {return nil, false}
	return list, true
}

@(private)
write_header :: proc(out: ^[dynamic]u8, path: []string, opening, closing: string) -> Error {
	if len(out) > 0 {put(out, '\n') or_return}
	write_text(out, opening) or_return
	for key, i in path {
		if i > 0 {put(out, '.') or_return}
		write_key(out, key) or_return
	}
	write_text(out, closing) or_return
	return put(out, '\n')
}

// Sorted keys, values before subtables, like the historical serializer. named
// is true when the caller already wrote the header of this table.
@(private)
write_table :: proc(out: ^[dynamic]u8, t: ^Table, path: ^[dynamic]string, named := false) -> Error {
	slice.sort_by(t.entries[:], proc(a, b: Entry) -> bool {return a.key < b.key})
	values, tables := 0, 0
	for entry in t.entries {
		_, is_table := entry.value.(^Table)
		_, is_list := table_list(entry.value)
		if is_table || is_list {tables += 1} else {values += 1}
	}
	if !named && len(path) > 0 && (values > 0 || tables == 0) {
		write_header(out, path[:], "[", "]") or_return
	}
	for entry in t.entries {
		if _, is_table := entry.value.(^Table); is_table {continue}
		if _, is_list := table_list(entry.value); is_list {continue}
		write_key(out, entry.key) or_return
		write_text(out, " = ") or_return
		write_value(out, entry.value) or_return
		put(out, '\n') or_return
	}
	for entry in t.entries {
		sub, is_table := entry.value.(^Table)
		list, is_list := table_list(entry.value)
		if !is_table && !is_list {continue}
		if _, err := append(path, entry.key); err != nil {return .Memory}
		if is_table {
			write_table(out, sub, path) or_return
		} else {
			for item in list.items {
				element, element_is_table := item.(^Table)
				if !element_is_table {return .Invalid_Document}
				write_header(out, path[:], "[[", "]]") or_return
				write_table(out, element, path, true) or_return
			}
		}
		pop(path)
	}
	return .None
}

// The result is owned by the caller.
@(private)
render_document :: proc(root: ^Table, a: runtime.Allocator) -> (out: [dynamic]u8, err: Error) {
	buf, buf_err := make([dynamic]u8, 0, 256, a)
	if buf_err != nil {return nil, .Memory}
	path, path_err := make([dynamic]string, 0, MAX_DEPTH, a)
	if path_err != nil {
		delete(buf)
		return nil, .Memory
	}
	defer delete(path)
	if e := write_table(&buf, root, &path); e != .None {
		delete(buf)
		return nil, e
	}
	return buf, .None
}
