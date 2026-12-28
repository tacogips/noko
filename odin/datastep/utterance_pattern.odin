package datastep

import "core:unicode/utf8"

@(private)
Regex_Kind :: enum u8 {
	Empty, Rune, Class, Any, Start, End, Word, Not_Word, Concat, Alt, Repeat, Capture, Reference, Assert,
}

@(private)
Regex_Node :: struct {
	kind: Regex_Kind,
	left, right, lo, hi: int,
	char: rune,
	flag, behind: bool,
}

@(private)
Regex_Char_Kind :: enum u8 {Range, Digit, Word, Space, Punct, Control}
@(private)
Regex_Range :: struct {
	kind: Regex_Char_Kind,
	lo, hi: rune,
	negate: bool,
}

@(private)
Regex_Parser :: struct {
	w: ^Work,
	text: string,
	at, captures, depth: int,
	advanced: bool,
	nodes: [dynamic]Regex_Node,
	ranges: [dynamic]Regex_Range,
}

@(private)
regex_peek :: proc "contextless" (p: ^Regex_Parser) -> u8 {
	return p.text[p.at] if p.at < len(p.text) else 0
}

@(private)
regex_next :: proc "contextless" (p: ^Regex_Parser) -> rune {
	c, size := utf8.decode_rune_in_string(p.text[p.at:])
	p.at += size
	return c
}

@(private)
regex_node :: proc(p: ^Regex_Parser, node: Regex_Node) -> (int, Reason) {
	if r := tick(p.w); r != .None {return 0, r}
	i := len(p.nodes)
	if _, err := append(&p.nodes, node); err != nil {return 0, .Out_Of_Memory}
	return i, .None
}

@(private)
regex_int :: proc(p: ^Regex_Parser) -> (int, Reason) {
	start, n := p.at, 0
	for c := regex_peek(p); c >= '0' && c <= '9'; c = regex_peek(p) {
		if n > (1_000_000-int(c-'0'))/10 {return 0, .Limit}
		p.at += 1
		n = n*10+int(c-'0')
	}
	if start == p.at {return 0, .Config}
	return n, .None
}

@(private)
regex_hex_digit :: proc "contextless" (c: u8) -> int {
	switch c {
	case '0'..='9': return int(c-'0')
	case 'a'..='f': return 10+int(c-'a')
	case 'A'..='F': return 10+int(c-'A')
	}
	return -1
}

@(private)
regex_hex :: proc(p: ^Regex_Parser, width: int) -> (rune, Reason) {
	width := width
	n, count := 0, 0
	braced := regex_peek(p) == '{'
	if braced {p.at += 1; width = 6}
	for count < width {
		d := regex_hex_digit(regex_peek(p))
		if d < 0 {break}
		n = n*16+d
		count += 1
		p.at += 1
	}
	if braced {
		if count == 0 || regex_peek(p) != '}' {return 0, .Config}
		p.at += 1
	} else if count != width {
		return 0, .Config
	}
	if n > 0x10FFFF || n >= 0xD800 && n <= 0xDFFF {return 0, .Config}
	return rune(n), .None
}

@(private)
regex_escape_range :: proc(p: ^Regex_Parser, in_class: bool) -> (term: Regex_Range, r: Reason) {
	if p.at == len(p.text) {return {}, .Config}
	c := regex_next(p)
	switch c {
	case 'd','D': return {.Digit, 0, 0, c == 'D'}, .None
	case 's','S': return {.Space, 0, 0, c == 'S'}, .None
	case 'w','W': return {.Word, 0, 0, c == 'W'}, .None
	case 'p','P':
		if regex_peek(p) != '{' {return {}, .Config}
		p.at += 1
		start := p.at
		for p.at < len(p.text) && regex_peek(p) != '}' {p.at += 1}
		if regex_peek(p) != '}' {return {}, .Config}
		name := p.text[start:p.at]
		p.at += 1
		kind: Regex_Char_Kind
		switch name {
		case "P", "Punctuation": kind = .Punct
		case "Nd", "Decimal_Number": kind = .Digit
		case "White_Space", "Whitespace": kind = .Space
		case "Cc", "Control": kind = .Control
		case: return {}, .Config
		}
		return {kind, 0, 0, c == 'P'}, .None
	case 'a': c = '\a'
	case 'f': c = '\f'
	case 'n': c = '\n'
	case 'r': c = '\r'
	case 't': c = '\t'
	case 'v': c = '\v'
	case 'b':
		if !in_class {return {}, .Config}
		c = '\b'
	case 'x': c = regex_hex(p, 2) or_return
	case 'u': c = regex_hex(p, 4) or_return
	case 'U': c = regex_hex(p, 8) or_return
	case '.', '^', '$', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '\\', '-', '#', '&', '~', '/':
	case: return {}, .Config
	}
	return {.Range, c, c, false}, .None
}

@(private)
regex_range :: proc(p: ^Regex_Parser) -> (Regex_Range, Reason) {
	if p.at == len(p.text) {return {}, .Config}
	c := regex_next(p)
	if c == '\\' {return regex_escape_range(p, true)}
	if c == '[' {return {}, .Config}
	return {.Range, c, c, false}, .None
}

@(private)
regex_push_range :: proc(p: ^Regex_Parser, term: Regex_Range) -> Reason {
	if r := tick(p.w); r != .None {return r}
	if _, err := append(&p.ranges, term); err != nil {return .Out_Of_Memory}
	return .None
}

@(private)
regex_class :: proc(p: ^Regex_Parser) -> (node: int, r: Reason) {
	start := len(p.ranges)
	inverted := regex_peek(p) == '^'
	if inverted {p.at += 1}
	for p.at < len(p.text) {
		c := regex_peek(p)
		if c == ']' && len(p.ranges) != start {
			p.at += 1
			return regex_node(p, {kind = .Class, lo = start, hi = len(p.ranges), flag = inverted})
		}
		if p.at+1 < len(p.text) && ((c == '&' || c == '~' || c == '-') && p.text[p.at+1] == c) {
			return 0, .Config
		}
		term := regex_range(p) or_return
		if regex_peek(p) == '-' && p.at+1 < len(p.text) && p.text[p.at+1] != ']' {
			p.at += 1
			last := regex_range(p) or_return
			if term.kind != .Range || last.kind != .Range || term.lo > last.lo {return 0, .Config}
			term.hi = last.lo
		}
		regex_push_range(p, term) or_return
	}
	return 0, .Config
}

@(private)
regex_group :: proc(p: ^Regex_Parser) -> (node: int, r: Reason) {
	capture, checking, behind, negative := true, false, false, false
	if regex_peek(p) == '?' {
		p.at += 1
		capture = false
		if regex_peek(p) == '<' {behind = true; p.at += 1}
		c := regex_peek(p)
		switch c {
		case ':':
			if behind {return 0, .Config}
		case '=', '!':
			checking = true
			negative = c == '!'
			p.advanced = true
		case: return 0, .Config
		}
		p.at += 1
	}
	group := 0
	if capture {
		p.captures += 1
		group = p.captures
	}
	if p.depth >= 64 {return 0, .Limit}
	p.depth += 1
	child := regex_expression(p) or_return
	p.depth -= 1
	if regex_peek(p) != ')' {return 0, .Config}
	p.at += 1
	if capture {return regex_node(p, {kind = .Capture, left = child, lo = group})}
	if checking {return regex_node(p, {kind = .Assert, left = child, flag = negative, behind = behind})}
	return child, .None
}

@(private)
regex_atom :: proc(p: ^Regex_Parser) -> (node: int, r: Reason) {
	c := regex_next(p)
	switch c {
	case '(': return regex_group(p)
	case '[': return regex_class(p)
	case '.': return regex_node(p, {kind = .Any})
	case '^': return regex_node(p, {kind = .Start})
	case '$': return regex_node(p, {kind = .End})
	case '*','+','?','{','}',']': return 0, .Config
	case '\\':
		switch regex_peek(p) {
		case 'A','z','b','B':
			e := regex_peek(p)
			p.at += 1
			kind := Regex_Kind.Start
			switch e {
			case 'z': kind = .End
			case 'b': kind = .Word
			case 'B': kind = .Not_Word
			}
			return regex_node(p, {kind = kind})
		case '1'..='9':
			g := regex_int(p) or_return
			p.advanced = true
			return regex_node(p, {kind = .Reference, lo = g})
		}
		term := regex_escape_range(p, false) or_return
		if term.kind != .Range {
			lo := len(p.ranges)
			regex_push_range(p, term) or_return
			return regex_node(p, {kind = .Class, lo = lo, hi = lo+1})
		}
		c = term.lo
	}
	return regex_node(p, {kind = .Rune, char = c})
}

@(private)
regex_quantified :: proc(p: ^Regex_Parser) -> (node: int, r: Reason) {
	child := regex_atom(p) or_return
	lo, hi := 0, -1
	switch regex_peek(p) {
	case '*': p.at += 1
	case '+': p.at += 1; lo = 1
	case '?': p.at += 1; hi = 1
	case '{':
		p.at += 1
		lo = regex_int(p) or_return
		hi = lo
		if regex_peek(p) == ',' {
			p.at += 1
			hi = -1
			if regex_peek(p) != '}' {hi = regex_int(p) or_return}
		}
		if regex_peek(p) != '}' || hi >= 0 && hi < lo {return 0, .Config}
		p.at += 1
	case: return child, .None
	}
	lazy := regex_peek(p) == '?'
	if lazy {p.at += 1}
	return regex_node(p, {kind = .Repeat, left = child, lo = lo, hi = hi, flag = lazy})
}

// Bins combine equal-size subtrees, keeping parser-generated concatenation and
// alternation depth logarithmic even for a single large grapheme.
@(private)
regex_bin :: proc(p: ^Regex_Parser, bins: ^[15]int, count: int, child: int, kind: Regex_Kind) -> (r: Reason) {
	child := child
	i, bits := 0, count
	for bits&1 != 0 {
		child = regex_node(p, {kind = kind, left = bins[i], right = child}) or_return
		i += 1
		bits >>= 1
	}
	bins[i] = child
	return .None
}

@(private)
regex_unbin :: proc(p: ^Regex_Parser, bins: [15]int, count: int, kind: Regex_Kind) -> (node: int, r: Reason) {
	if count == 0 {return regex_node(p, {kind = .Empty})}
	node = -1
	for i in 0..<len(bins) {
		if count&(1<<uint(i)) == 0 {continue}
		if node < 0 {node = bins[i]; continue}
		node = regex_node(p, {kind = kind, left = bins[i], right = node}) or_return
	}
	return node, .None
}

@(private)
regex_sequence :: proc(p: ^Regex_Parser) -> (node: int, r: Reason) {
	bins: [15]int
	n := 0
	for p.at < len(p.text) && regex_peek(p) != ')' && regex_peek(p) != '|' {
		child := regex_quantified(p) or_return
		regex_bin(p, &bins, n, child, .Concat) or_return
		n += 1
	}
	return regex_unbin(p, bins, n, .Concat)
}

@(private)
regex_expression :: proc(p: ^Regex_Parser) -> (node: int, r: Reason) {
	bins: [15]int
	n := 0
	for {
		child := regex_sequence(p) or_return
		regex_bin(p, &bins, n, child, .Alt) or_return
		n += 1
		if regex_peek(p) != '|' {break}
		p.at += 1
	}
	return regex_unbin(p, bins, n, .Alt)
}
