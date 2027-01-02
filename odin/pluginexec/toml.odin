// Bounded TOML subset for plugin manifests and the merged plugin config:
// tables, table arrays, inline tables, arrays, strings, booleans and integers.
// Anything else refuses. All values live in the caller's arena. A lost
// allocation refuses the whole document: a shorter one could drop a denial.
package pluginexec

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"

MAX_TOML_BYTES :: 1024 * 1024

@(private)
MAX_DEPTH :: 16

Value :: union {
	string,
	bool,
	i64,
	^List,
	^Table,
}

List :: struct {
	items:  [dynamic]Value,
	tables: bool,
}

Table :: struct {
	keys:    [dynamic]string,
	values:  [dynamic]Value,
	defined: bool,
}

@(private)
Reader :: struct {
	s:         string,
	i:         int,
	allocator: runtime.Allocator,
}

lookup :: proc(t: ^Table, key: string) -> (value: Value, found: bool) {
	if t == nil {return nil, false}
	for k, i in t.keys {
		if k == key {return t.values[i], true}
	}
	return nil, false
}

lookup_table :: proc(t: ^Table, key: string) -> (^Table, bool) {
	v, found := lookup(t, key)
	if !found {return nil, false}
	return v.(^Table)
}

lookup_string :: proc(t: ^Table, key: string) -> (string, bool) {
	v, found := lookup(t, key)
	if !found {return "", false}
	return v.(string)
}

@(private)
new_table :: proc(a: runtime.Allocator) -> ^Table {
	t, error := new(Table, a)
	if error != nil {return nil}
	t.keys.allocator = a
	t.values.allocator = a
	return t
}

@(private)
new_list :: proc(a: runtime.Allocator, tables: bool) -> ^List {
	l, error := new(List, a)
	if error != nil {return nil}
	l.items.allocator = a
	l.tables = tables
	return l
}

// Keys and values stay paired: the value goes first and a refused one adds no key.
@(private)
put_key :: proc(t: ^Table, key: string, value: Value) -> bool {
	if _, error := append(&t.values, value); error != nil {return false}
	_, error := append(&t.keys, key)
	return error == nil
}

@(private)
peek :: proc(r: ^Reader, offset := 0) -> u8 {
	at := r.i + offset
	return at < len(r.s) ? r.s[at] : 0
}

@(private)
skip_space :: proc(r: ^Reader) {
	for peek(r) == ' ' || peek(r) == '\t' {r.i += 1}
}

// Spaces, newlines and comments.
@(private)
skip_blank :: proc(r: ^Reader) {
	for r.i < len(r.s) {
		switch peek(r) {
		case ' ', '\t', '\r', '\n':
			r.i += 1
		case '#':
			for r.i < len(r.s) && peek(r) != '\n' {r.i += 1}
		case:
			return
		}
	}
}

@(private)
end_of_line :: proc(r: ^Reader) -> bool {
	skip_space(r)
	if peek(r) == '#' {
		for r.i < len(r.s) && peek(r) != '\n' {r.i += 1}
	}
	if r.i >= len(r.s) {return true}
	if peek(r) == '\r' {r.i += 1}
	if peek(r) != '\n' {return false}
	r.i += 1
	return true
}

@(private)
quoted :: proc(r: ^Reader) -> (out: string, ok: bool) {
	quote := peek(r)
	if quote != '"' && quote != '\'' {return}
	r.i += 1
	b, error := strings.builder_make(r.allocator)
	if error != nil {return}
	for r.i < len(r.s) {
		c := r.s[r.i]
		if c == quote {
			r.i += 1
			return strings.to_string(b), true
		}
		if (c < 0x20 && c != '\t') || c == 0x7f {return}
		if c == '\\' && quote == '"' {
			r.i += 1
			switch peek(r) {
			case '"':
				c = '"'
			case '\\':
				c = '\\'
			case 'n':
				c = '\n'
			case 't':
				c = '\t'
			case:
				return
			}
		}
		if strings.write_byte(&b, c) != 1 {return}
		r.i += 1
	}
	return
}

@(private)
bare_byte :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		return true
	}
	return false
}

@(private)
key_name :: proc(r: ^Reader) -> (string, bool) {
	if peek(r) == '"' || peek(r) == '\'' {return quoted(r)}
	start := r.i
	for bare_byte(peek(r)) {r.i += 1}
	return r.s[start:r.i], r.i > start
}

@(private)
toml_value :: proc(r: ^Reader, depth: int) -> (out: Value, ok: bool) {
	if depth > MAX_DEPTH {return}
	switch peek(r) {
	case '"', '\'':
		text := quoted(r) or_return
		return text, true
	case '[':
		r.i += 1
		list := new_list(r.allocator, false)
		if list == nil {return}
		for {
			skip_blank(r)
			if peek(r) == ']' {break}
			item := toml_value(r, depth + 1) or_return
			if _, error := append(&list.items, item); error != nil {return}
			skip_blank(r)
			if peek(r) == ',' {
				r.i += 1
			} else if peek(r) != ']' {
				return
			}
		}
		r.i += 1
		return list, true
	case '{':
		r.i += 1
		table := new_table(r.allocator)
		if table == nil {return}
		table.defined = true
		for {
			skip_space(r)
			if peek(r) == '}' {break}
			pair(r, table, depth + 1) or_return
			skip_space(r)
			if peek(r) == ',' {
				r.i += 1
			} else if peek(r) != '}' {
				return
			}
		}
		r.i += 1
		return table, true
	case '0' ..= '9':
		number: i64
		for peek(r) >= '0' && peek(r) <= '9' {
			digit := i64(peek(r) - '0')
			if number > (max(i64) - digit) / 10 {return}
			number = number * 10 + digit
			r.i += 1
		}
		return number, true
	}
	if strings.has_prefix(r.s[r.i:], "true") {
		r.i += 4
		return true, true
	}
	if strings.has_prefix(r.s[r.i:], "false") {
		r.i += 5
		return false, true
	}
	return
}

@(private)
pair :: proc(r: ^Reader, table: ^Table, depth: int) -> bool {
	key := key_name(r) or_return
	if _, found := lookup(table, key); found {return false}
	skip_space(r)
	if peek(r) != '=' {return false}
	r.i += 1
	skip_space(r)
	v := toml_value(r, depth) or_return
	return put_key(table, key, v)
}

// A [table] or [[table array]] header, walking into the last array element.
@(private)
header :: proc(r: ^Reader, root: ^Table) -> (out: ^Table, ok: bool) {
	r.i += 1
	array := peek(r) == '['
	if array {r.i += 1}
	current := root
	for depth := 0; ; depth += 1 {
		if depth >= MAX_DEPTH {return}
		skip_space(r)
		key := key_name(r) or_return
		skip_space(r)
		last := peek(r) != '.'
		existing, found := lookup(current, key)
		if last && array {
			list: ^List
			if found {
				list = existing.(^List) or_return
				if !list.tables {return}
			} else {
				list = new_list(r.allocator, true)
				if list == nil || !put_key(current, key, list) {return}
			}
			item := new_table(r.allocator)
			if item == nil {return}
			item.defined = true
			if _, error := append(&list.items, Value(item)); error != nil {return}
			current = item
		} else if found {
			switch x in existing {
			case ^Table:
				current = x
			case ^List:
				if !x.tables || len(x.items) == 0 {return}
				current = x.items[len(x.items) - 1].(^Table) or_return
			case string, bool, i64:
				return
			}
		} else {
			made := new_table(r.allocator)
			if made == nil || !put_key(current, key, made) {return}
			current = made
		}
		if last {break}
		r.i += 1
	}
	if !array {
		if current.defined {return}
		current.defined = true
	}
	if peek(r) != ']' {return}
	r.i += 1
	if array {
		if peek(r) != ']' {return}
		r.i += 1
	}
	end_of_line(r) or_return
	return current, true
}

// text is copied into the allocator, so the result does not borrow it.
parse_toml :: proc(text: string, allocator: runtime.Allocator) -> (root: ^Table, ok: bool) {
	if len(text) > MAX_TOML_BYTES || !utf8.valid_string(text) {return}
	owned, error := strings.clone(text, allocator)
	if error != nil || len(owned) != len(text) {return}
	r := Reader{owned, 0, allocator}
	root = new_table(allocator)
	if root == nil {return}
	current := root
	for {
		skip_blank(&r)
		if r.i >= len(r.s) {break}
		if peek(&r) == '[' {
			current = header(&r, root) or_return
		} else {
			pair(&r, current, 0) or_return
			end_of_line(&r) or_return
		}
	}
	return root, true
}
