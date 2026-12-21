package anydoc

@(private)
RTF_HEADER :: "{\\rtf1"

@(private)
RTF_MAX_WORD_LEN :: 32

@(private)
RTF_MAX_PARAM_DIGITS :: 10

// Plain-text extraction from one balanced `{\rtf1 ...}` group. Not a full RTF reader:
// formatting is ignored and listed destinations are suppressed. Depth is at most 128.
// Anything outside the contract in contract.md is Malformed, never guessed.

RTF_MAX_DEPTH :: 128

@(private)
Rtf_Group :: struct {
	skip: bool,
	uc:   u8,
}

@(private)
Rtf :: struct {
	in_:      []u8,
	i:        int,
	sink:     ^Sink,
	g:        [RTF_MAX_DEPTH + 1]Rtf_Group,
	depth:    int,
	closed:   bool,
	fallback: u8,
	high:     u16, // pending high surrogate, zero when none
	started:  bool, // leading whitespace trimmed
	mark:     int, // sink length after the last non-whitespace unit
}

@(private)
CP1252 := [32]rune {
	0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
	0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
	0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
	0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
}

@(private)
cp1252 :: proc(b: u8) -> (rune, bool) {
	if b >= 0x80 && b <= 0x9f {
		r := CP1252[b - 0x80]
		return r, r != 0
	}
	return rune(b), true
}

@(private)
rtf_convert :: proc(input: []u8, s: ^Sink) -> Failure {
	p := Rtf {
		in_  = input,
		sink = s,
	}
	p.g[0] = {
		uc = 1,
	}
	if len(input) <= len(RTF_HEADER) || !has_prefix(input, RTF_HEADER) {return .Malformed}
	if input[len(RTF_HEADER)] >= '0' && input[len(RTF_HEADER)] <= '9' {return .Malformed}
	for p.i < len(p.in_) {
		b := p.in_[p.i]
		p.i += 1
		if p.closed {
			if b == ' ' || b == '\t' || b == '\r' || b == '\n' {continue}
			return .Malformed
		}
		f := Failure.None
		switch b {
		case '{':
			f = rtf_open(&p)
		case '}':
			f = rtf_close(&p)
		case '\\':
			f = rtf_escape(&p)
		case '\r', '\n':
		case:
			f = rtf_byte(&p, b)
		}
		if f != .None {return f}
	}
	if p.depth != 0 || !p.closed || p.high != 0 || p.fallback != 0 {return .Malformed}
	if !s.omitted {s.len = p.mark}
	return .None
}

@(private)
rtf_open :: proc(p: ^Rtf) -> Failure {
	if p.high != 0 || p.depth >= RTF_MAX_DEPTH {return .Malformed}
	p.depth += 1
	p.g[p.depth] = p.g[p.depth - 1]
	return .None
}

@(private)
rtf_close :: proc(p: ^Rtf) -> Failure {
	if p.depth <= 0 || p.high != 0 || p.fallback != 0 {return .Malformed}
	p.depth -= 1
	if p.depth == 0 {p.closed = true}
	return .None
}

// One decoded character of document text (plain byte or hex escape). It satisfies a
// pending fallback skip first.
@(private)
rtf_char :: proc(p: ^Rtf, r: rune) -> Failure {
	if p.fallback > 0 {
		p.fallback -= 1
		return .None
	}
	if p.g[p.depth].skip {return .None}
	return rtf_emit(p, r)
}

@(private)
rtf_byte :: proc(p: ^Rtf, b: u8) -> Failure {
	if p.fallback > 0 {
		p.fallback -= 1
		return .None
	}
	if p.g[p.depth].skip {return .None}
	if b != '\t' && (b < 0x20 || b == 0x7f) {return .Malformed}
	r, ok := cp1252(b)
	if !ok {return .Malformed}
	return rtf_emit(p, r)
}

// Validate and publish one scalar, trimming outer whitespace like the native engine.
@(private)
rtf_emit :: proc(p: ^Rtf, r: rune) -> Failure {
	if p.high != 0 {return .Malformed}
	if r < 0x20 && r != '\t' && r != '\n' {return .Malformed}
	if r == 0x7f || (r >= 0x80 && r <= 0x9f) {return .Malformed}
	if r > 0x10FFFF || (r >= 0xD800 && r <= 0xDFFF) {return .Malformed}
	ws := r == ' ' || r == '\t' || r == '\n'
	if ws && !p.started {return .None}
	p.started = true
	sink_put_rune(p.sink, r, !ws)
	if !ws && !p.sink.full {p.mark = p.sink.len}
	return .None
}

@(private)
hex_val :: proc(c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9':
		return c - '0', true
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10, true
	case c >= 'A' && c <= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
rtf_escape :: proc(p: ^Rtf) -> Failure {
	if p.i >= len(p.in_) {return .Malformed}
	c := p.in_[p.i]
	p.i += 1
	switch {
	case c == '\\' || c == '{' || c == '}':
		return rtf_char(p, rune(c))
	case c == '\'':
		if p.i + 2 > len(p.in_) {return .Malformed}
		hi, ok1 := hex_val(p.in_[p.i])
		lo, ok2 := hex_val(p.in_[p.i + 1])
		if !ok1 || !ok2 {return .Malformed}
		p.i += 2
		r, ok := cp1252(hi << 4 | lo)
		if !ok {return .Malformed}
		return rtf_char(p, r)
	case c == '*':
		p.g[p.depth].skip = true
		return .None
	case c == '~':
		if p.g[p.depth].skip {return .None}
		return rtf_emit(p, 0xA0)
	case c == '_':
		if p.g[p.depth].skip {return .None}
		return rtf_emit(p, 0x2011)
	case c == '\r' || c == '\n':
		if c == '\r' && p.i < len(p.in_) && p.in_[p.i] == '\n' {p.i += 1}
		if p.g[p.depth].skip {return .None}
		return rtf_emit(p, '\n')
	case (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'):
		return rtf_word(p)
	}
	return .None // other control symbols carry no text
}

@(private)
rtf_word :: proc(p: ^Rtf) -> Failure {
	start := p.i - 1
	for p.i < len(p.in_) {
		c := p.in_[p.i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') {p.i += 1} else {break}
	}
	if p.i - start > RTF_MAX_WORD_LEN {return .Malformed}
	word := string(p.in_[start:p.i])
	// Optional signed parameter. A lone minus is not part of the word.
	has_num := false
	neg := false
	val: i64
	j := p.i
	if j < len(p.in_) && p.in_[j] == '-' && j + 1 < len(p.in_) && p.in_[j + 1] >= '0' && p.in_[j + 1] <= '9' {
		neg = true
		j += 1
	}
	digits := 0
	for j < len(p.in_) && p.in_[j] >= '0' && p.in_[j] <= '9' {
		if digits >= RTF_MAX_PARAM_DIGITS {return .Malformed}
		val = val * 10 + i64(p.in_[j] - '0')
		digits += 1
		j += 1
	}
	if digits > 0 {
		has_num = true
		if neg {val = -val}
		if val > i64(max(i32)) || val < i64(min(i32)) {return .Malformed}
		p.i = j
	}
	if p.i < len(p.in_) && p.in_[p.i] == ' ' {p.i += 1}

	switch word {
	case "bin", "mac", "pc", "pca":
		return .Malformed
	case "ansicpg":
		if !has_num || val != 1252 {return .Malformed}
		return .None
	case "fonttbl", "colortbl", "stylesheet", "info", "pict", "object":
		p.g[p.depth].skip = true
		return .None
	}
	if p.g[p.depth].skip {return .None}
	switch word {
	case "uc":
		if !has_num || val < 0 || val > i64(max(u8)) {return .Malformed}
		p.g[p.depth].uc = u8(val)
	case "u":
		if !has_num || val < i64(min(i16)) || val > i64(max(i16)) {return .Malformed}
		unit := u16(i16(val))
		switch {
		case unit >= 0xD800 && unit <= 0xDBFF:
			if p.high != 0 {return .Malformed}
			p.high = unit
		case unit >= 0xDC00 && unit <= 0xDFFF:
			if p.high == 0 {return .Malformed}
			r := rune(0x10000 + ((u32(p.high) - 0xD800) << 10) + (u32(unit) - 0xDC00))
			p.high = 0
			if f := rtf_emit(p, r); f != .None {return f}
		case:
			if f := rtf_emit(p, rune(unit)); f != .None {return f}
		}
		p.fallback = p.g[p.depth].uc
	case "par", "line":
		return rtf_emit(p, '\n')
	case "tab":
		return rtf_emit(p, '\t')
	case "emdash":
		return rtf_emit(p, 0x2014)
	case "endash":
		return rtf_emit(p, 0x2013)
	case "bullet":
		return rtf_emit(p, 0x2022)
	case "lquote":
		return rtf_emit(p, 0x2018)
	case "rquote":
		return rtf_emit(p, 0x2019)
	case "ldblquote":
		return rtf_emit(p, 0x201C)
	case "rdblquote":
		return rtf_emit(p, 0x201D)
	}
	return .None
}
