// The RFC 5322 message of a mail, the JSON payload that carries it, and the
// headers of a reply. Pure.
//
// Every output is built twice by the same code: a first run without a buffer
// only counts, and the second fills a buffer of exactly that size. So the size
// limit is applied before the buffer exists, and nothing can be cut off.
package connector_gmailwrite

import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private)
Writer :: struct {
	// lifetime: borrowed from the builder of this run; nil while counting
	buf: []u8,
	n:   int,
}

@(private)
put :: proc(w: ^Writer, s: string) {
	if w.buf != nil && w.n < len(w.buf) {copy(w.buf[w.n:], s)}
	w.n += len(s)
}

@(private)
put_bytes :: proc(w: ^Writer, b: []u8) {
	put(w, string(b))
}

// Standard base64 in lines of 76 characters, each with CRLF.
@(private)
put_lines :: proc(w: ^Writer, data: []u8) {
	if w.buf == nil {
		encoded := (len(data) + 2) / 3 * 4
		w.n += encoded + 2 * ((encoded + 75) / 76)
		return
	}
	line: [76]u8
	for at := 0; at < len(data); at += 57 {
		// 57 bytes give 76 characters, which the line always holds.
		text, _ := base64.encode_into_buf(line[:], data[at:min(at + 57, len(data))])
		put_bytes(w, text)
		put(w, "\r\n")
	}
}

// "=?UTF-8?B?...?=" words of at most 45 source bytes, cut at a character and
// folded with CRLF SP. Returns the bytes of the last line.
@(private)
put_words :: proc(w: ^Writer, s: string) -> (last: int) {
	start := 0
	for start < len(s) {
		end := min(start + 45, len(s))
		for end < len(s) && end > start && !utf8.rune_start(s[end]) {end -= 1}
		if end == start {end = min(start + 45, len(s))} // only for bytes that are not UTF-8
		if start > 0 {put(w, "\r\n ")}
		buf: [60]u8
		text, _ := base64.encode_into_buf(buf[:], transmute([]u8)s[start:end])
		put(w, "=?UTF-8?B?")
		put_bytes(w, text)
		put(w, "?=")
		last = 12 + len(text) + (start > 0 ? 1 : 0)
		start = end
	}
	return
}

// The bytes of an address on its first line, and whether it is one line.
@(private)
address_first_line :: proc(s: string) -> int {
	if is_ascii(s) {return len(s)}
	name, address, ok := split_named(s)
	if !ok {return len(s)}
	// One word holds at most 72 bytes; " <addr>" follows only a single word.
	if len(name) <= 45 {return 12 + (len(name) + 2) / 3 * 4 + len(address) + 3}
	return 72
}

// Writes one address and returns the column after it.
@(private)
put_address :: proc(w: ^Writer, s: string, column: int) -> int {
	if is_ascii(s) {
		put(w, s)
		return column + len(s)
	}
	name, address, ok := split_named(s)
	if !ok {
		put(w, s)
		return column + len(s)
	}
	last := put_words(w, name)
	put(w, " <")
	put(w, address)
	put(w, ">")
	col := len(name) <= 45 ? column + last : last
	return col + len(address) + 3
}

// Name: a, b, folded before an item when the line would pass MAX_LINE.
@(private)
put_address_list :: proc(w: ^Writer, header: string, items: []string) {
	put(w, header)
	column := len(header)
	for item, i in items {
		if i > 0 {
			if column + 2 + address_first_line(item) <= MAX_LINE {
				put(w, ", ")
				column += 2
			} else {
				put(w, ",\r\n ")
				column = 1
			}
		}
		column = put_address(w, item, column)
	}
	put(w, "\r\n")
}

@(private)
put_id_list :: proc(w: ^Writer, header: string, ids: []string) {
	put(w, header)
	column := len(header)
	for id, i in ids {
		if i > 0 {
			if column + 1 + len(id) <= MAX_LINE {
				put(w, " ")
				column += 1
			} else {
				put(w, "\r\n ")
				column = 1
			}
		}
		put(w, id)
		column += len(id)
	}
	put(w, "\r\n")
}

// ASCII is written as it is, so that encoded words that are already there
// survive. A long one is folded before a space. false: a piece without a place
// to fold is longer than a line may be.
@(private)
put_subject :: proc(w: ^Writer, subject: string) -> bool {
	put(w, "Subject: ")
	if !is_ascii(subject) {
		put_words(w, subject)
		put(w, "\r\n")
		return true
	}
	rest := subject
	// Where the last byte that is not a space ends, so that no line of a fold
	// holds only spaces. Found once: the subject of an original can be huge.
	text_end := len(strings.trim_right(subject, " "))
	for len(rest) > MAX_LINE {
		first := 0
		for first < MAX_LINE && rest[first] == ' ' {first += 1}
		left := text_end - (len(subject) - len(rest))
		cut := -1
		for i := min(MAX_LINE, left - 1); i > first; i -= 1 {
			if rest[i] == ' ' {
				cut = i
				break
			}
		}
		if cut < 0 {return false}
		put(w, rest[:cut])
		put(w, "\r\n")
		rest = rest[cut:]
	}
	put(w, rest)
	put(w, "\r\n")
	return true
}

@(private)
plain_file_name :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if c < 0x20 || c > 0x7e || c == '"' || c == '\\' {return false}
	}
	return true
}

@(private)
put_disposition :: proc(w: ^Writer, name: string) {
	put(w, "Content-Disposition: attachment; filename=\"")
	if plain_file_name(name) {
		put(w, name)
		put(w, "\"\r\n")
		return
	}
	// The fallback has one "_" for each character that cannot be written.
	for r, i in name {
		if r >= 0x20 && r <= 0x7e && r != '"' && r != '\\' {
			put(w, name[i:i + 1])
		} else {
			put(w, "_")
		}
	}
	put(w, "\";\r\n filename*=UTF-8''")
	hex := "0123456789ABCDEF"
	for c, i in transmute([]u8)name {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~':
			put(w, name[i:i + 1])
		case:
			put(w, "%")
			put(w, hex[c >> 4:][:1])
			put(w, hex[c & 15:][:1])
		}
	}
	put(w, "\r\n")
}

@(private)
is_message_type :: proc(content_type: string) -> bool {
	kind := content_type
	if at := strings.index_byte(kind, ';'); at >= 0 {kind = kind[:at]}
	return strings.equal_fold(strings.trim(kind, " \t"), "message/rfc822")
}

// Whether the bytes may be written as they are (RFC 2046 forbids base64 for
// message/rfc822), and whether that needs 8bit.
@(private)
line_clean :: proc(data: []u8) -> (clean, eight: bool) {
	line := 0
	for i := 0; i < len(data); i += 1 {
		c := data[i]
		switch c {
		case 0, '\n':
			return false, false
		case '\r':
			if i + 1 >= len(data) || data[i + 1] != '\n' {return false, false}
			i += 1
			line = 0
		case:
			if c > 0x7f {eight = true}
			line += 1
			if line > 998 {return false, false}
		}
	}
	return true, eight
}

@(private)
put_text_part :: proc(w: ^Writer, text: string) {
	put(w, "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n")
	put_lines(w, transmute([]u8)text)
}

// The whole message. false only for a subject that cannot be folded.
@(private)
emit :: proc(w: ^Writer, m: ^Mail, boundary: string) -> bool {
	from := [1]string{m.from}
	put_address_list(w, "From: ", from[:])
	put_address_list(w, "To: ", m.to)
	if len(m.cc) > 0 {put_address_list(w, "Cc: ", m.cc)}
	if !put_subject(w, m.subject) {return false}
	if m.in_reply_to != "" {
		put(w, "In-Reply-To: ")
		put(w, m.in_reply_to)
		put(w, "\r\n")
	}
	if len(m.references) > 0 {put_id_list(w, "References: ", m.references)}
	put(w, "MIME-Version: 1.0\r\n")
	if len(m.attachments) == 0 {
		put_text_part(w, m.text)
		return true
	}
	put(w, "Content-Type: multipart/mixed; boundary=\"")
	put(w, boundary)
	put(w, "\"\r\n\r\n--")
	put(w, boundary)
	put(w, "\r\n")
	put_text_part(w, m.text)
	for part in m.attachments {
		put(w, "--")
		put(w, boundary)
		put(w, "\r\nContent-Type: ")
		put(w, part.content_type)
		put(w, "\r\n")
		put_disposition(w, part.name)
		clean, eight := false, false
		if is_message_type(part.content_type) {clean, eight = line_clean(part.bytes)}
		if clean {
			put(w, eight ? "Content-Transfer-Encoding: 8bit\r\n\r\n" : "Content-Transfer-Encoding: 7bit\r\n\r\n")
			put_bytes(w, part.bytes)
			put(w, "\r\n")
		} else {
			put(w, "Content-Transfer-Encoding: base64\r\n\r\n")
			put_lines(w, part.bytes)
		}
	}
	put(w, "--")
	put(w, boundary)
	put(w, "--\r\n")
	return true
}

// The size of the message, without building it.
@(private)
mime_measure :: proc(m: ^Mail, boundary: string) -> (size: int, t: Trouble) {
	w: Writer
	if !emit(&w, m, boundary) {return 0, {.Mail_Field, "subject"}}
	if w.n > MAX_MESSAGE {return 0, {.Too_Large, ""}}
	return w.n, {}
}

// data is owned by the caller and freed with a.
mime_build :: proc(m: ^Mail, boundary: string, a: mem.Allocator) -> (data: []u8, t: Trouble) {
	size, trouble := mime_measure(m, boundary)
	if trouble.problem != .None {return nil, trouble}
	buf, err := make([]u8, size, a)
	if err != nil {return nil, out_of_memory()}
	w := Writer{buf = buf}
	if !emit(&w, m, boundary) || w.n != size {
		delete(buf, a)
		return nil, out_of_memory()
	}
	return buf, {}
}

@(private)
URL_STEP :: 3072

// raw is base64url without padding.
@(private)
put_raw :: proc(w: ^Writer, data: []u8) {
	if w.buf == nil {
		rest := len(data) % 3
		w.n += len(data) / 3 * 4 + (rest == 0 ? 0 : rest + 1)
		return
	}
	buf: [URL_STEP / 3 * 4]u8
	// Only the last step may be shorter, so no inner step has a partial group.
	for at := 0; at < len(data); at += URL_STEP {
		text, _ := base64.encode_into_buf(buf[:], data[at:min(at + URL_STEP, len(data))], base64.ENC_URL_TABLE, {.No_Padding})
		put_bytes(w, text)
	}
}

// The thread is a checked id, so it needs no escape.
@(private)
emit_payload :: proc(w: ^Writer, raw: []u8, with_raw: bool, thread: string, draft: bool) {
	inner := with_raw || thread != ""
	// A draft wraps the message; without anything to say it stays {}.
	if draft && inner {put(w, "{\"message\":")}
	put(w, "{")
	if with_raw {
		put(w, "\"raw\":\"")
		put_raw(w, raw)
		put(w, "\"")
		if thread != "" {put(w, ",")}
	}
	if thread != "" {
		put(w, "\"threadId\":\"")
		put(w, thread)
		put(w, "\"")
	}
	put(w, "}")
	if draft && inner {put(w, "}")}
}

@(private)
payload_make :: proc(raw: []u8, with_raw: bool, thread: string, draft: bool, a: mem.Allocator) -> (data: []u8, t: Trouble) {
	count: Writer
	emit_payload(&count, raw, with_raw, thread, draft)
	buf, err := make([]u8, count.n, a)
	if err != nil {return nil, out_of_memory()}
	w := Writer{buf = buf}
	emit_payload(&w, raw, with_raw, thread, draft)
	if w.n != count.n {
		delete(buf, a)
		return nil, out_of_memory()
	}
	return buf, {}
}

// {"raw":...,"threadId":...}, or for a draft {"message":{...}}. data is owned by
// the caller.
payload_build :: proc(mime: []u8, thread: string, draft: bool, a: mem.Allocator) -> (data: []u8, t: Trouble) {
	return payload_make(mime, true, thread, draft, a)
}

// The opening request of an upload: the payload without raw.
@(private)
metadata_build :: proc(thread: string, draft: bool, a: mem.Allocator) -> (data: []u8, t: Trouble) {
	return payload_make(nil, false, thread, draft, a)
}

// Control characters become spaces.
@(private)
without_controls :: proc(s: string, a: mem.Allocator) -> (string, bool) {
	// Each replaced rune is at most as long as its bytes; an invalid byte may
	// grow to the 3 bytes of U+FFFD.
	buf, err := make([]u8, 3 * len(s), a)
	if err != nil {return "", false}
	n := 0
	for r in s {
		if is_control(r) {
			buf[n] = ' '
			n += 1
		} else {
			bytes, size := utf8.encode_rune(r)
			copy(buf[n:], bytes[:size])
			n += size
		}
	}
	return string(buf[:n]), true
}

@(private)
prefixed_subject :: proc(prefix, subject: string, a: mem.Allocator) -> (string, bool) {
	clean, ok := without_controls(subject, a)
	if !ok {return "", false}
	// prefix is "Re: " or "Fwd: "; the test leaves out its space.
	mark := prefix[:len(prefix) - 1]
	if len(clean) >= len(mark) && strings.equal_fold(clean[:len(mark)], mark) {return clean, true}
	joined, err := strings.concatenate({prefix, clean}, a)
	return joined, err == nil
}

// Sets subject, In-Reply-To and References of a reply from the original.
reply_apply :: proc(m: ^Mail, subject, message_id, references: string, a: mem.Allocator) -> Trouble {
	id := strings.trim(message_id, " \t\r\n")
	if !valid_message_id(id) {return {.Original_Id, ""}}
	count := 0
	words := references
	for word in next_word(&words) {
		if valid_message_id(word) {count += 1}
	}
	chain, err := make([]string, count + 1, a)
	if err != nil {return out_of_memory()}
	n := 0
	words = references
	for word in next_word(&words) {
		if !valid_message_id(word) {continue}
		copied, cerr := strings.clone(word, a)
		if cerr != nil {return out_of_memory()}
		chain[n] = copied
		n += 1
	}
	own, oerr := strings.clone(id, a)
	if oerr != nil {return out_of_memory()}
	if n == 0 || chain[n - 1] != own {
		chain[n] = own
		n += 1
	}
	full, ok := prefixed_subject("Re: ", subject, a)
	if !ok {return out_of_memory()}
	m.subject, m.in_reply_to, m.references = full, own, chain[:n]
	return {}
}

// The next word of text that is separated by white space.
@(private)
next_word :: proc(text: ^string) -> (word: string, ok: bool) {
	s := text^
	start := 0
	for start < len(s) && is_space(s[start]) {start += 1}
	if start == len(s) {
		text^ = ""
		return "", false
	}
	end := start
	for end < len(s) && !is_space(s[end]) {end += 1}
	text^ = s[end:]
	return s[start:end], true
}

@(private)
is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f'
}
