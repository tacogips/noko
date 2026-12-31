package specialistcli

// Canonical JSON for request payloads and replies. Object keys are written in
// byte order and the last duplicate wins. Number tokens are kept as written.

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 128

// The exact number of bytes write_string adds for text, for a caller that must
// reserve a builder in one checked allocation.
quoted_len :: proc(text: string) -> int {
	n := 2
	for i in 0 ..< len(text) {
		switch text[i] {
		case '"', '\\', '\b', '\f', '\n', '\r', '\t':
			n += 2
		case 0 ..< 0x20:
			n += 6
		case:
			n += 1
		}
	}
	return n
}

write_string :: proc(b: ^strings.Builder, text: string) {
	put_quoted(b, text)
}

// The checked writers report a refused growth and a short write. Every result
// built here stops at the first one.
@(private)
put_byte :: proc(b: ^strings.Builder, c: u8) -> bool {
	n, err := strings.write_byte(b, c)
	return err == nil && n == 1
}

@(private)
put_string :: proc(b: ^strings.Builder, text: string) -> bool {
	n, err := strings.write_string(b, text)
	return err == nil && n == len(text)
}

@(private)
put_quoted :: proc(b: ^strings.Builder, text: string) -> bool {
	digits := "0123456789abcdef"
	put_byte(b, '"') or_return
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"', '\\':
			put_byte(b, '\\') or_return
			put_byte(b, c) or_return
		case '\b':
			put_string(b, `\b`) or_return
		case '\f':
			put_string(b, `\f`) or_return
		case '\n':
			put_string(b, `\n`) or_return
		case '\r':
			put_string(b, `\r`) or_return
		case '\t':
			put_string(b, `\t`) or_return
		case:
			if c < 0x20 {
				put_string(b, `\u00`) or_return
				put_byte(b, digits[c >> 4]) or_return
				put_byte(b, digits[c & 0xf]) or_return
			} else {
				put_byte(b, c) or_return
			}
		}
	}
	return put_byte(b, '"')
}

@(private)
Scan :: struct {
	text: string,
	at:   int,
}

@(private)
skip_space :: proc(s: ^Scan) {
	for s.at < len(s.text) {
		switch s.text[s.at] {
		case ' ', '\t', '\n', '\r':
			s.at += 1
		case:
			return
		}
	}
}

@(private)
take :: proc(s: ^Scan, c: u8) -> bool {
	skip_space(s)
	if s.at < len(s.text) && s.text[s.at] == c {
		s.at += 1
		return true
	}
	return false
}

@(private)
hex4 :: proc(s: ^Scan) -> (value: rune, ok: bool) {
	if s.at + 4 > len(s.text) {return 0, false}
	for _ in 0 ..< 4 {
		c := s.text[s.at]
		digit: rune
		switch c {
		case '0' ..= '9':
			digit = rune(c - '0')
		case 'a' ..= 'f':
			digit = rune(c - 'a') + 10
		case 'A' ..= 'F':
			digit = rune(c - 'A') + 10
		case:
			return 0, false
		}
		value = value * 16 + digit
		s.at += 1
	}
	return value, true
}

// Where the decoded bytes of a string go: into out, or without out they are
// compared with want and never stored. The zero value discards them.
@(private)
Sink :: struct {
	out:             ^strings.Builder,
	want:            string,
	at:              int,
	differs, failed: bool,
	has_nul:         bool,
}

@(private)
sink_byte :: proc(k: ^Sink, c: u8) {
	k.has_nul |= c == 0
	if k.out != nil {
		if !put_byte(k.out, c) {k.failed = true}
		return
	}
	if k.at >= len(k.want) || k.want[k.at] != c {k.differs = true}
	k.at += 1
}

@(private)
sink_matched :: proc(k: Sink) -> bool {
	return !k.differs && k.at == len(k.want)
}

// Decodes one string after its opening quote. False is a malformed string or a
// refused write.
@(private)
scan_string :: proc(s: ^Scan, k: ^Sink) -> bool {
	for s.at < len(s.text) && !k.failed {
		c := s.text[s.at]
		s.at += 1
		if c == '"' {return true}
		if c < 0x20 {return false}
		if c != '\\' {
			sink_byte(k, c)
			continue
		}
		if s.at >= len(s.text) {return false}
		escape := s.text[s.at]
		s.at += 1
		switch escape {
		case '"', '\\', '/':
			sink_byte(k, escape)
		case 'b':
			sink_byte(k, '\b')
		case 'f':
			sink_byte(k, '\f')
		case 'n':
			sink_byte(k, '\n')
		case 'r':
			sink_byte(k, '\r')
		case 't':
			sink_byte(k, '\t')
		case 'u':
			point := hex4(s) or_return
			if point >= 0xdc00 && point <= 0xdfff {return false}
			if point >= 0xd800 && point <= 0xdbff {
				if !strings.has_prefix(s.text[s.at:], `\u`) {return false}
				s.at += 2
				low := hex4(s) or_return
				if low < 0xdc00 || low > 0xdfff {return false}
				point = 0x10000 + (point - 0xd800) * 0x400 + (low - 0xdc00)
			}
			encoded, width := utf8.encode_rune(point)
			for i in 0 ..< width {sink_byte(k, encoded[i])}
		case:
			return false
		}
	}
	return false
}

@(private)
digits_at :: proc(s: ^Scan) -> int {
	start := s.at
	for s.at < len(s.text) && s.text[s.at] >= '0' && s.text[s.at] <= '9' {
		s.at += 1
	}
	return s.at - start
}

@(private)
scan_number :: proc(s: ^Scan) -> bool {
	if s.at < len(s.text) && s.text[s.at] == '-' {s.at += 1}
	if s.at < len(s.text) && s.text[s.at] == '0' {
		s.at += 1
	} else if digits_at(s) == 0 {
		return false
	}
	if s.at < len(s.text) && s.text[s.at] == '.' {
		s.at += 1
		if digits_at(s) == 0 {return false}
	}
	if s.at < len(s.text) && (s.text[s.at] == 'e' || s.text[s.at] == 'E') {
		s.at += 1
		if s.at < len(s.text) && (s.text[s.at] == '+' || s.text[s.at] == '-') {s.at += 1}
		if digits_at(s) == 0 {return false}
	}
	return true
}

@(private)
Member :: struct {
	key, value: string,
	order:      int,
}

@(private)
member_less :: proc(a, b: Member) -> bool {
	if a.key != b.key {return a.key < b.key}
	return a.order < b.order
}

// One literal word or number token.
@(private)
scan_scalar :: proc(s: ^Scan) -> bool {
	for word in ([3]string{"true", "false", "null"}) {
		if strings.has_prefix(s.text[s.at:], word) {
			s.at += len(word)
			return true
		}
	}
	return scan_number(s)
}

@(private)
scan_value :: proc(s: ^Scan, out: ^strings.Builder, depth: int) -> bool {
	if depth > MAX_DEPTH {return false}
	skip_space(s)
	if s.at >= len(s.text) {return false}
	switch s.text[s.at] {
	case '"':
		s.at += 1
		text := scan_temp_string(s) or_return
		return put_quoted(out, text)
	case '[':
		s.at += 1
		put_byte(out, '[') or_return
		if !take(s, ']') {
			for {
				scan_value(s, out, depth + 1) or_return
				if take(s, ']') {break}
				if !take(s, ',') {return false}
				put_byte(out, ',') or_return
			}
		}
		return put_byte(out, ']')
	case '{':
		s.at += 1
		members := make([dynamic]Member, context.temp_allocator)
		if !take(s, '}') {
			for {
				if !take(s, '"') {return false}
				key := scan_temp_string(s) or_return
				if !take(s, ':') {return false}
				value := strings.builder_make(context.temp_allocator)
				scan_value(s, &value, depth + 1) or_return
				_, refused := append(&members, Member{key, strings.to_string(value), len(members)})
				if refused != nil {return false}
				if take(s, '}') {break}
				if !take(s, ',') {return false}
			}
		}
		slice.sort_by(members[:], member_less)
		put_byte(out, '{') or_return
		first := true
		for member, i in members {
			if i + 1 < len(members) && members[i + 1].key == member.key {continue}
			if !first {put_byte(out, ',') or_return}
			first = false
			put_quoted(out, member.key) or_return
			put_byte(out, ':') or_return
			put_string(out, member.value) or_return
		}
		return put_byte(out, '}')
	}
	start := s.at
	scan_scalar(s) or_return
	return put_string(out, s.text[start:s.at])
}

// The decoded string in the temporary allocator.
@(private)
scan_temp_string :: proc(s: ^Scan) -> (string, bool) {
	b := strings.builder_make(context.temp_allocator)
	sink := Sink{out = &b}
	if !scan_string(s, &sink) {return "", false}
	return strings.to_string(b), true
}

// Walks one value without building or allocating anything.
@(private)
skip_value :: proc(s: ^Scan, depth: int) -> bool {
	if depth > MAX_DEPTH {return false}
	skip_space(s)
	if s.at >= len(s.text) {return false}
	switch s.text[s.at] {
	case '"':
		s.at += 1
		discard: Sink
		return scan_string(s, &discard)
	case '[', '{':
		object := s.text[s.at] == '{'
		closing: u8 = '}' if object else ']'
		s.at += 1
		if take(s, closing) {return true}
		for {
			if object {
				if !take(s, '"') {return false}
				discard: Sink
				scan_string(s, &discard) or_return
				if !take(s, ':') {return false}
			}
			skip_value(s, depth + 1) or_return
			if take(s, closing) {return true}
			if !take(s, ',') {return false}
		}
	}
	return scan_scalar(s)
}

// Writes the canonical form of one complete JSON document. Scratch memory is
// taken from the temporary allocator.
canonical :: proc(text: string, out: ^strings.Builder) -> bool {
	if !utf8.valid_string(text) {return false}
	s := Scan{text = text}
	scan_value(&s, out, 0) or_return
	skip_space(&s)
	return s.at == len(s.text)
}

// The readers below take canonical text only and return exact canonical slices.

// One member of a canonical object. It allocates nothing, so a missing member
// is never a lack of memory.
json_member :: proc(object, key: string) -> (value: string, found: bool) {
	s := Scan{text = object}
	if !take(&s, '{') || take(&s, '}') {return "", false}
	for {
		take(&s, '"') or_return
		name := Sink{want = key}
		scan_string(&s, &name) or_return
		take(&s, ':') or_return
		start := s.at
		skip_value(&s, 0) or_return
		if sink_matched(name) {return s.text[start:s.at], true}
		take(&s, ',') or_return
	}
}

// The items of a canonical array, in the temporary allocator: all of them, or
// nil and false.
json_elements :: proc(array: string) -> (items: [dynamic]string, ok: bool) {
	s := Scan{text = array}
	if !take(&s, '[') {return nil, false}
	list := make([dynamic]string, context.temp_allocator)
	if !take(&s, ']') {
		for {
			start := s.at
			if !skip_value(&s, 0) {return nil, false}
			_, refused := append(&list, s.text[start:s.at])
			if refused != nil {return nil, false}
			if take(&s, ']') {break}
			if !take(&s, ',') {return nil, false}
		}
	}
	skip_space(&s)
	if s.at != len(s.text) {return nil, false}
	return list, true
}

// The decoded text of a canonical string value.
json_text :: proc(value: string) -> (string, bool) {
	s := Scan{text = value}
	if !take(&s, '"') {return "", false}
	text, ok := scan_temp_string(&s)
	return text, ok && s.at == len(s.text)
}

// The reply to a submission, with its newline. False is a refused growth or a
// short write: b then holds a shortened text that must not be sent.
submit_reply :: proc(b: ^strings.Builder, id: string, created: bool) -> bool {
	put_string(b, `{"created":`) or_return
	put_string(b, "true" if created else "false") or_return
	put_string(b, `,"state":"queued","taskId":`) or_return
	put_quoted(b, id) or_return
	return put_string(b, "}\n")
}

// The historical request payload. variables must already be canonical.
payload :: proc(b: ^strings.Builder, workflow, config, variables: string) {
	_ = payload_checked(b, workflow, config, variables)
}

// payload for a request that is stored. False is a refused growth or a short
// write: b then holds a shortened text that must not be used.
payload_checked :: proc(b: ^strings.Builder, workflow, config, variables: string) -> bool {
	put_string(b, `{"specialistConfig":`) or_return
	put_quoted(b, config) or_return
	put_string(b, `,"variables":`) or_return
	put_string(b, variables) or_return
	put_string(b, `,"workflow":`) or_return
	put_quoted(b, workflow) or_return
	return put_byte(b, '}')
}
