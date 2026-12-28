package datastep

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

@(private)
Kind :: enum u8 {Null, False, True, Number, String, Array, Object}

// Values are immutable after construction and may be shared: templates, pick and
// map store pointers to existing values. size is the encoded length, so shared
// data still counts each time it appears. Only the nfd and canon caches change.
@(private)
Value :: struct {
	kind:    Kind,
	checked: bool, // no two keys of any object below are equal after NFD
	has_nfd: bool,
	height:  u16, // 0 for a scalar or an empty container
	size:    int, // encoded bytes, saturating at SIZE_CAP
	text:    string, // String: decoded bytes. Number: the source spelling.
	nfd:     string, // String: NFD of text when has_nfd
	items:   []^Value,
	members: []Member, // byte order of the keys, no duplicates
	canon:   []Member, // NFD keys in byte order; nil until needed
}

@(private)
Member :: struct {
	key:   string,
	value: ^Value,
}

@(private)
SIZE_CAP :: 1 << 50

@(private)
sat_add :: proc "contextless" (a, b: int) -> int {
	return SIZE_CAP if a >= SIZE_CAP-b else a+b
}

// Encoded length of one string with its quotes.
@(private)
quoted_size :: proc "contextless" (s: string) -> int {
	n := 2
	for i in 0 ..< len(s) {
		switch s[i] {
		case '"', '\\', '\b', '\t', '\n', '\f', '\r': n += 2
		case 0 ..= 7, 11, 14 ..= 31: n += 6
		case: n += 1
		}
	}
	return n
}

@(private)
new_value :: proc(w: ^Work, kind: Kind) -> (^Value, Reason) {
	if w.nodes >= w.limits.nodes {w.exhausted = true; return nil, .Limit}
	w.nodes += 1
	v, err := new(Value, w.a)
	if err != nil {return nil, .Out_Of_Memory}
	v.kind = kind
	return v, .None
}

@(private)
mk_null :: proc(w: ^Work) -> (^Value, Reason) {
	v, r := new_value(w, .Null)
	if r != .None {return nil, r}
	v.size = 4
	return v, .None
}

@(private)
mk_bool :: proc(w: ^Work, b: bool) -> (^Value, Reason) {
	v, r := new_value(w, .True if b else .False)
	if r != .None {return nil, r}
	v.size = 4 if b else 5
	return v, .None
}

// spelling must outlive the evaluation: a source slice or an arena string.
@(private)
mk_number :: proc(w: ^Work, spelling: string) -> (^Value, Reason) {
	v, r := new_value(w, .Number)
	if r != .None {return nil, r}
	v.text, v.size = spelling, len(spelling)
	return v, .None
}

@(private)
mk_int :: proc(w: ^Work, n: int) -> (^Value, Reason) {
	buf: [32]u8
	text, err := strings.clone(strconv.write_int(buf[:], i64(n), 10), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	return mk_number(w, text)
}

@(private)
mk_string :: proc(w: ^Work, s: string) -> (^Value, Reason) {
	v, r := new_value(w, .String)
	if r != .None {return nil, r}
	v.text, v.size = s, quoted_size(s)
	return v, .None
}

// Takes ownership of an arena slice.
@(private)
mk_array :: proc(w: ^Work, items: []^Value) -> (^Value, Reason) {
	v, r := new_value(w, .Array)
	if r != .None {return nil, r}
	v.items = items
	size := 2
	height := 0
	for item, i in items {
		size = sat_add(size, item.size + (1 if i != 0 else 0))
		height = max(height, int(item.height)+1)
	}
	v.size, v.height = size, u16(min(height, 1000))
	return v, .None
}

// Takes ownership of an arena slice already in byte order without duplicates.
@(private)
mk_object :: proc(w: ^Work, members: []Member) -> (^Value, Reason) {
	v, r := new_value(w, .Object)
	if r != .None {return nil, r}
	v.members = members
	size := 2
	height := 0
	for m, i in members {
		size = sat_add(size, sat_add(quoted_size(m.key)+1 + (1 if i != 0 else 0), m.value.size))
		height = max(height, int(m.value.height)+1)
	}
	v.size, v.height = size, u16(min(height, 1000))
	return v, .None
}

@(private)
member_less :: proc(a, b: Member) -> bool {
	return a.key < b.key
}

// Sorts by key bytes. False when two keys are equal.
@(private)
sort_members :: proc(members: []Member) -> bool {
	slice.sort_by(members, member_less)
	for i in 1 ..< len(members) {
		if members[i].key == members[i-1].key {return false}
	}
	return true
}

// An object from arbitrary ordered members with distinct keys.
@(private)
object_of :: proc(w: ^Work, members: []Member) -> (^Value, Reason) {
	copied, err := make([]Member, len(members), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(copied, members)
	if !sort_members(copied) {return nil, .Input}
	return mk_object(w, copied)
}

@(private)
find_member :: proc "contextless" (members: []Member, key: string) -> (^Value, bool) {
	low, high := 0, len(members)
	for low < high {
		mid := low + (high-low)/2
		switch {
		case members[mid].key == key: return members[mid].value, true
		case members[mid].key < key: low = mid+1
		case: high = mid
		}
	}
	return nil, false
}

@(private)
member :: proc "contextless" (v: ^Value, key: string) -> (^Value, bool) {
	if v.kind != .Object {return nil, false}
	return find_member(v.members, key)
}

// ---------------------------------------------------------------------------
// Writer. The sizes above and these bytes follow the same escape table.
// ---------------------------------------------------------------------------

@(private)
put_raw :: proc "contextless" (dst: []u8, n: ^int, s: string) {
	n^ += copy(dst[n^:], s)
}

@(private)
put_quoted :: proc "contextless" (dst: []u8, n: ^int, s: string) {
	HEX := "0123456789abcdef"
	put_raw(dst, n, `"`)
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 32 && c != '"' && c != '\\' {continue}
		put_raw(dst, n, s[start:i])
		start = i+1
		switch c {
		case '"':  put_raw(dst, n, `\"`)
		case '\\': put_raw(dst, n, `\\`)
		case '\b': put_raw(dst, n, `\b`)
		case '\t': put_raw(dst, n, `\t`)
		case '\n': put_raw(dst, n, `\n`)
		case '\f': put_raw(dst, n, `\f`)
		case '\r': put_raw(dst, n, `\r`)
		case:
			escape := [6]u8{'\\', 'u', '0', '0', HEX[c>>4], HEX[c&15]}
			put_raw(dst, n, string(escape[:]))
		}
	}
	put_raw(dst, n, s[start:])
	put_raw(dst, n, `"`)
}

// The caller has checked that v.size bytes fit after n.
@(private)
emit :: proc(v: ^Value, dst: []u8, n: ^int) {
	switch v.kind {
	case .Null:   put_raw(dst, n, "null")
	case .False:  put_raw(dst, n, "false")
	case .True:   put_raw(dst, n, "true")
	case .Number: put_raw(dst, n, v.text)
	case .String: put_quoted(dst, n, v.text)
	case .Array:
		put_raw(dst, n, "[")
		for item, i in v.items {
			if i != 0 {put_raw(dst, n, ",")}
			emit(item, dst, n)
		}
		put_raw(dst, n, "]")
	case .Object:
		put_raw(dst, n, "{")
		for m, i in v.members {
			if i != 0 {put_raw(dst, n, ",")}
			put_quoted(dst, n, m.key)
			put_raw(dst, n, ":")
			emit(m.value, dst, n)
		}
		put_raw(dst, n, "}")
	}
}

// ok is false when the encoding does not fit dst; dst is then unchanged.
@(private)
write_value :: proc(v: ^Value, dst: []u8) -> (int, bool) {
	if v.size > len(dst) {return 0, false}
	n := 0
	emit(v, dst, &n)
	return n, true
}

// The compact encoding as an arena string.
@(private)
encode :: proc(w: ^Work, v: ^Value) -> (string, Reason) {
	if v.size > w.limits.join_bytes {return "", .Limit}
	if r := tick_bytes(w, v.size); r != .None {return "", r}
	buf, err := make([]u8, v.size, w.a)
	if err != nil {return "", .Out_Of_Memory}
	n := 0
	emit(v, buf, &n)
	return string(buf[:n]), .None
}

// ---------------------------------------------------------------------------
// Strict parser: one value and white space, no duplicate keys, no lone surrogate.
// ---------------------------------------------------------------------------

@(private)
Parser :: struct {
	w:         ^Work,
	s:         string,
	i:         int,
	max_depth: int,
	items:     [dynamic]^Value, // scratch stack, arena
	members:   [dynamic]Member, // scratch stack, arena
}

// Strings and numbers may borrow text, which must outlive the evaluation.
// Returns .Input for any refused text.
@(private)
parse_json :: proc(w: ^Work, text: string, max_depth: int = MAX_PARSE_DEPTH) -> (^Value, Reason) {
	p := Parser{w = w, s = text, max_depth = max_depth}
	err1, err2: mem.Allocator_Error
	p.items, err1 = make([dynamic]^Value, 0, 32, w.a)
	p.members, err2 = make([dynamic]Member, 0, 32, w.a)
	if err1 != nil || err2 != nil {return nil, .Out_Of_Memory}
	v, r := parse_value(&p, 0)
	if r != .None {return nil, r}
	skip_space(&p)
	if p.i != len(p.s) {return nil, .Input}
	return v, .None
}

@(private)
skip_space :: proc "contextless" (p: ^Parser) {
	for p.i < len(p.s) {
		switch p.s[p.i] {
		case ' ', '\t', '\n', '\r': p.i += 1
		case: return
		}
	}
}

@(private)
peek :: proc "contextless" (p: ^Parser) -> u8 {
	return p.s[p.i] if p.i < len(p.s) else 0
}

@(private)
parse_value :: proc(p: ^Parser, depth: int) -> (^Value, Reason) {
	if r := tick(p.w); r != .None {return nil, r}
	skip_space(p)
	switch peek(p) {
	case '{': return parse_object(p, depth)
	case '[': return parse_array(p, depth)
	case '"':
		s, r := parse_string(p)
		if r != .None {return nil, r}
		return mk_string(p.w, s)
	case 't':
		if !literal(p, "true") {return nil, .Input}
		return mk_bool(p.w, true)
	case 'f':
		if !literal(p, "false") {return nil, .Input}
		return mk_bool(p.w, false)
	case 'n':
		if !literal(p, "null") {return nil, .Input}
		return mk_null(p.w)
	}
	start := p.i
	if !scan_number(p) {return nil, .Input}
	spelling := p.s[start:p.i]
	if _, ok := decimal_of(spelling); !ok {return nil, .Input}
	if r := tick_bytes(p.w, len(spelling)); r != .None {return nil, r}
	return mk_number(p.w, spelling)
}

@(private)
literal :: proc "contextless" (p: ^Parser, word: string) -> bool {
	if len(p.s)-p.i < len(word) || p.s[p.i:p.i+len(word)] != word {return false}
	p.i += len(word)
	return true
}

@(private)
digits :: proc "contextless" (p: ^Parser) -> bool {
	start := p.i
	for p.i < len(p.s) && p.s[p.i] >= '0' && p.s[p.i] <= '9' {p.i += 1}
	return p.i > start
}

@(private)
scan_number :: proc "contextless" (p: ^Parser) -> bool {
	if peek(p) == '-' {p.i += 1}
	if peek(p) == '0' {
		p.i += 1
	} else if !digits(p) {
		return false
	}
	if peek(p) == '.' {
		p.i += 1
		if !digits(p) {return false}
	}
	if peek(p) == 'e' || peek(p) == 'E' {
		p.i += 1
		if peek(p) == '+' || peek(p) == '-' {p.i += 1}
		if !digits(p) {return false}
	}
	return true
}

@(private)
hex4 :: proc "contextless" (p: ^Parser) -> (u32, bool) {
	if len(p.s)-p.i < 4 {return 0, false}
	v: u32
	for _ in 0 ..< 4 {
		c := p.s[p.i]
		switch c {
		case '0' ..= '9': v = v*16 + u32(c-'0')
		case 'a' ..= 'f': v = v*16 + u32(c-'a') + 10
		case 'A' ..= 'F': v = v*16 + u32(c-'A') + 10
		case: return 0, false
		}
		p.i += 1
	}
	return v, true
}

// Without an escape the result borrows the source.
@(private)
parse_string :: proc(p: ^Parser) -> (string, Reason) {
	p.i += 1
	start := p.i
	for p.i < len(p.s) && p.s[p.i] != '"' && p.s[p.i] != '\\' && p.s[p.i] >= 32 {p.i += 1}
	if p.i >= len(p.s) || p.s[p.i] < 32 {return "", .Input}
	if p.s[p.i] == '"' {
		out := p.s[start:p.i]
		p.i += 1
		if r := tick_bytes(p.w, len(out)); r != .None {return "", r}
		if !utf8.valid_string(out) {return "", .Input}
		return out, .None
	}
	buf, err := make([dynamic]u8, 0, p.i-start+32, p.w.a)
	if err != nil {return "", .Out_Of_Memory}
	run := start
	for {
		if p.i >= len(p.s) || p.s[p.i] < 32 {return "", .Input}
		c := p.s[p.i]
		if c != '"' && c != '\\' {
			p.i += 1
			continue
		}
		if !append_text(&buf, p.s[run:p.i]) {return "", .Out_Of_Memory}
		p.i += 1
		if c == '"' {break}
		if p.i >= len(p.s) {return "", .Input}
		e := p.s[p.i]
		p.i += 1
		ch: rune
		switch e {
		case '"', '\\', '/': ch = rune(e)
		case 'b': ch = '\b'
		case 'f': ch = '\f'
		case 'n': ch = '\n'
		case 'r': ch = '\r'
		case 't': ch = '\t'
		case 'u':
			x, ok := hex4(p)
			if !ok || x >= 0xDC00 && x <= 0xDFFF {return "", .Input}
			if x >= 0xD800 && x <= 0xDBFF {
				if !literal(p, `\u`) {return "", .Input}
				y, low := hex4(p)
				if !low || y < 0xDC00 || y > 0xDFFF {return "", .Input}
				x = 0x10000 + ((x-0xD800) << 10) + y-0xDC00
			}
			ch = rune(x)
		case: return "", .Input
		}
		bytes, width := utf8.encode_rune(ch)
		if !append_text(&buf, string(bytes[:width])) {return "", .Out_Of_Memory}
		run = p.i
	}
	out := string(buf[:])
	if r := tick_bytes(p.w, len(out)); r != .None {return "", r}
	if !utf8.valid_string(out) {return "", .Input}
	return out, .None
}

@(private)
append_text :: proc(buf: ^[dynamic]u8, s: string) -> bool {
	n, err := append(buf, s)
	return err == nil && n == len(s)
}

@(private)
parse_array :: proc(p: ^Parser, depth: int) -> (^Value, Reason) {
	if depth >= p.max_depth {return nil, .Input}
	p.i += 1
	base := len(p.items)
	skip_space(p)
	if peek(p) == ']' {
		p.i += 1
	} else {
		for {
			v, r := parse_value(p, depth+1)
			if r != .None {return nil, r}
			if _, err := append(&p.items, v); err != nil {return nil, .Out_Of_Memory}
			skip_space(p)
			c := peek(p)
			p.i += 1
			if c == ']' {break}
			if c != ',' {return nil, .Input}
		}
	}
	out, err := make([]^Value, len(p.items)-base, p.w.a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(out, p.items[base:])
	resize(&p.items, base)
	return mk_array(p.w, out)
}

@(private)
parse_object :: proc(p: ^Parser, depth: int) -> (^Value, Reason) {
	if depth >= p.max_depth {return nil, .Input}
	p.i += 1
	base := len(p.members)
	skip_space(p)
	if peek(p) == '}' {
		p.i += 1
	} else {
		for {
			skip_space(p)
			if peek(p) != '"' {return nil, .Input}
			key, kr := parse_string(p)
			if kr != .None {return nil, kr}
			skip_space(p)
			if peek(p) != ':' {return nil, .Input}
			p.i += 1
			v, r := parse_value(p, depth+1)
			if r != .None {return nil, r}
			if _, err := append(&p.members, Member{key, v}); err != nil {return nil, .Out_Of_Memory}
			skip_space(p)
			c := peek(p)
			p.i += 1
			if c == '}' {break}
			if c != ',' {return nil, .Input}
		}
	}
	out, err := make([]Member, len(p.members)-base, p.w.a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(out, p.members[base:])
	resize(&p.members, base)
	if r := tick(p.w, len(out)); r != .None {return nil, r}
	if !sort_members(out) {return nil, .Input}
	return mk_object(p.w, out)
}

@(private)
valid_utf8 :: proc "contextless" (s: string) -> bool {
	for i := 0; i < len(s); {
		if s[i] < 0x80 {i += 1; continue}
		r, width := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && width == 1 {return false}
		i += width
	}
	return true
}
