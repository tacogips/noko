package anydoc

// Append one extracted PDF page. `units` is UTF-16 as returned by the PDF backend and
// stays borrowed. Pairs are decoded strictly: an isolated surrogate is Malformed. CR and
// CRLF become LF, other controls are Malformed, trailing page whitespace is trimmed so
// pages join with exactly one LF. A page after the first starts with that LF.
pdf_append_page :: proc(s: ^Sink, units: []u16, first: bool) -> Failure {
	if !first {sink_put_string(s, "\n", false)}
	mark := s.len
	i := 0
	for i < len(units) {
		u := units[i]
		i += 1
		c: rune
		switch {
		case u >= 0xD800 && u <= 0xDBFF:
			if i >= len(units) || units[i] < 0xDC00 || units[i] > 0xDFFF {return .Malformed}
			c = rune(0x10000 + ((u32(u) - 0xD800) << 10) + (u32(units[i]) - 0xDC00))
			i += 1
		case u >= 0xDC00 && u <= 0xDFFF:
			return .Malformed
		case u == '\r':
			if i < len(units) && units[i] == '\n' {i += 1}
			c = '\n'
		case:
			c = rune(u)
		}
		if (c < 0x20 && c != '\t' && c != '\n') || c == 0x7f || (c >= 0x80 && c <= 0x9f) {return .Malformed}
		ws := c == ' ' || c == '\t' || c == '\n'
		sink_put_rune(s, c, !ws)
		if !ws && !s.full {mark = s.len}
	}
	if !s.omitted {s.len = mark}
	return .None
}
