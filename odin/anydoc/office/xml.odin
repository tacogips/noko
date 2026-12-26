// A forward-only XML scanner: no recursion, no allocation, no entity definitions.
package anydoc_office

import "core:unicode/utf8"

@(private)
Token_Kind :: enum u8 {
	End,
	Open,
	Close,
	Empty,
	Text,
	Cdata,
}

// All strings and slices borrow the scanned part.
@(private)
Token :: struct {
	kind:  Token_Kind,
	name:  string, // local name
	attrs: string,
	text:  []u8,
}

@(private)
Xml :: struct {
	data:  []u8,
	pos:   int,
	depth: int, // open elements after the last token
	checked: bool, // every character of this data was already validated
}

// Skips one BOM. False unless the whole part is UTF-8.
@(private)
xml_make :: proc(part: []u8) -> (x: Xml, ok: bool) {
	if !utf8.valid_string(string(part)) {return {}, false}
	x = Xml {
		data = part,
	}
	if starts(part, "\xef\xbb\xbf") {x.pos = 3}
	return x, true
}

// Index of `pattern` at or after `from`, or -1.
@(private)
find :: proc(data: []u8, from: int, pattern: string) -> int {
	for i := from; i + len(pattern) <= len(data); i += 1 {
		if string(data[i:i + len(pattern)]) == pattern {return i}
	}
	return -1
}

@(private)
is_space :: proc(c: u8) -> bool {return c == ' ' || c == '\t' || c == '\r' || c == '\n'}

@(private)
local_name :: proc(name: string) -> string {
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == ':' {return name[i + 1:]}
	}
	return name
}

// The next token. ok=false is Malformed.
@(private)
xml_next :: proc(x: ^Xml) -> (t: Token, ok: bool) {
	for {
		if x.pos >= len(x.data) {return Token{kind = .End}, x.depth == 0}
		start := x.pos
		if x.data[start] != '<' {
			end := start
			for end < len(x.data) && x.data[end] != '<' {end += 1}
			x.pos = end
			return Token{kind = .Text, text = x.data[start:end]}, true
		}
		rest := x.data[start:]
		if starts(rest, "<!--") {
			end := find(x.data, start + 4, "-->")
			if end < 0 {return {}, false}
			x.pos = end + 3
			continue
		}
		if starts(rest, "<![CDATA[") {
			end := find(x.data, start + 9, "]]>")
			if end < 0 {return {}, false}
			x.pos = end + 3
			return Token{kind = .Cdata, text = x.data[start + 9:end]}, true
		}
		if starts(rest, "<!") {return {}, false} // DOCTYPE and other declarations
		if starts(rest, "<?") {
			end := find(x.data, start + 2, "?>")
			if end < 0 {return {}, false}
			x.pos = end + 2
			continue
		}
		return xml_tag(x)
	}
}

@(private)
xml_tag :: proc(x: ^Xml) -> (t: Token, ok: bool) {
	quote: u8
	i := x.pos + 1
	for ; i < len(x.data); i += 1 {
		c := x.data[i]
		if c == '<' {return {}, false}
		if quote != 0 {
			if c == quote {quote = 0}
		} else if c == '"' || c == '\'' {
			quote = c
		} else if c == '>' {
			break
		}
	}
	if i >= len(x.data) {return {}, false}
	body := string(x.data[x.pos + 1:i])
	x.pos = i + 1
	kind := Token_Kind.Open
	if len(body) > 0 && body[0] == '/' {
		kind, body = .Close, body[1:]
	} else if len(body) > 0 && body[len(body) - 1] == '/' {
		kind, body = .Empty, body[:len(body) - 1]
	}
	end := 0
	for end < len(body) && !is_space(body[end]) {end += 1}
	name := local_name(body[:end])
	if len(name) == 0 {return {}, false}
	#partial switch kind {
	case .Open:
		x.depth += 1
	case .Close:
		if x.depth == 0 {return {}, false}
		x.depth -= 1
	}
	return Token{kind = kind, name = name, attrs = body[end:]}, true
}

// The raw value of the attribute with exactly this name. Not reference-decoded.
@(private)
attribute :: proc(attrs, name: string) -> (value: string, found: bool) {
	i := 0
	for {
		for i < len(attrs) && is_space(attrs[i]) {i += 1}
		start := i
		for i < len(attrs) && attrs[i] != '=' && !is_space(attrs[i]) {i += 1}
		key := attrs[start:i]
		for i < len(attrs) && is_space(attrs[i]) {i += 1}
		if len(key) == 0 || i >= len(attrs) || attrs[i] != '=' {return "", false}
		i += 1
		for i < len(attrs) && is_space(attrs[i]) {i += 1}
		if i >= len(attrs) || (attrs[i] != '"' && attrs[i] != '\'') {return "", false}
		quote := attrs[i]
		i += 1
		begin := i
		for i < len(attrs) && attrs[i] != quote {i += 1}
		if i >= len(attrs) {return "", false}
		if key == name {return attrs[begin:i], true}
		i += 1
	}
}

// The characters of one Text token (or of a CDATA section when `raw`).
@(private)
Chars :: struct {
	data: []u8,
	pos:  int,
	raw:  bool,
}

@(private)
chars_of :: proc(t: Token) -> Chars {return Chars{data = t.text, raw = t.kind == .Cdata}}

// The XML 1.0 character set.
@(private)
xml_char :: proc(r: rune) -> bool {
	return(
		r == '\t' ||
		r == '\n' ||
		r == '\r' ||
		(r >= 0x20 && r <= 0xd7ff) ||
		(r >= 0xe000 && r <= 0xfffd) ||
		(r >= 0x10000 && r <= 0x10ffff) \
	)
}

// One decoded character. ok=false is Malformed; end=true after the last one.
@(private)
chars_next :: proc(c: ^Chars) -> (r: rune, ok: bool, end: bool) {
	if c.pos >= len(c.data) {return 0, true, true}
	b := c.data[c.pos]
	if b == '\r' {
		// Line end normalization: CR LF and a lone CR are one LF.
		c.pos += 1
		if c.pos < len(c.data) && c.data[c.pos] == '\n' {c.pos += 1}
		return '\n', true, false
	}
	if b == '&' && !c.raw {
		r, ok = reference(c)
		return r, ok && xml_char(r), false
	}
	decoded, width := utf8.decode_rune(c.data[c.pos:])
	c.pos += max(width, 1)
	return decoded, xml_char(decoded), false
}

// `c.data[c.pos]` is '&'. Five names and numeric references are decoded once; any other
// ampersand stays as it is. A bad numeric reference is refused.
@(private)
reference :: proc(c: ^Chars) -> (r: rune, ok: bool) {
	rest := c.data[c.pos:]
	Named :: struct {
		text: string,
		r:    rune,
	}
	for n in ([?]Named{{"&lt;", '<'}, {"&gt;", '>'}, {"&quot;", '"'}, {"&apos;", '\''}, {"&amp;", '&'}}) {
		if starts(rest, n.text) {
			c.pos += len(n.text)
			return n.r, true
		}
	}
	if !starts(rest, "&#") {
		c.pos += 1
		return '&', true
	}
	i := 2
	base := u32(10)
	if i < len(rest) && rest[i] == 'x' {base, i = 16, i + 1}
	value: u32
	digits := 0
	for ; i < len(rest) && rest[i] != ';'; i += 1 {
		d: u32
		switch rest[i] {
		case '0' ..= '9':
			d = u32(rest[i] - '0')
		case 'a' ..= 'f':
			d = u32(rest[i] - 'a') + 10
		case 'A' ..= 'F':
			d = u32(rest[i] - 'A') + 10
		case:
			return 0, false
		}
		if d >= base {return 0, false}
		value = value * base + d // at most 0x10FFFF * 16 + 15 before the next check
		if value > 0x10ffff {return 0, false}
		digits += 1
	}
	if digits == 0 || i >= len(rest) {return 0, false}
	c.pos += i + 1
	return rune(value), true
}

// Text that is not printed still has to be XML characters.
@(private)
token_valid :: proc(t: Token) -> bool {
	c := chars_of(t)
	for {
		_, ok, end := chars_next(&c)
		if end {return true}
		if !ok {return false}
	}
}
