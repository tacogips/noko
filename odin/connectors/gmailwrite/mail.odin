// The mail file: one JSON object with the fields of the Rust OutboundMail, and
// stricter than Rust about them. Pure. Everything that is returned lives in the
// allocator that is passed in, which should be an arena: nothing is freed one
// by one.
package connector_gmailwrite

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import gmail "../gmail"

Attachment :: struct {
	name, content_type: string,
	bytes:              []u8,
}

Mail :: struct {
	from:          string,
	to, cc:        []string,
	subject, text: string,
	attachments:   []Attachment,
	in_reply_to:   string, // "" when absent
	references:    []string,
}

// U+0000 to U+001F and U+007F to U+009F, as Rust's char::is_control.
@(private)
is_control :: proc(r: rune) -> bool {
	return r < 0x20 || (r >= 0x7f && r <= 0x9f)
}

@(private)
has_control :: proc(s: string) -> bool {
	for r in s {
		if is_control(r) {return true}
	}
	return false
}

@(private)
is_ascii :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if c >= 0x80 {return false}
	}
	return true
}

@(private)
trim_quotes :: proc(s: string) -> string {
	if len(s) >= 2 && s[0] == '"' && s[len(s) - 1] == '"' {return s[1:len(s) - 1]}
	return s
}

// `NAME <ADDR>` for a value with characters outside ASCII. name borrows from s,
// without outer spaces and one pair of quotes.
@(private)
split_named :: proc(s: string) -> (name, address: string, ok: bool) {
	if strings.count(s, "<") != 1 || len(s) == 0 || s[len(s) - 1] != '>' {return "", "", false}
	at := strings.index_byte(s, '<')
	address = s[at + 1:len(s) - 1]
	if len(address) < 3 || len(address) > 254 {return "", "", false}
	signs := 0
	for c in transmute([]u8)address {
		if c < 0x21 || c > 0x7e || c == '>' {return "", "", false}
		if c == '@' {signs += 1}
	}
	if signs != 1 {return "", "", false}
	name = trim_quotes(strings.trim(s[:at], " "))
	if len(name) == 0 {return "", "", false}
	return name, address, true
}

@(private)
valid_mail_address :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_LINE || !utf8.valid_string(s) || has_control(s) {return false}
	if is_ascii(s) {return true}
	_, _, ok := split_named(s)
	return ok
}

// The words and "@" signs of one stretch of an address outside quoted strings
// and comments, and whether something stands on both sides of the "@". closed:
// a domain literal ended it.
@(private)
Spelling :: struct {
	words, signs:          int,
	local, domain, closed: bool,
}

// A byte inside a domain literal. What separates or encloses addresses is none,
// so that brackets hide no further recipient.
@(private)
is_literal_byte :: proc(c: u8) -> bool {
	switch c {
	case '[', ']', '\\', '"', '(', ')', '<', '>', '@', ',', ';':
		return false
	}
	return c > 0x20 && c < 0x7f
}

// Whether s is exactly one mailbox: an address, or a name followed by one
// address in angle brackets. Quoted strings and comments are passed over whole,
// and a domain may be a literal in square brackets but never a quoted string.
// A comma, colon or semicolon outside these would name a list or a group, and
// every recipient of it would leave as one of the counted ones.
@(private)
one_mailbox :: proc(s: string) -> bool {
	outer, inner: Spelling
	part := &outer
	quoted, gap := false, true
	depth, angle := 0, 0 // angle: 0 before "<", 1 inside, 2 after ">"
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if quoted || depth > 0 {
			switch {
			case c == '\\':           i += 1
			case quoted && c == '"':  quoted = false
			case !quoted && c == '(': depth += 1
			case !quoted && c == ')': depth -= 1
			}
			continue
		}
		switch c {
		case '(':
			depth, gap = 1, true
		case ' ', '\t':
			gap = true
		case '<':
			if angle != 0 {return false}
			angle, part, gap = 1, &inner, true
		case '>':
			if angle != 1 {return false}
			angle, part, gap = 2, &outer, true
		case ',', ':', ';', ')', ']':
			return false
		case '[':
			// The whole domain, right after the one "@" of an address.
			if gap || part.signs != 1 || !part.local || part.domain {return false}
			end := i + 1
			for end < len(s) && is_literal_byte(s[end]) {end += 1}
			if end == i + 1 || end == len(s) || s[end] != ']' {return false}
			i = end
			part.domain, part.closed = true, true
		case:
			if angle == 2 || part.closed {return false}
			// A quoted string is no domain.
			if c == '"' && part.signs != 0 {return false}
			if gap {part.words, gap = part.words + 1, false}
			if c == '@' {
				part.signs += 1
			} else if part.signs == 0 {
				part.local = true
			} else {
				part.domain = true
			}
			quoted = c == '"'
		}
	}
	if quoted || depth > 0 || angle == 1 {return false}
	// With brackets the outer text is a name, which holds no address of its own.
	if angle == 2 && outer.signs != 0 {return false}
	address := inner if angle == 2 else outer
	return address.words == 1 && address.signs == 1 && address.local && address.domain
}

// An element of to or cc: one mailbox, so that the limit of recipients counts
// what is sent. A name outside ASCII is written as encoded words, whatever it
// holds; only its address has to be checked.
@(private)
valid_recipient :: proc(s: string) -> bool {
	if !valid_mail_address(s) {return false}
	if is_ascii(s) {return one_mailbox(s)}
	_, address, ok := split_named(s)
	return ok && one_mailbox(address)
}

// A message id as it is written into a header.
@(private)
valid_message_id :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_LINE {return false}
	for c in transmute([]u8)s {
		if c < 0x21 || c > 0x7e {return false}
	}
	return true
}

@(private)
valid_file_name :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 255 || !utf8.valid_string(s) || has_control(s) {return false}
	return strings.index_byte(s, '/') < 0
}

// An RFC 2045 token byte.
@(private)
is_token_byte :: proc(c: u8) -> bool {
	if c <= 0x20 || c >= 0x7f {return false}
	switch c {
	case '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=':
		return false
	}
	return true
}

// token/token followed by the end or ";". multipart/ is refused because its
// body would need a boundary that nothing checks.
@(private)
valid_content_type :: proc(s: string) -> bool {
	if len(s) < 3 || len(s) > 255 {return false}
	for c in transmute([]u8)s {
		if c < 0x20 || c > 0x7e {return false}
	}
	i := 0
	for i < len(s) && is_token_byte(s[i]) {i += 1}
	if i == 0 || i >= len(s) || s[i] != '/' {return false}
	if strings.equal_fold(s[:i], "multipart") {return false}
	start := i + 1
	i = start
	for i < len(s) && is_token_byte(s[i]) {i += 1}
	return i > start && (i == len(s) || s[i] == ';')
}

// Both base64 alphabets, padding optional. With spaces, ASCII white space is
// skipped, as in a MIME body.
// memory, when set, tells a refused allocation apart from text that is not
// base64.
decode_base64 :: proc(s: string, spaces: bool, a: mem.Allocator, memory: ^bool = nil) -> (data: []u8, ok: bool) {
	size := base64_size(s, spaces) or_return
	out, err := make([]u8, size, a)
	if err != nil {
		if memory != nil {memory^ = true}
		return nil, false
	}
	return out, base64_fill(s, out)
}

// The decoded length of s, and false when it is not base64.
@(private)
base64_size :: proc(s: string, spaces: bool) -> (size: int, ok: bool) {
	digits, padding := 0, 0
	for c in transmute([]u8)s {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '+', '/', '-', '_':
			if padding > 0 {return 0, false}
			digits += 1
		case '=':
			padding += 1
			if padding > 2 {return 0, false}
		case ' ', '\t', '\r', '\n':
			if !spaces {return 0, false}
		case:
			return 0, false
		}
	}
	rest := digits % 4
	if rest == 1 {return 0, false}
	if padding > 0 && (digits + padding) % 4 != 0 {return 0, false}
	return digits / 4 * 3 + (rest == 0 ? 0 : rest - 1), true
}

// Decodes s, which base64_size accepted, into out of that length.
@(private)
base64_fill :: proc(s: string, out: []u8) -> bool {
	bits: u32 = 0
	held, at := 0, 0
	for c in transmute([]u8)s {
		value: u32
		switch c {
		case 'A' ..= 'Z': value = u32(c - 'A')
		case 'a' ..= 'z': value = u32(c - 'a') + 26
		case '0' ..= '9': value = u32(c - '0') + 52
		case '+', '-':    value = 62
		case '/', '_':    value = 63
		case:             continue
		}
		bits = (bits << 6 | value) & 0xffffff
		held += 6
		if held >= 8 {
			held -= 8
			if at < len(out) {out[at] = u8(bits >> u32(held))}
			at += 1
		}
	}
	return at == len(out)
}

@(private)
bad_field :: proc(name: string) -> Trouble {
	return {.Mail_Field, name}
}

@(private)
out_of_memory :: proc() -> Trouble {
	return {.Memory, ""}
}

// A list of strings that each pass valid. The strings borrow from the parsed
// value.
@(private)
string_list :: proc(value: json.Value, key: string, valid: proc(string) -> bool, a: mem.Allocator) -> ([]string, Trouble) {
	items, is_array := value.(json.Array)
	if !is_array {return nil, bad_field(key)}
	out, err := make([]string, len(items), a)
	if err != nil {return nil, out_of_memory()}
	for item, i in items {
		text, is_string := item.(json.String)
		if !is_string || !valid(string(text)) {return nil, bad_field(key)}
		out[i] = string(text)
	}
	return out, {}
}

@(private)
attachment_list :: proc(value: json.Value, a: mem.Allocator) -> ([]Attachment, Trouble) {
	items, is_array := value.(json.Array)
	if !is_array || len(items) > MAX_ATTACHMENTS {return nil, bad_field("attachments")}
	out, err := make([]Attachment, len(items), a)
	if err != nil {return nil, out_of_memory()}
	for item, i in items {
		o, is_object := item.(json.Object)
		if !is_object || len(o) != 3 {return nil, bad_field("attachments")}
		name, has_name := gmail.string_field(o, "filename")
		kind, has_kind := gmail.string_field(o, "contentType")
		data, has_data := gmail.string_field(o, "data")
		if !has_name || !has_kind || !has_data {return nil, bad_field("attachments")}
		if !valid_file_name(name) {return nil, {.Attachment_Name, name}}
		if !valid_content_type(kind) {return nil, {.Attachment_Type, kind}}
		bytes, decoded := decode_base64(data, false, a)
		if !decoded {return nil, bad_field("attachments")}
		out[i] = {name, kind, bytes}
	}
	return out, {}
}

// The allowed keys, in the order in which a bad value is reported.
@(private)
MAIL_KEYS := [?]string{"from", "to", "cc", "subject", "text", "attachments", "inReplyTo", "references"}

mail_parse :: proc(data: []u8, needs_subject: bool, a: mem.Allocator) -> (Mail, Trouble) {
	return parse_mail(data, needs_subject, false, a)
}

@(private)
parse_mail :: proc(data: []u8, needs_subject, reviewed: bool, a: mem.Allocator) -> (Mail, Trouble) {
	if !utf8.valid_string(string(data)) {return {}, {.Mail_Json, ""}}
	_, o, ok := gmail.parse_object(data, MAX_MAIL_FILE, a)
	if !ok {return {}, {.Mail_Json, ""}}
	if reviewed && len(o) != 4 {return {}, {.Mail_Json, ""}}
	// The least unknown key, so that the message does not depend on map order.
	unknown := ""
	found_unknown := false
	for key in o {
		known := false
		for name in MAIL_KEYS {
			if key == name {known = !reviewed || key == "from" || key == "to" || key == "subject" || key == "text"}
		}
		if !known && (!found_unknown || key < unknown) {unknown, found_unknown = key, true}
	}
	if found_unknown {return {}, bad_field(unknown)}

	m: Mail
	from, has_from := gmail.string_field(o, "from")
	if !has_from || !valid_mail_address(from) {return {}, bad_field("from")}
	m.from = from

	to_value, has_to := o["to"]
	if !has_to {return {}, bad_field("to")}
	trouble: Trouble
	m.to, trouble = string_list(to_value, "to", valid_recipient, a)
	if trouble.problem != .None {return {}, trouble}
	if len(m.to) == 0 || len(m.to) > MAX_RECIPIENTS {return {}, bad_field("to")}
	if value, has := o["cc"]; has {
		m.cc, trouble = string_list(value, "cc", valid_recipient, a)
		if trouble.problem != .None {return {}, trouble}
		if len(m.to) + len(m.cc) > MAX_RECIPIENTS {return {}, bad_field("cc")}
	}

	subject, has_subject, subject_ok := gmail.optional_string(o, "subject")
	if !subject_ok || (needs_subject && !has_subject) || has_control(subject) {return {}, bad_field("subject")}
	m.subject = subject

	text, has_text := gmail.string_field(o, "text")
	if !has_text || !utf8.valid_string(text) {return {}, bad_field("text")}
	m.text = text

	if value, has := o["attachments"]; has {
		m.attachments, trouble = attachment_list(value, a)
		if trouble.problem != .None {return {}, trouble}
	}

	reply, has_reply, reply_ok := gmail.optional_string(o, "inReplyTo")
	if !reply_ok || (has_reply && !valid_message_id(reply)) {return {}, bad_field("inReplyTo")}
	m.in_reply_to = reply

	if value, has := o["references"]; has {
		m.references, trouble = string_list(value, "references", valid_message_id, a)
		if trouble.problem != .None {return {}, trouble}
	}
	if reviewed && (len(m.to) != 1 || subject == "" || text == "") {return {}, {.Mail_Json, ""}}
	return m, {}
}
