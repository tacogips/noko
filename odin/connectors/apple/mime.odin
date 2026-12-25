// The text of a message. The tree is walked once and only the chosen leaves are
// decoded. An attachment never becomes part of the body (A9).
package connector_apple

import "base:runtime"
import "core:encoding/base64"
import "core:mem"
import "core:strings"

@(private)
MAX_LEVELS :: 32
@(private)
MAX_PARTS :: 1000

@(private = "file")
NO_TEXT :: 3

@(private = "file")
Leaf :: struct {
	body:                   string, // borrowed from the message
	content_type, transfer: string, // allocated on the walk's allocator
}

@(private = "file")
Walk :: struct {
	allocator: mem.Allocator,
	leaves:    [dynamic]Leaf,
	parts:     int,
}

@(private = "file")
Headers :: struct {
	content_type, disposition, transfer: string,
}

// The header block ends at the first empty line; a part that starts with one
// has no headers.
@(private = "file")
split_part :: proc(s: string) -> (header, body: string) {
	if strings.has_prefix(s, "\r\n") {return "", s[2:]}
	if strings.has_prefix(s, "\n") {return "", s[1:]}
	for i in 0 ..< len(s) {
		if s[i] != '\r' && s[i] != '\n' {continue}
		if strings.has_prefix(s[i:], "\r\n\r\n") {return s[:i], s[i + 4:]}
		if strings.has_prefix(s[i:], "\n\n") {return s[:i], s[i + 2:]}
	}
	return s, ""
}

// Unfolds and keeps the three headers that are read; the last of repeats counts.
@(private = "file")
read_headers :: proc(block: string, allocator: mem.Allocator) -> (h: Headers, ok: bool) {
	pieces: [3][dynamic]string
	for &p in pieces {p.allocator = allocator}
	current := -1
	rest := block
	for len(rest) > 0 {
		at := strings.index_byte(rest, '\n')
		line := rest if at < 0 else rest[:at]
		rest = "" if at < 0 else rest[at + 1:]
		line = strings.trim_right(line, "\r")
		if len(line) > 0 && (line[0] == ' ' || line[0] == '\t') {
			if current >= 0 {
				if _, err := append(&pieces[current], strings.trim(line, " \t")); err != nil {return h, false}
			}
			continue
		}
		current = -1
		colon := strings.index_byte(line, ':')
		if colon < 0 {continue}
		name := strings.trim(line[:colon], " \t")
		switch {
		case strings.equal_fold(name, "content-type"): current = 0
		case strings.equal_fold(name, "content-disposition"): current = 1
		case strings.equal_fold(name, "content-transfer-encoding"): current = 2
		case: continue
		}
		clear(&pieces[current])
		if _, err := append(&pieces[current], strings.trim(line[colon + 1:], " \t")); err != nil {return h, false}
	}
	values: [3]string
	for p, i in pieces {
		if len(p) == 0 {continue}
		joined, err := strings.join(p[:], " ", allocator)
		if err != nil {return h, false}
		values[i] = joined
	}
	return {values[0], values[1], values[2]}, true
}

// The media type or disposition before the first ';', trimmed.
@(private = "file")
first_token :: proc(s: string) -> string {
	at := strings.index_byte(s, ';')
	return strings.trim(s if at < 0 else s[:at], " \t")
}

// The value of a parameter; ';' inside quotes does not end it.
@(private = "file")
parameter :: proc(value, name: string) -> (string, bool) {
	start, quoted, first := 0, false, true
	for i := 0; i <= len(value); i += 1 {
		if i < len(value) {
			c := value[i]
			if quoted && c == '\\' {
				i += 1
				continue
			}
			if c == '"' {quoted = !quoted}
			if c != ';' || quoted {continue}
		}
		segment := value[start:min(i, len(value))]
		start = i + 1
		if first {
			first = false
			continue
		}
		equals := strings.index_byte(segment, '=')
		if equals < 0 || !strings.equal_fold(strings.trim(segment[:equals], " \t"), name) {continue}
		v := strings.trim(segment[equals + 1:], " \t")
		if len(v) >= 2 && v[0] == '"' && v[len(v) - 1] == '"' {v = v[1:len(v) - 1]}
		return v, true
	}
	return "", false
}

// The line break before a boundary belongs to the boundary.
@(private = "file")
before_boundary :: proc(body: string, begin, at: int) -> string {
	end := at
	if end > begin && body[end - 1] == '\n' {
		end -= 1
		if end > begin && body[end - 1] == '\r' {end -= 1}
	}
	return body[begin:end]
}

// Appends the text leaves of one part and returns its rank: 0 plain, 1 HTML,
// 2 other text, NO_TEXT.
@(private = "file")
walk_part :: proc(w: ^Walk, source: string, level: int) -> (rank: int, st: Status) {
	w.parts += 1
	if level > MAX_LEVELS || w.parts > MAX_PARTS {return NO_TEXT, .Too_Large}
	block, body := split_part(source)
	headers, ok := read_headers(block, w.allocator)
	if !ok {return NO_TEXT, .Memory}
	when MUTANT != "attachment_in_body" {
		if strings.equal_fold(first_token(headers.disposition), "attachment") {return NO_TEXT, .Ok}
	}
	media := first_token(headers.content_type)
	if media == "" {media = "text/plain"}
	if has_prefix_fold(media, "multipart/") {
		boundary, has := parameter(headers.content_type, "boundary")
		if !has || boundary == "" {return NO_TEXT, .Ok}
		return walk_multipart(w, body, boundary, strings.equal_fold(media, "multipart/alternative"), level)
	}
	switch {
	case strings.equal_fold(media, "text/plain"): rank = 0
	case strings.equal_fold(media, "text/html"): rank = 1
	case has_prefix_fold(media, "text/"): rank = 2
	case: return NO_TEXT, .Ok
	}
	content_type := headers.content_type if headers.content_type != "" else "text/plain"
	if _, err := append(&w.leaves, Leaf{body, content_type, headers.transfer}); err != nil {return NO_TEXT, .Memory}
	return rank, .Ok
}

@(private = "file")
has_prefix_fold :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

// Walks one child. For an alternative only the leaves of the child with the
// lowest rank stay, moved down to mark; otherwise every child's leaves stay.
@(private = "file")
take_child :: proc(w: ^Walk, source: string, alternative: bool, level, mark: int, rank: ^int) -> Status {
	before := len(w.leaves)
	found, st := walk_part(w, source, level + 1)
	if st != .Ok {return st}
	if !alternative {
		rank^ = min(rank^, found)
		return .Ok
	}
	if found < rank^ {
		rank^ = found
		count := len(w.leaves) - before
		copy(w.leaves[mark:], w.leaves[before:])
		resize(&w.leaves, mark + count) // shrinks, never allocates
	} else {
		resize(&w.leaves, before)
	}
	return .Ok
}

@(private = "file")
walk_multipart :: proc(w: ^Walk, body, boundary: string, alternative: bool, level: int) -> (rank: int, st: Status) {
	rank = NO_TEXT
	mark := len(w.leaves)
	begin := -1
	at := 0
	closed := false
	for at < len(body) && !closed {
		newline := strings.index_byte(body[at:], '\n')
		next := len(body) if newline < 0 else at + newline + 1
		line := strings.trim_right(body[at:next], " \t\r\n")
		if len(line) >= 2 + len(boundary) && line[:2] == "--" && line[2:2 + len(boundary)] == boundary {
			tail := line[2 + len(boundary):]
			if tail == "" || tail == "--" {
				if begin >= 0 {
					status := take_child(w, before_boundary(body, begin, at), alternative, level, mark, &rank)
					if status != .Ok {return NO_TEXT, status}
				}
				closed = tail == "--"
				begin = next
			}
		}
		at = next
	}
	if !closed && begin >= 0 {
		status := take_child(w, body[begin:], alternative, level, mark, &rank)
		if status != .Ok {return NO_TEXT, status}
	}
	return rank, .Ok
}

// Base64 ignores white space and an invalid text stays as it is.
@(private = "file")
decode_base64 :: proc(body: string, allocator: mem.Allocator) -> ([]u8, bool) {
	clean, err := make([]u8, len(body), allocator)
	if err != nil {return nil, false}
	n := 0
	for c in transmute([]u8)body {
		switch c {
		case ' ', '\t', '\r', '\n', '\f':
		case:
			clean[n] = c
			n += 1
		}
	}
	out, decode_err := base64.decode(string(clean[:n]), base64.DEC_TABLE, allocator, {.Strict})
	if decode_err != nil {
		if _, failed := decode_err.(runtime.Allocator_Error); failed {return nil, false}
		return transmute([]u8)body, true
	}
	return out, true
}

@(private = "file")
hex_digit :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

// Removes soft line breaks and keeps a '=' that starts no valid escape.
@(private = "file")
decode_quoted_printable :: proc(body: string, allocator: mem.Allocator) -> ([]u8, bool) {
	out, err := make([]u8, len(body), allocator)
	if err != nil {return nil, false}
	n := 0
	for i := 0; i < len(body); {
		c := body[i]
		if c == '=' {
			if i + 1 < len(body) && body[i + 1] == '\n' {
				i += 2
				continue
			}
			if i + 2 < len(body) {
				if body[i + 1] == '\r' && body[i + 2] == '\n' {
					i += 3
					continue
				}
				high, low := hex_digit(body[i + 1]), hex_digit(body[i + 2])
				if high >= 0 && low >= 0 {
					out[n] = u8(high << 4 | low)
					n += 1
					i += 3
					continue
				}
			}
		}
		out[n] = c
		n += 1
		i += 1
	}
	return out[:n], true
}

// A leaf with identity encoding and a byte above 0x7f is already Unicode,
// because Mail returned it as text. It is declared UTF-8: its own charset would
// decode it twice, and no charset would let an HTML meta element choose one.
@(private = "file")
decode_leaf :: proc(leaf: Leaf, decode: Decode, allocator: mem.Allocator) -> (string, Status) {
	data: []u8
	content_type := leaf.content_type
	ok := true
	switch {
	case strings.equal_fold(leaf.transfer, "base64"):
		data, ok = decode_base64(leaf.body, allocator)
	case strings.equal_fold(leaf.transfer, "quoted-printable"):
		data, ok = decode_quoted_printable(leaf.body, allocator)
	case:
		data = transmute([]u8)leaf.body
		for c in data {
			if c >= 0x80 {
				joined, err := strings.concatenate({first_token(content_type), "; charset=utf-8"}, allocator)
				if err != nil {return "", .Memory}
				content_type = joined
				break
			}
		}
	}
	if !ok {return "", .Memory}
	text, decoded := decode(data, content_type, allocator)
	if !decoded {return "", .Native}
	return text, .Ok
}

// The text of a message, or "" when it has none. Everything is allocated with
// allocator, which the caller releases as a whole.
@(private)
mail_body :: proc(source: string, decode: Decode, allocator: mem.Allocator) -> (string, Status) {
	if len(source) > MAX_CONTENT {return "", .Too_Large}
	w := Walk{allocator = allocator}
	w.leaves.allocator = allocator
	_, st := walk_part(&w, source, 1)
	if st != .Ok {return "", st}
	texts, err := make([]string, len(w.leaves), allocator)
	if err != nil {return "", .Memory}
	total := 0
	for leaf, i in w.leaves {
		text, status := decode_leaf(leaf, decode, allocator)
		if status != .Ok {return "", status}
		texts[i] = text
		total += len(text) + (1 if i > 0 else 0)
		if total > MAX_CONTENT {return "", .Too_Large}
	}
	body, join_err := strings.join(texts, "\n", allocator)
	if join_err != nil {return "", .Memory}
	return body, .Ok
}
