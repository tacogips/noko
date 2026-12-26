// Strict TOML reader over a section preserving tree. Comments and layout are
// not kept. Integers, floats and date-times keep their validated spelling so
// an edit never changes an unrelated value.
package configtoml

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 128

Integer :: struct {
	number: i64,
	raw:    string,
}

Float :: struct {
	raw: string,
}

Datetime :: struct {
	raw: string,
}

Value :: union {
	string,
	Integer,
	Float,
	bool,
	Datetime,
	^Array,
	^Table,
}

Entry :: struct {
	key:     string,
	value:   Value,
	removed: bool,
}

Table_Origin :: enum u8 {
	Implicit, // super table of a header
	Header,
	Dotted,
	Inline, // closed once written
}

Table :: struct {
	entries: [dynamic]Entry,
	lookup:  map[string]int,
	origin:  Table_Origin,
}

Array :: struct {
	items:        [dynamic]Value,
	table_array: bool,
}

// nil when the table cannot be allocated.
table_new :: proc(origin: Table_Origin, allocator: mem.Allocator) -> ^Table {
	t, err := new(Table, allocator)
	if err != nil || t == nil {return nil}
	// Neither allocates before the first entry, which table_put checks.
	t.entries = make([dynamic]Entry, allocator)
	t.lookup = make(map[string]int, allocator = allocator)
	t.origin = origin
	return t
}

table_get :: proc(t: ^Table, key: string) -> (Value, bool) {
	i, ok := t.lookup[key]
	if !ok {return nil, false}
	return t.entries[i].value, true
}

// False when the entry cannot be stored. The index never names an entry that
// does not exist, and a refused put leaves the table unchanged.
table_put :: proc(t: ^Table, key: string, value: Value) -> bool {
	if i, ok := t.lookup[key]; ok {
		t.entries[i].value = value
		return true
	}
	added, err := append(&t.entries, Entry{key = key, value = value})
	if err != nil || added != 1 {return false}
	t.lookup[key] = len(t.entries) - 1
	// A refused map growth is silent, so it is looked up again.
	if _, stored := t.lookup[key]; !stored {
		pop(&t.entries)
		return false
	}
	return true
}

table_remove :: proc(t: ^Table, key: string) {
	if i, ok := t.lookup[key]; ok {
		t.entries[i].removed = true
		delete_key(&t.lookup, key)
	}
}

table_count :: proc(t: ^Table) -> int {
	return len(t.lookup)
}

@(private)
Parser :: struct {
	src:       string,
	pos:       int,
	depth:     int,
	allocator: mem.Allocator,
}

@(private)
peek :: proc(p: ^Parser, ahead := 0) -> u8 {
	return p.pos + ahead < len(p.src) ? p.src[p.pos + ahead] : 0
}

@(private)
at_end :: proc(p: ^Parser) -> bool {
	return p.pos >= len(p.src)
}

@(private)
eat :: proc(p: ^Parser, c: u8) -> bool {
	if !at_end(p) && p.src[p.pos] == c {
		p.pos += 1
		return true
	}
	return false
}

@(private)
skip_blank :: proc(p: ^Parser) {
	for peek(p) == ' ' || peek(p) == '\t' {p.pos += 1}
}

@(private)
newline :: proc(p: ^Parser) -> bool {
	if peek(p) == '\n' {
		p.pos += 1
		return true
	}
	if peek(p) == '\r' && peek(p, 1) == '\n' {
		p.pos += 2
		return true
	}
	return false
}

@(private)
skip_comment :: proc(p: ^Parser) -> bool {
	if peek(p) != '#' {return true}
	for !at_end(p) {
		c := p.src[p.pos]
		if c == '\n' || (c == '\r' && peek(p, 1) == '\n') {break}
		if (c < 0x20 && c != '\t') || c == 0x7f {return false}
		p.pos += 1
	}
	return true
}

// Blank space, comments and newlines, as allowed inside arrays.
@(private)
skip_filler :: proc(p: ^Parser) -> bool {
	for {
		skip_blank(p)
		skip_comment(p) or_return
		if !newline(p) {return true}
	}
}

@(private)
end_line :: proc(p: ^Parser) -> bool {
	skip_blank(p)
	skip_comment(p) or_return
	return at_end(p) || newline(p)
}

@(private)
is_bare_key_byte :: proc(c: u8) -> bool {
	return is_alnum(c) || c == '_' || c == '-'
}

// One decoded byte. False when it cannot be kept.
@(private)
emit :: proc(b: ^strings.Builder, c: u8, loc := #caller_location) -> bool {
	n, err := strings.write_byte(b, c, loc)
	return err == nil && n == 1
}

@(private)
read_escape :: proc(p: ^Parser, b: ^strings.Builder) -> bool {
	c := peek(p)
	p.pos += 1
	switch c {
	case 'b': return emit(b, 0x08)
	case 't': return emit(b, '\t')
	case 'n': return emit(b, '\n')
	case 'f': return emit(b, 0x0c)
	case 'r': return emit(b, '\r')
	case '"': return emit(b, '"')
	case '\\': return emit(b, '\\')
	case 'u', 'U':
		width := c == 'u' ? 4 : 8
		if p.pos + width > len(p.src) {return false}
		code: u64
		for i in 0 ..< width {
			h := p.src[p.pos + i]
			if !is_hex(h) {return false}
			code = code << 4 | u64(is_digit(h) ? h - '0' : (h | 0x20) - 'a' + 10)
		}
		p.pos += width
		if code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff) {return false}
		encoded, n := utf8.encode_rune(rune(code))
		written, err := strings.write_bytes(b, encoded[:n])
		return err == nil && written == n
	}
	return false
}

// Basic (quote == '"') or literal (quote == '\'') string at p.pos.
@(private)
read_string :: proc(p: ^Parser, allow_multiline: bool) -> (out: string, ok: bool) {
	quote := peek(p)
	multi := peek(p, 1) == quote && peek(p, 2) == quote
	if multi && !allow_multiline {return "", false}
	p.pos += multi ? 3 : 1
	if multi {newline(p)}
	b := strings.builder_make(p.allocator)
	for !at_end(p) {
		c := p.src[p.pos]
		if c == quote {
			if !multi {
				p.pos += 1
				return strings.to_string(b), true
			}
			run := 0
			for peek(p, run) == quote {run += 1}
			if run >= 3 {
				// Up to two quotes may sit against the closing delimiter.
				if run > 5 {return "", false}
				for _ in 0 ..< run - 3 {emit(&b, quote) or_return}
				p.pos += run
				return strings.to_string(b), true
			}
			for _ in 0 ..< run {emit(&b, quote) or_return}
			p.pos += run
			continue
		}
		if newline(p) {
			if !multi {return "", false}
			emit(&b, '\n') or_return
			continue
		}
		if (c < 0x20 && c != '\t') || c == 0x7f {return "", false}
		p.pos += 1
		if c != '\\' || quote == '\'' {
			emit(&b, c) or_return
			continue
		}
		if multi {
			mark := p.pos
			skip_blank(p)
			if newline(p) {
				for {
					skip_blank(p)
					if !newline(p) {break}
				}
				continue
			}
			p.pos = mark
		}
		read_escape(p, &b) or_return
	}
	return "", false
}

@(private)
read_key_part :: proc(p: ^Parser) -> (string, bool) {
	if peek(p) == '"' || peek(p) == '\'' {return read_string(p, false)}
	start := p.pos
	for !at_end(p) && is_bare_key_byte(p.src[p.pos]) {p.pos += 1}
	if p.pos == start {return "", false}
	return p.src[start:p.pos], true
}

@(private)
read_key :: proc(p: ^Parser) -> (parts: [dynamic]string, ok: bool) {
	parts = make([dynamic]string, p.allocator)
	for {
		skip_blank(p)
		part := read_key_part(p) or_return
		added, err := append(&parts, part)
		if err != nil || added != 1 {return parts, false}
		if len(parts) > MAX_DEPTH {return parts, false}
		skip_blank(p)
		if !eat(p, '.') {return parts, true}
	}
}

@(private)
digits_at :: proc(s: string, at, n: int) -> (value: int, ok: bool) {
	if at + n > len(s) {return 0, false}
	for i in at ..< at + n {
		if !is_digit(s[i]) {return 0, false}
		value = value * 10 + int(s[i] - '0')
	}
	return value, true
}

@(private)
valid_date :: proc(s: string) -> bool {
	if len(s) != 10 || s[4] != '-' || s[7] != '-' {return false}
	year := digits_at(s, 0, 4) or_return
	month := digits_at(s, 5, 2) or_return
	day := digits_at(s, 8, 2) or_return
	if month < 1 || month > 12 || day < 1 {return false}
	lengths := [12]int{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	leap := year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
	return day <= lengths[month - 1] + (month == 2 && leap ? 1 : 0)
}

// HH:MM:SS with an optional fraction. Returns the unread rest.
@(private)
read_time :: proc(s: string) -> (rest: string, ok: bool) {
	if len(s) < 8 || s[2] != ':' || s[5] != ':' {return s, false}
	hour := digits_at(s, 0, 2) or_return
	minute := digits_at(s, 3, 2) or_return
	second := digits_at(s, 6, 2) or_return
	if hour > 23 || minute > 59 || second > 60 {return s, false}
	i := 8
	if i < len(s) && s[i] == '.' {
		i += 1
		start := i
		for i < len(s) && is_digit(s[i]) {i += 1}
		if i == start {return s, false}
	}
	return s[i:], true
}

@(private)
valid_datetime :: proc(s: string) -> bool {
	if len(s) >= 3 && s[2] == ':' {
		rest, ok := read_time(s)
		return ok && rest == ""
	}
	if len(s) < 10 || !valid_date(s[:10]) {return false}
	if len(s) == 10 {return true}
	if s[10] != 'T' && s[10] != 't' && s[10] != ' ' {return false}
	rest := read_time(s[11:]) or_return
	if rest == "" || rest == "Z" || rest == "z" {return true}
	if len(rest) != 6 || (rest[0] != '+' && rest[0] != '-') || rest[3] != ':' {return false}
	hour := digits_at(rest, 1, 2) or_return
	minute := digits_at(rest, 4, 2) or_return
	return hour <= 23 && minute <= 59
}

// Digit run with single underscores between digits. Returns the end index.
@(private)
digit_run :: proc(s: string, at, base: int) -> (end: int, ok: bool) {
	i, last := at, false
	for i < len(s) {
		c := s[i]
		fits := false
		switch base {
		case 2: fits = c == '0' || c == '1'
		case 8: fits = c >= '0' && c <= '7'
		case 10: fits = is_digit(c)
		case 16: fits = is_hex(c)
		}
		if fits {
			last = true
		} else if c == '_' && last {
			last = false
		} else {
			break
		}
		i += 1
	}
	return i, last
}

@(private)
parse_number :: proc(token: string) -> (v: Value, ok: bool) {
	s := token
	signed := len(s) > 0 && (s[0] == '+' || s[0] == '-')
	body := signed ? s[1:] : s
	if body == "inf" || body == "nan" {return Float{token}, true}
	if len(body) == 0 {return nil, false}
	if len(body) > 2 && body[0] == '0' && (body[1] == 'x' || body[1] == 'o' || body[1] == 'b') {
		if signed {return nil, false}
		base := body[1] == 'x' ? 16 : body[1] == 'o' ? 8 : 2
		end, digits_ok := digit_run(body, 2, base)
		if !digits_ok || end != len(body) {return nil, false}
		value: u64
		// The prefix is two bytes: the token is unsigned here.
		for c in transmute([]u8)token[2:] {
			if c == '_' {continue}
			digit := u64(is_digit(c) ? c - '0' : (c | 0x20) - 'a' + 10)
			if value > (u64(max(i64)) - digit) / u64(base) {return nil, false}
			value = value * u64(base) + digit
		}
		return Integer{i64(value), token}, true
	}
	whole, whole_ok := digit_run(body, 0, 10)
	if !whole_ok || (body[0] == '0' && whole > 1) {return nil, false}
	i := whole
	is_float := false
	if i < len(body) && body[i] == '.' {
		i = digit_run(body, i + 1, 10) or_return
		is_float = true
	}
	if i < len(body) && (body[i] == 'e' || body[i] == 'E') {
		i += 1
		if i < len(body) && (body[i] == '+' || body[i] == '-') {i += 1}
		i = digit_run(body, i, 10) or_return
		is_float = true
	}
	if i != len(body) {return nil, false}
	if is_float {return Float{token}, true}
	// Accumulate negatively so the smallest integer is representable.
	total: i64
	for c in transmute([]u8)token {
		if !is_digit(c) {continue}
		digit := i64(c - '0')
		if total < (min(i64) + digit) / 10 {return nil, false}
		total = total * 10 - digit
	}
	if s[0] != '-' {
		if total == min(i64) {return nil, false}
		total = -total
	}
	return Integer{total, token}, true
}

@(private)
is_token_byte :: proc(c: u8) -> bool {
	return is_alnum(c) || c == '+' || c == '-' || c == '_' || c == '.' || c == ':'
}

@(private)
read_scalar :: proc(p: ^Parser) -> (Value, bool) {
	start := p.pos
	for !at_end(p) && is_token_byte(p.src[p.pos]) {p.pos += 1}
	// A date and a time may be separated by one space.
	if p.pos - start == 10 && valid_date(p.src[start:p.pos]) && peek(p) == ' ' && is_digit(peek(p, 1)) && is_digit(peek(p, 2)) && peek(p, 3) == ':' {
		p.pos += 1
		for !at_end(p) && is_token_byte(p.src[p.pos]) {p.pos += 1}
	}
	token := p.src[start:p.pos]
	switch {
	case token == "true": return true, true
	case token == "false": return false, true
	case (len(token) >= 10 && token[4] == '-') || (len(token) >= 8 && token[2] == ':'):
		if !valid_datetime(token) {return nil, false}
		return Datetime{token}, true
	}
	return parse_number(token)
}

@(private)
read_value :: proc(p: ^Parser) -> (v: Value, ok: bool) {
	p.depth += 1
	defer p.depth -= 1
	if p.depth > MAX_DEPTH {return nil, false}
	switch peek(p) {
	case '"', '\'':
		s := read_string(p, true) or_return
		return s, true
	case '[':
		p.pos += 1
		a := array_new(p.allocator)
		if a == nil {return nil, false}
		for {
			skip_filler(p) or_return
			if eat(p, ']') {return a, true}
			item := read_value(p) or_return
			added, err := append(&a.items, item)
			if err != nil || added != 1 {return nil, false}
			skip_filler(p) or_return
			if eat(p, ']') {return a, true}
			if !eat(p, ',') {return nil, false}
		}
	case '{':
		p.pos += 1
		t := table_new(.Dotted, p.allocator)
		if t == nil {return nil, false}
		skip_blank(p)
		if !eat(p, '}') {
			for {
				read_assignment(p, t) or_return
				skip_blank(p)
				if eat(p, '}') {break}
				if !eat(p, ',') {return nil, false}
			}
		}
		close_inline(t)
		return t, true
	}
	return read_scalar(p)
}

// nil when the array cannot be allocated.
@(private)
array_new :: proc(allocator: mem.Allocator) -> ^Array {
	a, err := new(Array, allocator)
	if err != nil || a == nil {return nil}
	a.items = make([dynamic]Value, allocator)
	return a
}

// A new table stored at key in parent, or nil.
@(private)
child_table :: proc(parent: ^Table, key: string, origin: Table_Origin, allocator: mem.Allocator) -> ^Table {
	child := table_new(origin, allocator)
	if child == nil || !table_put(parent, key, child) {return nil}
	return child
}

@(private)
close_inline :: proc(t: ^Table) {
	t.origin = .Inline
	for e in t.entries {
		if child, is_table := e.value.(^Table); is_table {close_inline(child)}
	}
}

// key = value, where a dotted key creates tables below the current one.
@(private)
read_assignment :: proc(p: ^Parser, current: ^Table) -> bool {
	parts := read_key(p) or_return
	if !eat(p, '=') {return false}
	skip_blank(p)
	target := current
	for part in parts[:len(parts) - 1] {
		existing, found := table_get(target, part)
		if !found {
			target = child_table(target, part, .Dotted, p.allocator)
			if target == nil {return false}
			continue
		}
		child, is_table := existing.(^Table)
		if !is_table || child.origin == .Header || child.origin == .Inline {return false}
		child.origin = .Dotted
		target = child
	}
	key := parts[len(parts) - 1]
	if _, found := table_get(target, key); found {return false}
	value := read_value(p) or_return
	return table_put(target, key, value)
}

// Resolve a [header] or [[header]] to the table that receives its keys.
@(private)
read_header :: proc(p: ^Parser, root: ^Table) -> (out: ^Table, ok: bool) {
	p.pos += 1
	appending := eat(p, '[')
	parts := read_key(p) or_return
	if !eat(p, ']') || (appending && !eat(p, ']')) {return nil, false}
	target := root
	for part in parts[:len(parts) - 1] {
		existing, found := table_get(target, part)
		if !found {
			target = child_table(target, part, .Implicit, p.allocator)
			if target == nil {return nil, false}
			continue
		}
		#partial switch child in existing {
		case ^Table:
			if child.origin == .Inline {return nil, false}
			target = child
		case ^Array:
			if !child.table_array || len(child.items) == 0 {return nil, false}
			target = child.items[len(child.items) - 1].(^Table)
		case:
			return nil, false
		}
	}
	key := parts[len(parts) - 1]
	existing, found := table_get(target, key)
	if appending {
		a: ^Array
		if !found {
			a = array_new(p.allocator)
			if a == nil {return nil, false}
			a.table_array = true
		} else {
			previous, is_array := existing.(^Array)
			if !is_array || !previous.table_array {return nil, false}
			a = previous
		}
		child := table_new(.Header, p.allocator)
		if child == nil {return nil, false}
		added, err := append(&a.items, Value(child))
		if err != nil || added != 1 {return nil, false}
		// The array is stored only once it holds a table.
		if !found && !table_put(target, key, a) {return nil, false}
		return child, true
	}
	if !found {
		child := child_table(target, key, .Header, p.allocator)
		return child, child != nil
	}
	child, is_table := existing.(^Table)
	if !is_table || child.origin != .Implicit {return nil, false}
	child.origin = .Header
	return child, true
}

// src must already be valid UTF-8. Duplicate keys and redefinitions fail, and
// so does any allocation: an accepted document is complete.
parse_toml :: proc(src: string, allocator: mem.Allocator) -> (root: ^Table, ok: bool) {
	p := Parser{src = src, allocator = allocator}
	if strings.has_prefix(src, "\ufeff") {p.pos = 3}
	root = table_new(.Header, allocator)
	if root == nil {return nil, false}
	current := root
	for {
		skip_filler(&p) or_return
		if at_end(&p) {return root, true}
		if peek(&p) == '[' {
			current = read_header(&p, root) or_return
		} else {
			read_assignment(&p, current) or_return
		}
		end_line(&p) or_return
	}
}
