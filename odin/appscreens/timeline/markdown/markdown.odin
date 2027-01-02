// A bounded, allocation-free scan of one redacted UTF-8 line at a time.
package timeline_markdown

Block :: enum u8 {
	Plain,
	Heading,
	List,
	Quote,
	Code,
}

Style :: struct {
	block:          Block,
	indent:         u8,
	marker:         [10]u8, // ordered marker, first row only
	marker_n:       u8,
	bullet:         bool,
	marker_columns: u8, // gutter stays on wrapped continuations
}

Fence :: struct {
	mark:  u8,
	count: int,
}

@(private)
space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t'
}

@(private)
digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// Recognizes only simple, nonempty labels and destinations. Nested and
// escaped delimiters keep the entire candidate literal. The cursor never
// revisits a candidate, including one that runs off the end of the line.
@(private)
label_at :: proc(s: string, open: int) -> (next: int, label: string, ok: bool) {
	i, depth := open + 1, 1
	simple := true
	for i < len(s) {
		c := s[i]
		i += 1
		switch c {
		case '\\':
			simple = false
			if i < len(s) {i += 1}
		case '[':
			simple = false
			depth += 1
		case ']':
			depth -= 1
		}
		if depth == 0 {break}
	}
	if depth != 0 || i == len(s) || s[i] != '(' {return i, "", false}
	label = s[open + 1:i - 1]
	start := i + 1
	i, depth = start, 1
	for i < len(s) {
		c := s[i]
		i += 1
		switch c {
		case '(':
			simple = false
			depth += 1
		case ')':
			depth -= 1
		case '\\':
			simple = false
			if i < len(s) {i += 1}
		case 0 ..= 0x20, 0x7f, '<', '>':
			simple = false
		}
		if depth == 0 {return i, label, simple && label != "" && i - 1 > start}
	}
	return i, "", false
}

@(private)
inline :: proc(s: string, dst: []u8) -> int {
	start, i, n := 0, 0, 0
	for i < len(s) {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		// Backtick spans are unsupported. Leave everything between matching
		// runs literal, or the remainder of the line if there is no end.
		if s[i] == '`' {
			start_tick := i
			for i < len(s) && s[i] == '`' {i += 1}
			ticks := i - start_tick
			for i < len(s) {
				if s[i] != '`' {
					i += 1
					continue
				}
				start_tick = i
				for i < len(s) && s[i] == '`' {i += 1}
				if i - start_tick == ticks {break}
			}
			continue
		}
		open := i
		if s[i] == '!' && i + 1 < len(s) && s[i + 1] == '[' {open += 1}
		if s[open] != '[' {
			i += 1
			continue
		}
		next, label, ok := label_at(s, open)
		if ok {
			n += copy(dst[n:], s[start:i])
			n += copy(dst[n:], label)
			start = next
		}
		i = next
	}
	return n + copy(dst[n:], s[start:])
}

// Scans a validated UTF-8 segment without its line ending. dst must be
// disjoint from line and at least len(line) bytes. The text borrows dst,
// style is a value, and emit is false for a recognized fence delimiter.
// On insufficient space the fence is unchanged and no row is emitted.
scan :: proc(fence: ^Fence, line: string, dst: []u8) -> (text: string, style: Style, emit: bool) {
	if len(dst) < len(line) {return "", {}, false}
	indent := 0
	for indent < len(line) && line[indent] == ' ' {indent += 1}
	if indent <= 3 && indent < len(line) {
		mark := line[indent]
		if mark == '`' || mark == '~' {
			end := indent
			for end < len(line) && line[end] == mark {end += 1}
			count := end - indent
			if fence.count > 0 {
				if mark == fence.mark && count >= fence.count {
					tail := end
					for tail < len(line) && space(line[tail]) {tail += 1}
					if tail == len(line) {
						fence^ = {}
						return "", {}, false
					}
				}
			} else if count >= 3 {
				valid := true
				if mark == '`' {
					for c in transmute([]u8)line[end:] {
						if c == mark {
							valid = false
							break
						}
					}
				}
				if valid {
					fence^ = {mark, count}
					return "", {}, false
				}
			}
		}
	}
	if fence.count > 0 {
		n := copy(dst, line)
		return string(dst[:n]), {block = .Code}, true
	}

	body := line
	shape: Style
	if indent < len(line) {
		end := indent
		switch line[indent] {
		case '#':
			for end < len(line) && line[end] == '#' {end += 1}
			if indent <= 3 && end - indent <= 6 && end < len(line) && space(line[end]) {
				shape.block, body = .Heading, line[end + 1:]
			}
		case '>':
			end += 1
			if end == len(line) || space(line[end]) {
				shape.block, body = .Quote, line[min(end + 1, len(line)):]
			}
		case '-', '+', '*':
			end += 1
			if end < len(line) && space(line[end]) {
				shape, body = {block = .List, indent = u8(min(indent, 8)), bullet = true}, line[end + 1:]
			}
		case '0' ..= '9':
			for end < len(line) && digit(line[end]) {end += 1}
			if end - indent <= 9 && end + 1 < len(line) &&
			   (line[end] == '.' || line[end] == ')') && space(line[end + 1]) {
				shape = {block = .List, indent = u8(min(indent, 8))}
				shape.marker_n = u8(copy(shape.marker[:], line[indent:end + 1]))
				shape.marker_columns = shape.marker_n
				body = line[end + 2:]
			}
		}
	}
	n := inline(body, dst)
	return string(dst[:n]), shape, true
}
