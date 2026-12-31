// A forward: the original is either attached as it is, or its plain text is
// quoted below the new text. The original is untrusted data. Pure: everything
// lives in the allocator that is passed in, which should be an arena, and the
// results may borrow from raw.
package connector_gmailwrite

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_PART_DEPTH :: 16
@(private)
MAX_PARTS :: 200
@(private)
MAX_BOUNDARY :: 70

// Splits at the first empty line. A part without headers starts with one.
@(private)
split_head :: proc(part: string) -> (head, body: string, ok: bool) {
	if strings.has_prefix(part, "\r\n") {return "", part[2:], true}
	if strings.has_prefix(part, "\n") {return "", part[1:], true}
	if at := strings.index(part, "\r\n\r\n"); at >= 0 {return part[:at], part[at + 4:], true}
	if at := strings.index(part, "\n\n"); at >= 0 {return part[:at], part[at + 2:], true}
	return "", "", false
}

// The next line of text without its line end.
@(private)
next_line :: proc(text: ^string) -> (line: string, ok: bool) {
	s := text^
	if len(s) == 0 {return "", false}
	at := strings.index_byte(s, '\n')
	if at < 0 {
		text^ = ""
		return strings.trim_suffix(s, "\r"), true
	}
	text^ = s[at + 1:]
	return strings.trim_suffix(s[:at], "\r"), true
}

// The first header of that name, unfolded with one space, without outer white
// space. "" when absent. false when memory ran out.
@(private)
header_value :: proc(head, name: string, a: mem.Allocator) -> (string, bool) {
	rest := head
	for line in next_line(&rest) {
		if len(line) <= len(name) || line[len(name)] != ':' || !strings.equal_fold(line[:len(name)], name) {continue}
		// Two passes: the length of the unfolded value, then its bytes.
		first := strings.trim(line[len(name) + 1:], " \t")
		size := len(first)
		after := rest
		for more in next_line(&after) {
			if len(more) == 0 || (more[0] != ' ' && more[0] != '\t') {break}
			size += 1 + len(strings.trim(more, " \t"))
		}
		buf, err := make([]u8, size, a)
		if err != nil {return "", false}
		n := copy(buf, first)
		after = rest
		for more in next_line(&after) {
			if len(more) == 0 || (more[0] != ' ' && more[0] != '\t') {break}
			n += copy(buf[n:], " ")
			n += copy(buf[n:], strings.trim(more, " \t"))
		}
		return strings.trim(string(buf), " \t"), true
	}
	return "", true
}

// A parameter of a header value such as `text/plain; charset="utf-8"`. A ";"
// inside quotes does not end a parameter.
@(private)
param :: proc(value, name: string) -> (string, bool) {
	start, quoted := 0, false
	seen_first := false
	for i := 0; i <= len(value); i += 1 {
		if i < len(value) {
			if value[i] == '"' {quoted = !quoted}
			if value[i] != ';' || quoted {continue}
		}
		piece := strings.trim(value[start:i], " \t")
		start = i + 1
		if !seen_first {
			seen_first = true
			continue
		}
		at := strings.index_byte(piece, '=')
		if at < 0 || !strings.equal_fold(strings.trim(piece[:at], " \t"), name) {continue}
		return trim_quotes(strings.trim(piece[at + 1:], " \t")), true
	}
	return "", false
}

@(private)
hex_value :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
decode_quoted_printable :: proc(s: string, a: mem.Allocator, memory: ^bool = nil) -> (data: []u8, ok: bool) {
	// The output is never longer than the input.
	out, err := make([]u8, len(s), a)
	if err != nil {
		if memory != nil {memory^ = true}
		return nil, false
	}
	n := 0
	i := 0
	for i < len(s) {
		c := s[i]
		if c != '=' {
			out[n] = c
			n += 1
			i += 1
			continue
		}
		// A soft break: "=", optional white space, the line end.
		j := i + 1
		for j < len(s) && (s[j] == ' ' || s[j] == '\t') {j += 1}
		if j < len(s) && s[j] == '\n' {
			i = j + 1
			continue
		}
		if j + 1 < len(s) && s[j] == '\r' && s[j + 1] == '\n' {
			i = j + 2
			continue
		}
		if i + 2 >= len(s) {return nil, false}
		high, hok := hex_value(s[i + 1])
		low, lok := hex_value(s[i + 2])
		if !hok || !lok {return nil, false}
		out[n] = high << 4 | low
		n += 1
		i += 3
	}
	return out[:n], true
}

// The decoded text of a part that is not multipart, when it may be quoted.
// memory is set when the answer is unknown for lack of it, which is not the
// same as a part that may not be quoted.
@(private)
leaf_text :: proc(head, kind, content_type, body: string, a: mem.Allocator, memory: ^bool) -> (string, bool) {
	if kind != "" && !strings.equal_fold(kind, "text/plain") {return "", false}
	encoding, eok := header_value(head, "Content-Transfer-Encoding", a)
	if !eok {
		memory^ = true
		return "", false
	}
	if charset, has := param(content_type, "charset"); has {
		if !strings.equal_fold(charset, "utf-8") && !strings.equal_fold(charset, "us-ascii") {return "", false}
	}
	text := body
	switch {
	case encoding == "" || strings.equal_fold(encoding, "7bit") || strings.equal_fold(encoding, "8bit") || strings.equal_fold(encoding, "binary"):
	case strings.equal_fold(encoding, "base64"):
		bytes, ok := decode_base64(body, true, a, memory)
		if !ok {return "", false}
		text = string(bytes)
	case strings.equal_fold(encoding, "quoted-printable"):
		bytes, ok := decode_quoted_printable(body, a, memory)
		if !ok {return "", false}
		text = string(bytes)
	case:
		return "", false
	}
	if !utf8.valid_string(text) {return "", false}
	return text, true
}

// 0: not a delimiter, 1: a delimiter, 2: the closing one.
@(private)
delimiter_of :: proc(line, boundary: string) -> int {
	if len(line) < 2 + len(boundary) || line[0] != '-' || line[1] != '-' || line[2:2 + len(boundary)] != boundary {return 0}
	rest := line[2 + len(boundary):]
	kind := 1
	if strings.has_prefix(rest, "--") {
		rest = rest[2:]
		kind = 2
	}
	for c in transmute([]u8)rest {
		if c != ' ' && c != '\t' {return 0}
	}
	return kind
}

// Depth first, the first part that may be quoted. Once memory is set nothing
// later is looked at: a part that could not be read must not be passed over for
// the next one.
@(private)
find_text :: proc(part: string, depth: int, parts: ^int, a: mem.Allocator, memory: ^bool) -> (string, bool) {
	parts^ += 1
	if depth > MAX_PART_DEPTH || parts^ > MAX_PARTS {return "", false}
	head, body, ok := split_head(part)
	if !ok {return "", false}
	disposition, dok := header_value(head, "Content-Disposition", a)
	if !dok {
		memory^ = true
		return "", false
	}
	if len(disposition) >= 10 && strings.equal_fold(disposition[:10], "attachment") {return "", false}
	content_type, tok := header_value(head, "Content-Type", a)
	if !tok {
		memory^ = true
		return "", false
	}
	kind := content_type
	if at := strings.index_byte(kind, ';'); at >= 0 {kind = kind[:at]}
	kind = strings.trim(kind, " \t")
	if len(kind) < 10 || !strings.equal_fold(kind[:10], "multipart/") {
		return leaf_text(head, kind, content_type, body, a, memory)
	}
	boundary, has := param(content_type, "boundary")
	if !has || len(boundary) < 1 || len(boundary) > MAX_BOUNDARY {return "", false}
	open := -1
	at := 0
	for at < len(body) {
		end := strings.index_byte(body[at:], '\n')
		next := end < 0 ? len(body) : at + end + 1
		line := strings.trim_suffix(strings.trim_suffix(body[at:next], "\n"), "\r")
		mark := delimiter_of(line, boundary)
		if mark != 0 {
			if open >= 0 {
				// The line end before a delimiter belongs to the delimiter.
				stop := at
				if stop > open && body[stop - 1] == '\n' {stop -= 1}
				if stop > open && body[stop - 1] == '\r' {stop -= 1}
				if text, found := find_text(body[open:stop], depth + 1, parts, a, memory); found {return text, true}
				if memory^ {return "", false}
			}
			if mark == 2 {return "", false}
			open = next
		}
		at = next
	}
	// No closing delimiter: what is left is the last part.
	if open >= 0 && open < len(body) {return find_text(body[open:], depth + 1, parts, a, memory)}
	return "", false
}

// An encoded word has at most 75 bytes (RFC 2047). Longer ones of careless
// writers are read up to here, which also bounds the search for the end.
@(private)
MAX_WORD :: 512

// One "=?charset?X?text?=" at the start of s, for UTF-8 and US-ASCII. The
// decoded bytes are in scratch until the next call; a word is longer than what
// it holds, so they fit. decodes, when set, counts the words that were decoded.
@(private)
encoded_word :: proc(value: string, scratch: ^[MAX_WORD]u8, decodes: ^int = nil) -> (decoded: string, length: int, ok: bool) {
	s := value[:min(len(value), MAX_WORD)]
	if !strings.has_prefix(s, "=?") {return "", 0, false}
	first := strings.index_byte(s[2:], '?')
	if first < 0 {return "", 0, false}
	charset := s[2:2 + first]
	at := 2 + first + 1
	if at + 2 > len(s) || s[at + 1] != '?' {return "", 0, false}
	encoding := s[at]
	at += 2
	end := strings.index(s[at:], "?=")
	if end < 0 {return "", 0, false}
	text := s[at:at + end]
	length = at + end + 2
	ascii := strings.equal_fold(charset, "us-ascii")
	if !ascii && !strings.equal_fold(charset, "utf-8") {return "", 0, false}
	if strings.index_byte(text, ' ') >= 0 {return "", 0, false}
	switch encoding {
	case 'B', 'b':
		size, good := base64_size(text, false)
		if !good || !base64_fill(text, scratch[:size]) {return "", 0, false}
		decoded = string(scratch[:size])
	case 'Q', 'q':
		n := 0
		for i := 0; i < len(text); i += 1 {
			switch text[i] {
			case '_':
				scratch[n] = ' '
			case '=':
				if i + 2 >= len(text) {return "", 0, false}
				high, hok := hex_value(text[i + 1])
				low, lok := hex_value(text[i + 2])
				if !hok || !lok {return "", 0, false}
				scratch[n] = high << 4 | low
				i += 2
			case:
				scratch[n] = text[i]
			}
			n += 1
		}
		decoded = string(scratch[:n])
	case:
		return "", 0, false
	}
	if !utf8.valid_string(decoded) || (ascii && !is_ascii(decoded)) {return "", 0, false}
	if decodes != nil {decodes^ += 1}
	return decoded, length, true
}

// Decodes the encoded words of a header value. White space between two decoded
// words is dropped. A word that cannot be decoded stays as it is. Each word is
// decoded once and the result is the only allocation from a.
@(private)
decode_words :: proc(s: string, a: mem.Allocator, decodes: ^int = nil) -> (string, bool) {
	// A decoded word is never longer than the word.
	out, err := make([]u8, len(s), a)
	if err != nil {return "", false}
	scratch: [MAX_WORD]u8
	defer mem.zero_explicit(&scratch, len(scratch))
	n := 0
	i := 0
	after_word := false
	for i < len(s) {
		// After a word, white space is kept only when no word follows it.
		j := i
		if after_word {
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {j += 1}
		}
		decoded, length, ok := encoded_word(s[j:], &scratch, decodes)
		if ok {
			n += copy(out[n:], decoded)
			i = j + length
			after_word = true
			continue
		}
		// The white space and the byte that starts no word.
		stop := min(j + 1, len(s))
		n += copy(out[n:], s[i:stop])
		i = stop
		after_word = false
	}
	return string(out[:n]), true
}

// Bytes that are not UTF-8 become U+FFFD, so that the text stays what it says
// it is.
@(private)
utf8_of :: proc(s: string, a: mem.Allocator) -> (string, bool) {
	if utf8.valid_string(s) {return s, true}
	out, err := make([]u8, 3 * len(s), a)
	if err != nil {return "", false}
	n := 0
	for r in s {
		bytes, size := utf8.encode_rune(r)
		copy(out[n:], bytes[:size])
		n += size
	}
	return string(out[:n]), true
}

@(private)
put_quoted :: proc(w: ^Writer, text, from, date, subject, original: string) {
	put(w, text)
	put(w, "\n\n---------- Forwarded message ----------\nFrom: ")
	put(w, from)
	put(w, "\nDate: ")
	put(w, date)
	put(w, "\nSubject: ")
	put(w, subject)
	put(w, "\n\n")
	rest := original
	for line in next_line(&rest) {
		put(w, "> ")
		put(w, line)
		put(w, "\n")
	}
}

// Memory for what forward_apply only passes through: header values, decoded
// parts and words. Nothing is freed until scrub_destroy, which zeroes every
// block before it goes back. A resize keeps the previous block for wiping.
@(private)
Scrub :: struct {
	backing: mem.Allocator,
	blocks:  [dynamic][]u8, // owned, each from backing
}

// lifetime: of s, which the caller keeps until scrub_destroy.
@(private)
scrub_allocator :: proc(s: ^Scrub) -> mem.Allocator {
	s.blocks.allocator = s.backing
	procedure :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		s := (^Scrub)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			if size == 0 {return nil, nil}
			block, made := mem.alloc_bytes(size, alignment, s.backing, loc)
			if made != nil {return nil, made}
			if _, err := append(&s.blocks, block); err != nil {
				delete(block, s.backing)
				return nil, .Out_Of_Memory
			}
			if old_memory != nil && old_size > 0 {
				memcpy_size := min(old_size, size)
				copy(block[:memcpy_size], (cast([^]u8)old_memory)[:memcpy_size])
			}
			return block, nil
		case .Free:
			return nil, nil
		}
		return nil, .Mode_Not_Implemented
	}
	return {procedure = procedure, data = s}
}

@(private)
scrub_destroy :: proc(s: ^Scrub) {
	for block in s.blocks {
		mem.zero_explicit(raw_data(block), len(block))
		delete(block, s.backing)
	}
	delete(s.blocks)
	s^ = {}
}

// Sets the subject of a forward and adds the original to the mail. a holds what
// the mail keeps, work what is only needed on the way (a when it is not given).
// The mail changes only on success.
forward_apply :: proc(m: ^Mail, raw: []u8, as_attachment: bool, a: mem.Allocator, work := mem.Allocator{}) -> Trouble {
	passing := work if work.procedure != nil else a
	head, _, split := split_head(string(raw))
	if !split {return {.Original_Raw, ""}}
	values: [3]string
	for name, i in ([3]string{"From", "Date", "Subject"}) {
		value, ok := header_value(head, name, passing)
		if !ok {return out_of_memory()}
		values[i] = value
	}
	// The subject keeps its encoded words; a reader of the new mail decodes them.
	full, sok := prefixed_subject("Fwd: ", values[2], passing)
	if !sok {return out_of_memory()}
	if as_attachment {
		parts, err := make([]Attachment, len(m.attachments) + 1, a)
		if err != nil {return out_of_memory()}
		subject, serr := strings.clone(full, a)
		if serr != nil {return out_of_memory()}
		copy(parts, m.attachments)
		parts[len(m.attachments)] = {"forwarded.eml", "message/rfc822", raw}
		m.attachments = parts
		m.subject = subject
		return {}
	}
	parts := 0
	memory := false
	original, found := find_text(string(raw), 0, &parts, passing, &memory)
	if memory {return out_of_memory()}
	if !found {return {.Original_Text, ""}}
	for &value in values {
		decoded, dok := decode_words(value, passing)
		if !dok {return out_of_memory()}
		clean, cok := utf8_of(decoded, passing)
		if !cok {return out_of_memory()}
		value = clean
	}
	count: Writer
	put_quoted(&count, m.text, values[0], values[1], values[2], original)
	if count.n > MAX_MESSAGE {return {.Too_Large, ""}}
	buf, err := make([]u8, count.n, a)
	if err != nil {return out_of_memory()}
	w := Writer{buf = buf}
	put_quoted(&w, m.text, values[0], values[1], values[2], original)
	subject, serr := strings.clone(full, a)
	if serr != nil {
		mem.zero_explicit(raw_data(buf), len(buf))
		return out_of_memory()
	}
	m.text = string(buf)
	m.subject = subject
	return {}
}
